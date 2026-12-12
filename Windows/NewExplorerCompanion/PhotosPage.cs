using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Storage.Pickers;

namespace NewExplorerCompanion;

public sealed record PhotoItem(string Id, string Name, double Date, bool IsVideo, double Duration);

/// One square in the photo grid. Its thumbnail loads in the background, a few at a time.
public sealed class PhotoTile : UserControl
{
    static readonly SemaphoreSlim Throttle = new(6, 6);
    public PhotoItem Item { get; }
    readonly Image _image = new() { Stretch = Stretch.UniformToFill };
    bool _loading;

    public PhotoTile(PhotoItem item)
    {
        Item = item;
        Width = 156;
        Height = 156;
        var g = new Grid();
        g.Children.Add(_image);
        if (item.IsVideo)
        {
            var badge = new Border
            {
                Child = Ui.Row(4, Ui.Icon(Ui.Glyph.Play, 10), new TextBlock { Text = Fmt.Duration(item.Duration), FontSize = 11 }),
                Background = new SolidColorBrush(Windows.UI.Color.FromArgb(150, 0, 0, 0)),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(6, 2, 6, 2),
                Margin = new Thickness(6),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                RequestedTheme = ElementTheme.Dark,
            };
            g.Children.Add(badge);
        }
        Content = new Border
        {
            Child = g,
            CornerRadius = new CornerRadius(8),
            Background = Ui.Brush("ControlFillColorSecondaryBrush"),
        };
        ToolTipService.SetToolTip(this, item.Name);
    }

    public async Task LoadAsync(CompanionApi api, Func<bool> stillWanted)
    {
        if (_loading || _image.Source != null) return;
        _loading = true;
        await Throttle.WaitAsync();
        try
        {
            // Over Wi-Fi a thumbnail can fail while the iPhone is busy; try again a few times.
            for (var attempt = 0; attempt < 3; attempt++)
            {
                if (!stillWanted()) return;
                try
                {
                    var bytes = await api.GetBytesAsync(CompanionApi.Phone("/_nx_usb/photos/thumb?id=" + J.Q(Item.Id) + "&size=320"));
                    _image.Source = await Ui.Bitmap(bytes, 312);
                    return;
                }
                catch
                {
                    await Task.Delay(700 * (attempt + 1));
                }
            }
        }
        catch { }
        finally
        {
            Throttle.Release();
            _loading = false;
        }
    }
}

/// Photos: albums, a grid of thumbnails, multi-select, Save to PC, ZIP and a full-size viewer.
public sealed class PhotosPage : UserControl
{
    readonly MainWindow _win;
    readonly CompanionState _s;
    readonly Grid _root = new();
    readonly Grid _content = new();
    readonly ComboBox _albums = new() { MinWidth = 220, PlaceholderText = "Album" };
    readonly ComboBox _kind = new() { MinWidth = 130 };
    readonly ComboBox _format = new() { MinWidth = 150, VerticalAlignment = VerticalAlignment.Center };
    readonly AutoSuggestBox _search = new() { PlaceholderText = "Search names", Width = 220, QueryIcon = new SymbolIcon(Symbol.Find) };
    readonly GridView _grid = new() { SelectionMode = ListViewSelectionMode.Extended, Padding = new Thickness(28, 8, 28, 24) };
    readonly TextBlock _count = Ui.Caption("");
    readonly Button _save, _zip, _more;
    readonly List<string> _albumIds = new();
    readonly List<PhotoItem> _items = new();
    int _generation;
    bool _hasMore, _loading, _shown;
    long _total;

