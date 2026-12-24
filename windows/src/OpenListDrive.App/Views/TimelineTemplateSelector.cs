using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace OpenListDrive.App.Views;

/// <summary>
/// Concrete non-generic section header item for WinUI 3 virtualized photo timelines
/// (shared by 时光相册 PhotosPage and 群晖 Synology Photos).
/// </summary>
public sealed class TimelineSectionHeaderItem : INotifyPropertyChanged
{
    public string GroupKey { get; }
    public string Title { get; }
    public int FirstItemIndex { get; }

    private int _itemCount;
    public int ItemCount
    {
        get => _itemCount;
        set
        {
            if (_itemCount == value) return;
            _itemCount = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(CountText));
        }
    }

    public string CountText => $"{_itemCount} 项";

    public event PropertyChangedEventHandler? PropertyChanged;
    private void OnPropertyChanged([CallerMemberName] string? n = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(n));

    public TimelineSectionHeaderItem(string groupKey, string title, int firstItemIndex, int itemCount)
    {
        GroupKey = groupKey;
        Title = title;
        FirstItemIndex = firstItemIndex;
        _itemCount = itemCount;
    }
}

public sealed class TimelineItemTemplateSelector : DataTemplateSelector
{
    public DataTemplate? HeaderTemplate { get; set; }
    public DataTemplate? RowTemplate { get; set; }

    protected override DataTemplate? SelectTemplateCore(object item)
        => item is TimelineSectionHeaderItem ? HeaderTemplate : RowTemplate;

    protected override DataTemplate? SelectTemplateCore(object item, DependencyObject container)
        => SelectTemplateCore(item);
}
