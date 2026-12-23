using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Media;
using OpenListDrive.SDK;
using Windows.System;

namespace OpenListDrive.App.Views.Dialogs;

public sealed record MediaGalleryCustomItem(string Name, string Path, long Size, string Subtitle = "");

/// <summary>
/// Full gallery image viewer with Left/Right navigation and continuous 1x–6x center-preserving zoom/pan
/// (Ctrl+wheel, touchpad pinch, +/- buttons, double-click toggle).
/// Reusable across OpenList FileBrowser, DSM File Station, and Synology Photos!
/// </summary>
public sealed partial class MediaGalleryDialog : ContentDialog
{
    private readonly OpenListClient? _client;
    private readonly IReadOnlyList<RemoteFileItem> _images;
    private readonly IReadOnlyList<MediaGalleryCustomItem>? _customItems;
    private readonly Func<MediaGalleryCustomItem, CancellationToken, Task<byte[]?>>? _customLoader;
    private int _currentIndex;
    private CancellationTokenSource? _loadCts;

    private readonly Guid? _siteId;
    private readonly IReadOnlyList<RemoteFileItem> _siblings;
    private readonly Action<RemoteFileItem>? _play;
    private RemoteFileItem? _motion;

    private int TotalCount => _customItems?.Count ?? _images.Count;

    private void PlayMotion(object sender, RoutedEventArgs e)
    {
        if (_motion != null) _play?.Invoke(_motion);
    }

    public MediaGalleryDialog(OpenListClient client, IReadOnlyList<RemoteFileItem> images, int initialIndex,
        Guid? siteId = null, IReadOnlyList<RemoteFileItem>? siblings = null, Action<RemoteFileItem>? play = null)
    {
        _siteId = siteId;
        _siblings = siblings ?? Array.Empty<RemoteFileItem>();
        _play = play;
        _client = client;
        _images = images;
        _currentIndex = Math.Clamp(initialIndex, 0, Math.Max(0, images.Count - 1));
        InitDialog();
    }

    public MediaGalleryDialog(
        IReadOnlyList<MediaGalleryCustomItem> items,
        int initialIndex,
        Func<MediaGalleryCustomItem, CancellationToken, Task<byte[]?>> bytesLoader)
    {
        _images = Array.Empty<RemoteFileItem>();
        _siblings = Array.Empty<RemoteFileItem>();
        _customItems = items;
        _customLoader = bytesLoader;
        _currentIndex = Math.Clamp(initialIndex, 0, Math.Max(0, items.Count - 1));
        InitDialog();
    }

    private void InitDialog()
    {
        InitializeComponent();
        Opened += (_, _) =>
        {
            ResizeGallery(XamlRoot, null);
            XamlRoot.Changed += ResizeGallery;
            _ = LoadCurrentAsync();
        };
        Closed += (_, _) =>
        {
            XamlRoot.Changed -= ResizeGallery;
            _loadCts?.Cancel();
        };
    }

    private void CloseGallery(object sender, RoutedEventArgs e) => Hide();

    private void ResizeGallery(XamlRoot root, XamlRootChangedEventArgs? args)
    {
        GalleryBody.Width = Math.Clamp(root.Size.Width - 96, 320, 1280);
        GalleryBody.Height = Math.Clamp(root.Size.Height - 120, 280, 840);
        FitStageToViewport(ImageZoomViewer.ActualWidth, ImageZoomViewer.ActualHeight);
    }

    private void FitPhoto(object sender, SizeChangedEventArgs e)
        => FitStageToViewport(e.NewSize.Width, e.NewSize.Height);

    private void FitStageToViewport(double width, double height)
    {
        // Keep the stage exact viewport size so Image centers reliably regardless of aspect ratio.
        if (PreviewStage == null || PreviewImage == null || width <= 0 || height <= 0) return;
        PreviewStage.Width = width;
        PreviewStage.Height = height;
        PreviewImage.MaxWidth = Math.Max(1, width - 36);
        PreviewImage.MaxHeight = Math.Max(1, height - 28);
        ImageZoomViewer.ChangeView(0, 0, 1f, true);
    }

