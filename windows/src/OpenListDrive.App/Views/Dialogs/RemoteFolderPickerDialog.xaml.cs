using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views.Dialogs;

public sealed partial class RemoteFolderPickerDialog : ContentDialog
{
    private readonly OpenListClient _client;
    private string _currentPath;

    public string SelectedPath { get; private set; }

    public RemoteFolderPickerDialog(OpenListClient client, string initialPath = "/")
    {
        _client = client;
        _currentPath = OpenListPath.Normalize(initialPath);
        SelectedPath = _currentPath;
        InitializeComponent();
        Loaded += (_, _) => _ = LoadAsync(_currentPath);
    }

    private async Task LoadAsync(string path)
    {
        _currentPath = OpenListPath.Normalize(path);
        SelectedPath = _currentPath;
        PathTextBox.Text = _currentPath;
        BusyRing.IsActive = true;
        try
        {
            var listing = await _client.ListAllEntriesAsync(_currentPath, refresh: false);
            FoldersList.ItemsSource = listing.Items.Where(i => i.IsDir).OrderBy(i => i.Name, StringComparer.OrdinalIgnoreCase).ToList();
        }
        catch
        {
            FoldersList.ItemsSource = Array.Empty<RemoteFileItem>();
        }
        finally
        {
            BusyRing.IsActive = false;
        }
    }

    private void Up_Click(object sender, RoutedEventArgs e)
        => _ = LoadAsync(OpenListPath.Parent(_currentPath));

    private void FoldersList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (FoldersList.SelectedItem is RemoteFileItem dir)
        {
            SelectedPath = dir.Path;
            PathTextBox.Text = dir.Path;
        }
    }

    private void FoldersList_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (FoldersList.SelectedItem is RemoteFileItem dir)
            _ = LoadAsync(dir.Path);
    }
}
