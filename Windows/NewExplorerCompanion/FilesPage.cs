using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace NewExplorerCompanion;

public sealed record PhoneEntry(string Name, string Path, bool IsDir, long Size, double Mtime, string Note);

/// One row of the iPhone file list.
public sealed class FileRow : Grid
{
    public PhoneEntry Entry { get; }

    public FileRow(PhoneEntry e)
    {
        Entry = e;
        ColumnSpacing = 12;
        Padding = new Thickness(4, 8, 4, 8);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(28) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(110) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(190) });
        var icon = new FontIcon
        {
            Glyph = e.IsDir ? Ui.Glyph.Folder : Ui.Glyph.Document,
            FontSize = 18,
            Foreground = e.IsDir ? Ui.Brush("AccentTextFillColorPrimaryBrush") : Ui.Brush("TextFillColorSecondaryBrush"),
        };
        var name = Ui.Text(e.Name, wrap: false);
        UIElement nameCell = name;
        if (e.Note.Length > 0) nameCell = Ui.Stack(0, Orientation.Vertical, name, Ui.Caption(e.Note));
        var size = Ui.Text(e.IsDir ? "Folder" : Fmt.Bytes(e.Size), secondary: true, wrap: false);
        var date = Ui.Text(Fmt.Date(e.Mtime), secondary: true, wrap: false);
        Add(icon, 0); Add(nameCell, 1); Add(size, 2); Add(date, 3);
    }

    void Add(UIElement el, int col)
    {
        if (el is FrameworkElement fe) fe.VerticalAlignment = VerticalAlignment.Center;
        SetColumn((FrameworkElement)el, col);
        Children.Add(el);
    }
}

/// iPhone Files: places on the iPhone, folders, search, upload by button or drag and drop, new folder,
/// rename, delete, Save to PC and ZIP.
public sealed class FilesPage : UserControl
{
    readonly MainWindow _win;
    readonly CompanionState _s;
    readonly Grid _root = new();
    readonly Grid _content = new();
    readonly StackPanel _top;
    readonly ComboBox _places = new() { MinWidth = 200, PlaceholderText = "Place" };
    readonly BreadcrumbBar _crumbs = new();
    readonly AutoSuggestBox _search = new() { PlaceholderText = "Search this folder", Width = 240, QueryIcon = new SymbolIcon(Symbol.Find) };
    readonly ListView _list = new() { SelectionMode = ListViewSelectionMode.Extended, Padding = new Thickness(24, 0, 24, 24) };
    readonly TextBlock _empty = Ui.Text("", secondary: true);
    readonly Button _up, _save, _zip, _rename, _delete, _newFolder, _upload;
    readonly Border _dropHint;
    List<PhoneRoot> _roots = new();
    string _root2 = "", _path = "/";
    bool _shown, _searching;
    int _generation;