    private void ZoomAroundPoint(float nextZoom, double? anchorX = null, double? anchorY = null, bool disableAnimation = false)
    {
        nextZoom = Math.Clamp(nextZoom, 1.0f, 6.0f);
        if (nextZoom <= 1.001f)
        {
            ImageZoomViewer.ChangeView(0, 0, 1.0f, disableAnimation);
            return;
        }
        var oldZoom = Math.Max(0.01, ImageZoomViewer.ZoomFactor);
        var vw = ImageZoomViewer.ViewportWidth > 0 ? ImageZoomViewer.ViewportWidth : ImageZoomViewer.ActualWidth;
        var vh = ImageZoomViewer.ViewportHeight > 0 ? ImageZoomViewer.ViewportHeight : ImageZoomViewer.ActualHeight;
        if (vw <= 0 || vh <= 0)
        {
            ImageZoomViewer.ChangeView(null, null, nextZoom, disableAnimation);
            return;
        }
        var ax = anchorX ?? (vw / 2.0);
        var ay = anchorY ?? (vh / 2.0);
        var contentX = (ImageZoomViewer.HorizontalOffset + ax) / oldZoom;
        var contentY = (ImageZoomViewer.VerticalOffset + ay) / oldZoom;
        var targetX = Math.Max(0, contentX * nextZoom - ax);
        var targetY = Math.Max(0, contentY * nextZoom - ay);
        ImageZoomViewer.ChangeView(targetX, targetY, nextZoom, disableAnimation);
    }

    private void PrevButton_Click(object sender, RoutedEventArgs e) => Step(-1);
    private void NextButton_Click(object sender, RoutedEventArgs e) => Step(1);

    private void ZoomIn_Click(object sender, RoutedEventArgs e)
        => ZoomAroundPoint(ImageZoomViewer.ZoomFactor + 0.5f);

    private void ZoomOut_Click(object sender, RoutedEventArgs e)
        => ZoomAroundPoint(ImageZoomViewer.ZoomFactor - 0.5f);

    private void ZoomReset_Click(object sender, RoutedEventArgs e)
        => ImageZoomViewer.ChangeView(0, 0, 1.0f);

    private void ImageZoomViewer_ViewChanged(object sender, ScrollViewerViewChangedEventArgs e)
        => ZoomResetBtn.Content = ImageZoomViewer.ZoomFactor <= 1.001f ? "适应" : $"{Math.Round(ImageZoomViewer.ZoomFactor * 100)}%";