    public PhotosPage(MainWindow win, CompanionState s)
    {
        _win = win;
        _s = s;
        foreach (var k in new[] { "All", "Photos", "Videos" }) _kind.Items.Add(k);
        _kind.SelectedIndex = 0;
        _format.Items.Add("Keep original");
        _format.Items.Add("Save as JPEG");
        _format.SelectedIndex = 0;
        ToolTipService.SetToolTip(_format, "How photos are saved to this PC: original HEIC and MOV files, or HEIC converted to JPEG");

        _save = Ui.Button("Save to PC", Ui.Glyph.Save, accent: true, click: (_, _) => SaveSelected());
        _zip = Ui.Button("ZIP", Ui.Glyph.Zip, click: async (_, _) => await ZipSelectedAsync());
        _more = Ui.Button("Show more", click: async (_, _) => await LoadAsync(false));
        _more.HorizontalAlignment = HorizontalAlignment.Center;
        _more.Margin = new Thickness(0, 16, 0, 8);
        _grid.Footer = _more;

        var selectAll = Ui.IconButton(Ui.Glyph.SelectAll, "Select all", (_, _) => _grid.SelectAll());
        var refresh = Ui.IconButton(Ui.Glyph.Refresh, "Refresh", async (_, _) => await ReloadAllAsync());

        var header = Ui.Columns(12,
            (Ui.Stack(2, Orientation.Vertical, Ui.Title("Photos"), _count), Ui.Star()),
            (Ui.Row(8, selectAll, refresh, _format, _zip, _save), Ui.Auto));
        var filters = Ui.Row(10, _albums, _kind, _search);
        var top = Ui.Stack(14, Orientation.Vertical, header, filters);
        top.Padding = new Thickness(36, 28, 36, 8);

        _root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _root.Children.Add(top);
        Grid.SetRow(_content, 1);
        _root.Children.Add(_content);
        Content = _root;

        _albums.SelectionChanged += async (_, _) => { if (_shown) await LoadAsync(true); };
        _kind.SelectionChanged += async (_, _) => { if (_shown) await LoadAsync(true); };
        _search.QuerySubmitted += async (_, _) => await LoadAsync(true);
        _grid.SelectionChanged += (_, _) => UpdateButtons();
        _grid.DoubleTapped += (_, e) =>
        {
            var tile = FindTile(e.OriginalSource as DependencyObject);
            if (tile != null) OpenViewer(tile.Item);
        };
        _grid.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter && _grid.SelectedItem is PhotoTile t) { e.Handled = true; OpenViewer(t.Item); }
        };
        _grid.ContainerContentChanging += async (_, e) =>
        {
            if (!e.InRecycleQueue && e.ItemIndex >= _grid.Items.Count - 10 && _hasMore && !_loading) await LoadAsync(false);
        };
        top.Children[1].Visibility = Visibility.Collapsed;
        header.Children[1].Visibility = Visibility.Collapsed;
        UpdateButtons();
        Refresh();
    }

    static PhotoTile? FindTile(DependencyObject? d)
    {
        while (d != null && d is not PhotoTile) d = VisualTreeHelper.GetParent(d);
        return d as PhotoTile;
    }

    string Format => _format.SelectedIndex == 1 ? "jpeg" : "original";

    void UpdateButtons()
    {
        int n = _grid.SelectedItems.Count;
        _save.IsEnabled = n > 0;
        _zip.IsEnabled = n > 0;
        ((TextBlock)((StackPanel)_save.Content).Children[1]).Text = n > 1 ? $"Save {n} to PC" : "Save to PC";
    }

    /// Called when the iPhone connects, unlocks or goes away.
    public void Refresh()
    {
        bool open = _s.Unlocked;
        var header = (Grid)((StackPanel)_root.Children[0]).Children[0];
        header.Children[1].Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        ((StackPanel)_root.Children[0]).Children[1].Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        if (!open)
        {
            _shown = false;
            _content.Children.Clear();
            _content.Children.Add(Gate.Build(_win, _s, "your photos"));
            _count.Text = "";
            return;
        }
        if (_shown) return;
        _shown = true;
        _content.Children.Clear();
        _content.Children.Add(_grid);
        _ = ReloadAllAsync();
    }

    async Task ReloadAllAsync()
    {
        try
        {
            var n = await _s.Api.GetJsonAsync(CompanionApi.Phone("/_nx_usb/photos/albums"));
            var keep = _albums.SelectedIndex >= 0 && _albums.SelectedIndex < _albumIds.Count ? _albumIds[_albums.SelectedIndex] : null;
            _shown = false;
            _albums.Items.Clear();
            _albumIds.Clear();
            foreach (var a in J.A(n, "albums"))
            {
                _albumIds.Add(J.S(a, "id"));
                var count = J.LN(a, "count");
                _albums.Items.Add(J.S(a, "title") + (count != null ? $"  ({count})" : ""));
            }
            var index = keep != null ? _albumIds.IndexOf(keep) : -1;
            _albums.SelectedIndex = _albumIds.Count == 0 ? -1 : Math.Max(0, index);
            _shown = true;
        }
        catch (ApiException e) when (e.Status == 401) { _s.ForgetUnlock(); return; }
        catch (Exception e) { _win.ShowMessage("Couldn't read albums: " + e.Message, true); }
        await LoadAsync(true);
    }

    async Task LoadAsync(bool reset)
    {
        if (_loading && !reset) return;
        if (reset)
        {
            _generation++;
            _items.Clear();
            _grid.Items.Clear();
            _hasMore = false;
        }
        var gen = _generation;
        _loading = true;
        _more.Visibility = Visibility.Collapsed;
        try
        {
            var album = _albums.SelectedIndex >= 0 && _albums.SelectedIndex < _albumIds.Count ? _albumIds[_albums.SelectedIndex] : "all";
            var kind = _kind.SelectedIndex switch { 1 => "photo", 2 => "video", _ => "all" };
            var url = $"/_nx_usb/photos/items?album={J.Q(album)}&offset={_items.Count}&limit=120&q={J.Q(_search.Text.Trim())}&kind={kind}";
            var n = await _s.Api.GetJsonAsync(CompanionApi.Phone(url));
            if (gen != _generation) return;
            foreach (var it in J.A(n, "items"))
            {
                var item = new PhotoItem(J.S(it, "id"), J.S(it, "name"), J.D(it, "date"), J.B(it, "is_video"), J.D(it, "duration"));
                _items.Add(item);
                var tile = new PhotoTile(item);
                _grid.Items.Add(tile);
                _ = tile.LoadAsync(_s.Api, () => gen == _generation);
            }
            _total = J.LN(n, "total") ?? _items.Count;
            _hasMore = J.B(n, "has_more");
            _count.Text = _total == 0 ? "No items" : $"{_items.Count:N0} of {_total:N0} items";
        }
        catch (ApiException e) when (e.Status == 401) { _s.ForgetUnlock(); }
        catch (Exception e)
        {
            if (gen == _generation) _win.ShowMessage("Couldn't read photos: " + e.Message, true);
        }
        finally
        {
            if (gen == _generation)
            {
                _loading = false;
                _more.Visibility = _hasMore ? Visibility.Visible : Visibility.Collapsed;
            }
        }
    }

    List<PhotoItem> Selected() => _grid.SelectedItems.OfType<PhotoTile>().Select(t => t.Item).ToList();

    List<object> EngineItems(IEnumerable<PhotoItem> items) =>
        items.Select(p => (object)new Dictionary<string, string> { ["kind"] = "photo", ["id"] = p.Id, ["name"] = p.Name, ["format"] = Format }).ToList();

    void SaveSelected()
    {
        var sel = Selected();
        if (sel.Count == 0) return;
        _win.Transfers.Add(new TransferJob
        {
            Kind = "save",
            Label = sel.Count == 1 ? sel[0].Name : $"{sel.Count} photos",
            Items = EngineItems(sel),
        });
    }

    public void Save(PhotoItem item) => _win.Transfers.Add(new TransferJob { Kind = "save", Label = item.Name, Items = EngineItems(new[] { item }) });

    async Task ZipSelectedAsync()
    {
        var sel = Selected();
        if (sel.Count == 0) return;
        var path = await _win.PickZipAsync("NewExplorer Photos");
        if (path == null) return;
        _win.Transfers.Add(new TransferJob { Kind = "zip", Label = Path.GetFileName(path), Items = EngineItems(sel), ZipPath = path });
    }

    void OpenViewer(PhotoItem item)
    {
        var index = _items.IndexOf(item);
        if (index >= 0) _win.ShowViewer(_items, index, Format, Save);
    }
}