    public FilesPage(MainWindow win, CompanionState s)
    {
        _win = win;
        _s = s;
        _up = Ui.IconButton(Ui.Glyph.Up, "Up one folder", async (_, _) => await OpenAsync(ParentOf(_path)));
        _newFolder = Ui.Button("New folder", Ui.Glyph.NewFolder, click: async (_, _) => await NewFolderAsync());
        _upload = Ui.Button("Upload", Ui.Glyph.Upload, click: async (_, _) => await PickUploadAsync());
        _save = Ui.Button("Save to PC", Ui.Glyph.Save, accent: true, click: (_, _) => SaveSelected());
        _zip = Ui.IconButton(Ui.Glyph.Zip, "Save as ZIP", async (_, _) => await ZipSelectedAsync());
        _rename = Ui.IconButton(Ui.Glyph.Rename, "Rename", async (_, _) => await RenameAsync());
        _delete = Ui.IconButton(Ui.Glyph.Delete, "Delete", async (_, _) => await DeleteAsync());
        var refresh = Ui.IconButton(Ui.Glyph.Refresh, "Refresh", async (_, _) => await OpenAsync(_path));

        var header = Ui.Columns(12,
            (Ui.Title("iPhone Files"), Ui.Star()),
            (Ui.Row(8, _rename, _delete, _zip, refresh, _newFolder, _upload, _save), Ui.Auto));
        _crumbs.VerticalAlignment = VerticalAlignment.Center;
        var nav = Ui.Columns(10, (_places, Ui.Auto), (_up, Ui.Auto), (_crumbs, Ui.Star()), (_search, Ui.Auto));
        var columns = Ui.Columns(12,
            (new Border { Width = 28 }, Ui.Px(28)),
            (Ui.Caption("Name"), Ui.Star()),
            (Ui.Caption("Size"), Ui.Px(110)),
            (Ui.Caption("Modified"), Ui.Px(190)));
        columns.Padding = new Thickness(20, 6, 28, 0);
        _top = Ui.Stack(14, Orientation.Vertical, header, nav, columns);
        _top.Padding = new Thickness(36, 28, 36, 4);

        var rowStyle = new Style(typeof(ListViewItem));
        rowStyle.Setters.Add(new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch));
        rowStyle.Setters.Add(new Setter(FrameworkElement.MinHeightProperty, 40.0));
        _list.ItemContainerStyle = rowStyle;
        _list.SelectionChanged += (_, _) => UpdateButtons();
        _list.DoubleTapped += async (_, e) =>
        {
            if (Find(e.OriginalSource as DependencyObject) is { } row) await ActivateAsync(row.Entry);
        };
        _list.KeyDown += async (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter && _list.SelectedItem is FileRow row) { e.Handled = true; await ActivateAsync(row.Entry); }
            else if (e.Key == Windows.System.VirtualKey.Delete && _list.SelectedItems.Count > 0) { e.Handled = true; await DeleteAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Back) { e.Handled = true; await OpenAsync(ParentOf(_path)); }
            else if (e.Key == Windows.System.VirtualKey.F2) { e.Handled = true; await RenameAsync(); }
        };
        _list.RightTapped += (_, e) =>
        {
            if (Find(e.OriginalSource as DependencyObject) is not { } row) return;
            if (!_list.SelectedItems.Contains(row)) { _list.SelectedItems.Clear(); _list.SelectedItems.Add(row); }
            BuildMenu(row).ShowAt(row, new FlyoutShowOptions { Position = e.GetPosition(row) });
            e.Handled = true;
        };

        _places.SelectionChanged += async (_, _) =>
        {
            if (!_shown || _places.SelectedIndex < 0 || _places.SelectedIndex >= _roots.Count) return;
            _root2 = _roots[_places.SelectedIndex].Id;
            await OpenAsync("/");
        };
        _crumbs.ItemClicked += async (_, e) =>
        {
            var parts = _path.Trim('/').Split('/', StringSplitOptions.RemoveEmptyEntries);
            await OpenAsync(e.Index == 0 ? "/" : "/" + string.Join('/', parts.Take(e.Index)));
        };
        _search.QuerySubmitted += async (_, e) => await SearchAsync(e.QueryText.Trim());
        _search.TextChanged += async (_, e) =>
        {
            if (e.Reason == AutoSuggestionBoxTextChangeReason.UserInput && _search.Text.Length == 0 && _searching) await OpenAsync(_path);
        };

        _dropHint = new Border
        {
            Child = Ui.Row(10, Ui.Icon(Ui.Glyph.Upload, 18), Ui.Strong("Drop to copy to your iPhone")),
            Padding = new Thickness(20, 12, 20, 12),
            CornerRadius = new CornerRadius(10),
            Background = Ui.Brush("AccentFillColorDefaultBrush"),
            RequestedTheme = ElementTheme.Dark,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(0, 0, 0, 28),
            Visibility = Visibility.Collapsed,
            IsHitTestVisible = false,
        };
        AllowDrop = true;
        DragOver += (_, e) =>
        {
            if (!_s.Unlocked || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.DragUIOverride.Caption = "Copy to iPhone";
            _dropHint.Visibility = Visibility.Visible;
        };
        DragLeave += (_, _) => _dropHint.Visibility = Visibility.Collapsed;
        Drop += async (_, e) =>
        {
            _dropHint.Visibility = Visibility.Collapsed;
            if (!_s.Unlocked || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            var items = await e.DataView.GetStorageItemsAsync();
            var files = items.OfType<StorageFile>().Select(f => f.Path).Where(p => !string.IsNullOrEmpty(p)).ToList();
            if (items.Any(i => i is StorageFolder)) _win.ShowMessage("Folders can't be dropped yet; drop the files inside them.", true);
            Upload(files);
        };

        _root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _root.Children.Add(_top);
        Grid.SetRow(_content, 1);
        _root.Children.Add(_content);
        Content = _root;
        UpdateButtons();
        Refresh();
    }

    static FileRow? Find(DependencyObject? d)
    {
        while (d != null && d is not FileRow) d = VisualTreeHelper.GetParent(d);
        return d as FileRow;
    }

    static string ParentOf(string p)
    {
        var t = p.TrimEnd('/');
        var i = t.LastIndexOf('/');
        return i <= 0 ? "/" : t[..i];
    }

    static string Join(string dir, string name) => dir == "/" ? "/" + name : dir.TrimEnd('/') + "/" + name;

    List<FileRow> SelectedRows() => _list.SelectedItems.OfType<FileRow>().ToList();

    void UpdateButtons()
    {
        var sel = SelectedRows();
        bool files = sel.Count > 0 && sel.All(r => !r.Entry.IsDir);
        _save.IsEnabled = files;
        _zip.IsEnabled = files;
        _rename.IsEnabled = sel.Count == 1;
        _delete.IsEnabled = sel.Count > 0;
        _up.IsEnabled = _path != "/" || _searching;
        _newFolder.IsEnabled = !_searching;
        _upload.IsEnabled = !_searching;
        ((TextBlock)((StackPanel)_save.Content).Children[1]).Text = sel.Count > 1 ? $"Save {sel.Count} to PC" : "Save to PC";
    }

    public void Refresh()
    {
        bool open = _s.Unlocked;
        foreach (var c in _top.Children.Skip(1)) c.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        ((Grid)_top.Children[0]).Children[1].Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        if (!open)
        {
            _shown = false;
            _content.Children.Clear();
            _content.Children.Add(Gate.Build(_win, _s, "its files"));
            return;
        }
        var roots = _s.Roots.Where(r => r.Id != "photos").ToList();
        if (_shown && roots.Select(r => r.Id).SequenceEqual(_roots.Select(r => r.Id))) return;
        _shown = false;
        _roots = roots;
        _places.Items.Clear();
        foreach (var r in _roots) _places.Items.Add(r.Title);
        _content.Children.Clear();
        _content.Children.Add(_list);
        _content.Children.Add(_empty);
        _content.Children.Add(_dropHint);
        _empty.HorizontalAlignment = HorizontalAlignment.Center;
        _empty.VerticalAlignment = VerticalAlignment.Center;
        var keep = _roots.FindIndex(r => r.Id == _root2);
        _places.SelectedIndex = _roots.Count == 0 ? -1 : Math.Max(0, keep);
        if (_places.SelectedIndex >= 0) _root2 = _roots[_places.SelectedIndex].Id;
        _shown = true;
        _ = OpenAsync(keep >= 0 ? _path : "/");
    }

    void Show(IEnumerable<PhoneEntry> entries, string emptyText)
    {
        _list.Items.Clear();
        foreach (var e in entries.OrderBy(e => !e.IsDir).ThenBy(e => e.Name, StringComparer.CurrentCultureIgnoreCase))
            _list.Items.Add(new FileRow(e));
        _empty.Text = emptyText;
        _empty.Visibility = _list.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        UpdateButtons();
    }

    static PhoneEntry Entry(System.Text.Json.Nodes.JsonNode? n, string dir, bool search) =>
        new(J.S(n, "name"),
            J.SN(n, "path") ?? Join(dir, J.S(n, "name")),
            J.B(n, "is_dir"),
            J.L(n, "size"),
            J.D(n, "mtime"),
            search ? (J.S(n, "note") is { Length: > 0 } note ? "in " + note : "") : (J.SN(n, "note") ?? ""));

    async Task OpenAsync(string path)
    {
        if (_root2.Length == 0) return;
        var gen = ++_generation;
        _searching = false;
        _search.Text = "";
        try
        {
            var n = await _s.Api.GetJsonAsync(CompanionApi.Phone($"/_nx_usb/files/list?root={J.Q(_root2)}&path={J.Q(path)}"));
            if (gen != _generation) return;
            _path = path;
            var parts = path.Trim('/').Split('/', StringSplitOptions.RemoveEmptyEntries);
            var crumbs = new List<string> { _places.SelectedItem as string ?? "iPhone" };
            crumbs.AddRange(parts);
            _crumbs.ItemsSource = crumbs;
            Show(J.A(n, "entries").Select(e => Entry(e, path, false)), "This folder is empty. Drop files here to copy them to your iPhone.");
        }
        catch (ApiException e) when (e.Status == 401) { _s.ForgetUnlock(); }
        catch (Exception e) { if (gen == _generation) _win.ShowMessage("Couldn't open the folder: " + e.Message, true); }
    }

    async Task SearchAsync(string q)
    {
        if (q.Length == 0) { await OpenAsync(_path); return; }
        var gen = ++_generation;
        try
        {
            var n = await _s.Api.GetJsonAsync(CompanionApi.Phone($"/_nx_usb/files/search?root={J.Q(_root2)}&path={J.Q(_path)}&q={J.Q(q)}"));
            if (gen != _generation) return;
            _searching = true;
            Show(J.A(n, "results").Select(e => Entry(e, _path, true)), $"Nothing here matches “{q}”.");
        }
        catch (ApiException e) when (e.Status == 401) { _s.ForgetUnlock(); }
        catch (Exception e) { _win.ShowMessage("Search failed: " + e.Message, true); }
    }

    async Task ActivateAsync(PhoneEntry e)
    {
        if (e.IsDir) await OpenAsync(e.Path);
        else Save(new[] { e });
    }

    MenuFlyout BuildMenu(FileRow row)
    {
        var m = new MenuFlyout();
        MenuFlyoutItem Item(string text, string glyph, Func<Task> act) =>
            new() { Text = text, Icon = Ui.Icon(glyph), Command = new Command(act) };
        var sel = SelectedRows();
        if (sel.Count == 1 && row.Entry.IsDir) m.Items.Add(Item("Open", Ui.Glyph.Folder, () => OpenAsync(row.Entry.Path)));
        if (sel.All(r => !r.Entry.IsDir))
        {
            m.Items.Add(Item(sel.Count > 1 ? $"Save {sel.Count} to PC" : "Save to PC", Ui.Glyph.Save, () => { SaveSelected(); return Task.CompletedTask; }));
            m.Items.Add(Item("Save as ZIP", Ui.Glyph.Zip, ZipSelectedAsync));
        }
        if (sel.Count == 1) m.Items.Add(Item("Rename", Ui.Glyph.Rename, RenameAsync));
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(Item("Delete", Ui.Glyph.Delete, DeleteAsync));
        return m;
    }

    List<object> EngineItems(IEnumerable<PhoneEntry> entries) =>
        entries.Select(e => (object)new Dictionary<string, string> { ["kind"] = "file", ["root"] = _root2, ["path"] = e.Path, ["name"] = e.Name }).ToList();

    void Save(IReadOnlyList<PhoneEntry> entries)
    {
        if (entries.Count == 0) return;
        _win.Transfers.Add(new TransferJob
        {
            Kind = "save",
            Label = entries.Count == 1 ? entries[0].Name : $"{entries.Count} files",
            Items = EngineItems(entries),
        });
    }

    void SaveSelected() => Save(SelectedRows().Where(r => !r.Entry.IsDir).Select(r => r.Entry).ToList());

    async Task ZipSelectedAsync()
    {
        var sel = SelectedRows().Where(r => !r.Entry.IsDir).Select(r => r.Entry).ToList();
        if (sel.Count == 0) return;
        var path = await _win.PickZipAsync(sel.Count == 1 ? Path.GetFileNameWithoutExtension(sel[0].Name) : "NewExplorer Files");
        if (path == null) return;
        _win.Transfers.Add(new TransferJob { Kind = "zip", Label = Path.GetFileName(path), Items = EngineItems(sel), ZipPath = path });
    }

    async Task NewFolderAsync()
    {
        var name = await Ui.AskText(XamlRoot, "New folder", "New Folder", "Create");
        if (name == null) return;
        await Call(HttpMethod.Post, $"/_nx_usb/files/mkdir?root={J.Q(_root2)}&path={J.Q(Join(_path, name))}", "Couldn't create the folder");
        await OpenAsync(_path);
    }

    async Task RenameAsync()
    {
        var sel = SelectedRows();
        if (sel.Count != 1) return;
        var e = sel[0].Entry;
        var name = await Ui.AskText(XamlRoot, "Rename", e.Name, "Rename");
        if (name == null || name == e.Name) return;
        var to = Join(ParentOf(e.Path), name);
        if (await Call(HttpMethod.Post, $"/_nx_usb/files/rename?root={J.Q(_root2)}&from={J.Q(e.Path)}&to={J.Q(to)}", "Couldn't rename"))
            _win.ShowMessage("Renamed to " + name, false);
        await Reload();
    }

    async Task DeleteAsync()
    {
        var sel = SelectedRows();
        if (sel.Count == 0) return;
        var what = sel.Count == 1 ? $"“{sel[0].Entry.Name}”" : $"{sel.Count} items";
        if (!await Ui.Confirm(XamlRoot, "Delete from your iPhone?", $"{what} will be deleted from your iPhone. This can't be undone.", "Delete")) return;
        int done = 0;
        foreach (var r in sel)
            if (await Call(HttpMethod.Delete, $"/_nx_usb/files/item?root={J.Q(_root2)}&path={J.Q(r.Entry.Path)}", "Couldn't delete " + r.Entry.Name)) done++;
        if (done > 0) _win.ShowMessage(done == 1 ? "Deleted." : $"Deleted {done} items.", false);
        await Reload();
    }

    Task Reload() => _searching ? SearchAsync(_search.Text.Trim()) : OpenAsync(_path);

    async Task<bool> Call(HttpMethod method, string path, string failure)
    {
        try
        {
            await _s.Api.SendJsonAsync(method, CompanionApi.Phone(path), null);
            return true;
        }
        catch (ApiException e) when (e.Status == 401) { _s.ForgetUnlock(); return false; }
        catch (Exception e) { _win.ShowMessage(failure + ": " + e.Message, true); return false; }
    }

    async Task PickUploadAsync()
    {
        var files = await _win.PickFilesAsync();
        Upload(files);
    }

    /// This PC sends files here: to the iPhone folder open on this page, once the iPhone is unlocked.
    public bool CanReceive => _s.Unlocked && _root2.Length > 0;
    public string Destination => (_roots.FirstOrDefault(r => r.Id == _root2)?.Title ?? "your iPhone") + (_path == "/" ? "" : _path);
    public void Receive(List<string> files) => Upload(files);

    void Upload(List<string> files)
    {
        if (files.Count == 0 || _root2.Length == 0) return;
        var root = _root2;
        var folder = _path;
        _win.Transfers.Add(new TransferJob
        {
            Kind = "upload",
            Label = files.Count == 1 ? Path.GetFileName(files[0]) : $"{files.Count} files to your iPhone",
            Files = files,
            Root = root,
            Folder = folder,
            Done = () => { if (_root2 == root && _path == folder && !_searching) _ = OpenAsync(folder); },
        });
    }
}

/// A command that runs an async action, for menu items.
public sealed class Command(Func<Task> run) : System.Windows.Input.ICommand
{
    public event EventHandler? CanExecuteChanged { add { } remove { } }
    public bool CanExecute(object? parameter) => true;
    public async void Execute(object? parameter) => await run();
}