    private void ImageZoomViewer_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (ImageZoomViewer.ZoomFactor > 1.05f)
        {
            ImageZoomViewer.ChangeView(0, 0, 1.0f);
        }
        else
        {
            var pt = e.GetPosition(ImageZoomViewer);
            ZoomAroundPoint(2.5f, pt.X, pt.Y);
        }
    }

    private void PreviewStage_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        // Touch swipe left/right at 1x zoom flips photos cleanly on ROG Flow Z13 / 幻X 2025.
        if (ImageZoomViewer.ZoomFactor > 1.05f || TotalCount <= 1) return;
        var dx = e.Cumulative.Translation.X;
        var dy = e.Cumulative.Translation.Y;
        if (Math.Abs(dx) > 56 && Math.Abs(dx) > Math.Abs(dy) * 1.4)
        {
            Step(dx < 0 ? 1 : -1);
            e.Handled = true;
        }
    }

    private void Dialog_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Left)
        {
            Step(-1);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Right)
        {
            Step(1);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Add)
        {
            ZoomIn_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Subtract)
        {
            ZoomOut_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Number0)
        {
            ZoomReset_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
    }

    private void Step(int delta)
    {
        if (TotalCount <= 1) return;
        _currentIndex = (_currentIndex + delta + TotalCount) % TotalCount;
        _ = LoadCurrentAsync();
    }

    private async Task LoadCurrentAsync()
    {
        if (TotalCount == 0) return;
        _loadCts?.Cancel();
        _loadCts = new CancellationTokenSource();
        var ct = _loadCts.Token;

        if (_customItems is not null && _customLoader is not null)
        {
            var cItem = _customItems[_currentIndex];
            _motion = null;
            MotionButton.Visibility = Visibility.Collapsed;
            FileNameText.Text = cItem.Name;
            CounterText.Text = $"{_currentIndex + 1} / {_customItems.Count}";
            MetaInfoText.Text = $"{UiHelpers.FormatBytes(cItem.Size)}  •  {(string.IsNullOrWhiteSpace(cItem.Subtitle) ? cItem.Path : cItem.Subtitle)}  •  双击或 +/- 居中缩放";
            PrevButton.IsEnabled = _customItems.Count > 1;
            NextButton.IsEnabled = _customItems.Count > 1;
            ImageZoomViewer.ChangeView(0, 0, 1.0f, true);
            ZoomResetBtn.Content = "适应";
            PreviewImage.Source = null;
            ErrorText.Visibility = Visibility.Collapsed;
            LoadingRing.IsActive = true;
            try
            {
                var bytes = await _customLoader(cItem, ct) ?? throw new IOException("无法读取图片数据");
                if (ct.IsCancellationRequested) return;
                var bitmap = await UiHelpers.CreateBitmapFromBytesAsync(bytes, ct: ct);
                if (ct.IsCancellationRequested) return;
                PreviewImage.Source = bitmap;
                ImageZoomViewer.ChangeView(0, 0, 1f, true);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception ex)
            {
                if (ct.IsCancellationRequested) return;
                ErrorText.Text = $"无法加载图片：{ex.Message}";
                ErrorText.Visibility = Visibility.Visible;
            }
            finally
            {
                if (!ct.IsCancellationRequested) LoadingRing.IsActive = false;
            }
            return;
        }

        var item = _images[_currentIndex];
        _motion = _siblings.FirstOrDefault(other => MediaSidecarMatcher.IsLivePair(item, other));
        MotionButton.Visibility = _motion != null && _play != null ? Visibility.Visible : Visibility.Collapsed;
        FileNameText.Text = item.Name;
        CounterText.Text = $"{_currentIndex + 1} / {_images.Count}";
        MetaInfoText.Text = $"{UiHelpers.FormatBytes(item.Size)}  •  {item.Path}  •  双击或 Ctrl + 滚轮居中缩放";
        PrevButton.IsEnabled = _images.Count > 1;
        NextButton.IsEnabled = _images.Count > 1;

        ImageZoomViewer.ChangeView(0, 0, 1.0f, true);
        ZoomResetBtn.Content = "适应";

        PreviewImage.Source = null;
        ErrorText.Visibility = Visibility.Collapsed;
        LoadingRing.IsActive = true;

        try
        {
            var siteId = _siteId ?? App.Coordinator.SelectedSite?.Id ?? throw new InvalidOperationException("未连接站点");
            var bytes = await ThumbnailLoaderService.Shared.LoadImageBytesAsync(siteId, _client!, item, true, ct)
                ?? throw new IOException("无法读取原图或超出预览上限");
            if (ct.IsCancellationRequested) return;
            var bitmap = await UiHelpers.CreateBitmapFromBytesAsync(bytes, ct: ct);
            if (ct.IsCancellationRequested) return;
            PreviewImage.Source = bitmap;
            ImageZoomViewer.ChangeView(0, 0, 1f, true);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex)
        {
            if (ct.IsCancellationRequested) return;
            ErrorText.Text = $"无法加载图片：{ex.Message}";
            ErrorText.Visibility = Visibility.Visible;
        }
        finally
        {
            if (!ct.IsCancellationRequested) LoadingRing.IsActive = false;
        }
    }
}
