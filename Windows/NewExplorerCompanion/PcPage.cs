using System.Diagnostics;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.System;
using Windows.UI.Core;

namespace NewExplorerCompanion;

/// One row of a This PC list: Windows' own picture or icon for the file, the name, size and date.
public sealed class PcRow : Grid
{
    static readonly SemaphoreSlim Thumbs = new(4);
    public PcEntry Entry { get; }
    readonly Border _iconHost = new() { Width = 24, Height = 24 };
    bool _thumbAsked;

    public PcRow(PcEntry e)
    {
        Entry = e;
        ColumnSpacing = 10;
        Padding = new Thickness(2, 6, 2, 6);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(26) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(80) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(150) });
        var glyph = e.IsPlace ? e.Glyph : e.IsDir ? Ui.Glyph.Folder : Ui.Glyph.Document;
        _iconHost.Child = new FontIcon
        {
            Glyph = glyph,
            FontSize = 18,
            Foreground = e.IsDir ? Ui.Brush("AccentTextFillColorPrimaryBrush") : Ui.Brush("TextFillColorSecondaryBrush"),
        };
        var name = Ui.Text(e.Name, wrap: false);
        UIElement nameCell = name;
        if (e.Note.Length > 0) nameCell = Ui.Stack(0, Orientation.Vertical, name, Ui.Caption(e.Note));
        var size = Ui.Text(e.IsPlace ? "" : e.IsDir ? "Folder" : Fmt.Bytes(e.Size), secondary: true, wrap: false);
        var date = Ui.Text(Fmt.Date(e.Mtime), secondary: true, wrap: false);
        Add(_iconHost, 0); Add(nameCell, 1); Add(size, 2); Add(date, 3);
        if (!e.IsDir) Loaded += async (_, _) => await LoadThumbAsync();
    }

    void Add(UIElement el, int col)
    {
        if (el is FrameworkElement fe) fe.VerticalAlignment = VerticalAlignment.Center;
        SetColumn((FrameworkElement)el, col);
        Children.Add(el);
    }

    // Only rows that come into view ask, a few at a time.
    async Task LoadThumbAsync()
    {
        if (_thumbAsked) return;
        _thumbAsked = true;
        await Thumbs.WaitAsync();
        try
        {
            var file = await Windows.Storage.StorageFile.GetFileFromPathAsync(Entry.Path);
            using var thumb = await file.GetThumbnailAsync(Windows.Storage.FileProperties.ThumbnailMode.SingleItem, 48,
                Windows.Storage.FileProperties.ThumbnailOptions.UseCurrentScale);
            if (thumb == null || thumb.Size == 0) return;
            var bmp = new BitmapImage { DecodePixelWidth = 48 };
            await bmp.SetSourceAsync(thumb);
            _iconHost.Child = new Image { Source = bmp, Stretch = Stretch.Uniform, Width = 24, Height = 24 };
        }
        catch { }
        finally { Thumbs.Release(); }
    }
}

/// One pane: Back, Up, the address, Go to, the ⋯ menu, search with Subfolders, and the list.
public sealed class PcPane : Grid
{
    readonly PcPage _page;
    public int Index { get; }
    public string Folder { get; private set; } = "";
    public bool SearchMode { get; private set; }
    readonly Stack<string> _back = new();
    List<PcEntry> _all = new();
    List<PcEntry> _shown = new();
    List<string> _crumbPaths = new();
    string _emptyText = "";
    CancellationTokenSource? _searchCts;
    readonly DispatcherTimer _debounce = new() { Interval = TimeSpan.FromMilliseconds(350) };
    readonly BreadcrumbBar _crumbs = new();
    readonly TextBox _search = new() { PlaceholderText = "Search this folder" };
    readonly CheckBox _sub = new() { Content = "Subfolders", MinWidth = 0 };
    readonly ProgressRing _ring = new() { Width = 16, Height = 16, IsActive = false };
    readonly ListView _list = new() { SelectionMode = ListViewSelectionMode.Extended };
    readonly TextBlock _empty = Ui.Text("", secondary: true);
    readonly TextBlock _status = Ui.Caption("");
    readonly Button _backButton, _upButton;
    bool _settingText;
    int _gen;

    public event Action<PcPane>? Activated;

    public PcPane(PcPage page, int index)
    {
        _page = page;
        Index = index;
        RowSpacing = 8;
        _backButton = Ui.IconButton("", "Back", async (_, _) => await GoBackAsync());
        _upButton = Ui.IconButton(Ui.Glyph.Up, "Up one folder (Backspace)", async (_, _) => await GoUpAsync());
        var goTo = Ui.IconButton("", "Type a folder's address", async (_, _) => await GoToAsync());
        var more = Ui.IconButton("", "More");
        var menu = new MenuFlyout();
        menu.Opening += (_, _) => _page.FillPaneMenu(menu, this);
        more.Flyout = menu;
        _crumbs.VerticalAlignment = VerticalAlignment.Center;
        _crumbs.ItemClicked += async (_, e) =>
        {
            if (e.Index >= 0 && e.Index < _crumbPaths.Count) await OpenAsync(_crumbPaths[e.Index]);
        };
        var bar = Ui.Columns(2, (_backButton, Ui.Auto), (_upButton, Ui.Auto), (_crumbs, Ui.Star()), (goTo, Ui.Auto), (more, Ui.Auto));

        _sub.VerticalAlignment = VerticalAlignment.Center;
        _ring.VerticalAlignment = VerticalAlignment.Center;
        var searchRow = Ui.Columns(10, (_search, Ui.Star()), (_sub, Ui.Auto), (_ring, Ui.Auto));
        _search.TextChanged += (_, _) => { if (!_settingText) SearchChanged(); };
        _sub.Checked += (_, _) => SearchChanged();
        _sub.Unchecked += (_, _) => SearchChanged();
        _debounce.Tick += async (_, _) => { _debounce.Stop(); await RunSearchAsync(_search.Text.Trim()); };

        var header = Ui.Columns(10,
            (new Border(), Ui.Px(26)),
            (Ui.Caption("Name"), Ui.Star()),
            (Ui.Caption("Size"), Ui.Px(80)),
            (Ui.Caption("Modified"), Ui.Px(150)));
        header.Padding = new Thickness(14, 2, 18, 0);

        var rowStyle = new Style(typeof(ListViewItem));
        rowStyle.Setters.Add(new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch));
        rowStyle.Setters.Add(new Setter(FrameworkElement.MinHeightProperty, 38.0));
        _list.ItemContainerStyle = rowStyle;
        _list.SelectionChanged += (_, _) => UpdateStatus();
        _list.DoubleTapped += async (_, e) =>
        {
            if (Find(e.OriginalSource as DependencyObject) is { } row) await ActivateAsync(row.Entry);
        };
        _list.KeyDown += async (_, e) => await OnKeyAsync(e);
        _list.RightTapped += (_, e) =>
        {
            var row = Find(e.OriginalSource as DependencyObject);
            e.Handled = true;
            if (row == null)
            {
                var m = new MenuFlyout();
                _page.FillPaneMenu(m, this);
                m.ShowAt(_list, new FlyoutShowOptions { Position = e.GetPosition(_list) });
                return;
            }
            if (!_list.SelectedItems.Contains(row)) { _list.SelectedItems.Clear(); _list.SelectedItems.Add(row); }
            _page.ItemMenu(this, row).ShowAt(row, new FlyoutShowOptions { Position = e.GetPosition(row) });
        };

        var listHost = new Grid();
        listHost.Children.Add(_list);
        _empty.HorizontalAlignment = HorizontalAlignment.Center;
        _empty.VerticalAlignment = VerticalAlignment.Center;
        _empty.TextAlignment = TextAlignment.Center;
        _empty.Margin = new Thickness(24);
        listHost.Children.Add(_empty);

        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Place(bar, 0); Place(searchRow, 1); Place(header, 2); Place(listHost, 3); Place(_status, 4);
        _status.Margin = new Thickness(8, 0, 8, 0);
        AddHandler(GotFocusEvent, new RoutedEventHandler((_, _) => Activated?.Invoke(this)), true);
        AddHandler(PointerPressedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, _) => Activated?.Invoke(this)), true);
    }

    void Place(FrameworkElement el, int row)
    {
        SetRow(el, row);
        Children.Add(el);
    }

    static PcRow? Find(DependencyObject? d)
    {
        while (d != null && d is not PcRow) d = VisualTreeHelper.GetParent(d);
        return d as PcRow;
    }

    static bool Down(VirtualKey k) => InputKeyboardSource.GetKeyStateForCurrentThread(k).HasFlag(CoreVirtualKeyStates.Down);

    public string Title => Folder.Length == 0 ? "This PC"
        : Path.GetFileName(PcFs.Trim(Folder)) is { Length: > 0 } n ? n : Folder.TrimEnd('\\');

    /// The selected files and folders; drives and places are only opened.
    public List<PcEntry> Selected() => _list.SelectedItems.OfType<PcRow>().Select(r => r.Entry).Where(e => !e.IsPlace).ToList();

    public void SelectAll() => _list.SelectAll();

    public bool Shows(string folder) => Folder.Length > 0 && PcFs.Same(Folder, folder);

    public async Task OpenAsync(string folder, bool remember = true, string? select = null)
    {
        var gen = ++_gen;
        CancelSearch();
        List<PcEntry> items;
        var hidden = _page.Settings.Hidden;
        try
        {
            items = await Task.Run(() => folder.Length == 0 ? PcFs.Roots() : PcFs.List(folder, hidden));
        }
        catch (Exception e)
        {
            if (gen == _gen) _page.Message($"Couldn't open {(folder.Length == 0 ? "This PC" : folder)}: {e.Message}", true);
            return;
        }
        if (gen != _gen) return;
        if (remember && Folder != folder) _back.Push(Folder);
        Folder = folder;
        _all = items;
        SearchMode = false;
        _settingText = true;
        _search.Text = "";
        _settingText = false;
        _sub.IsEnabled = folder.Length > 0;
        UpdateCrumbs();
        Show(items, folder.Length == 0 ? "No drives found." : "This folder is empty.");
        if (select != null)
        {
            var row = _list.Items.OfType<PcRow>().FirstOrDefault(r => PcFs.Same(r.Entry.Path, select));
            if (row != null) { _list.SelectedItem = row; _list.ScrollIntoView(row); }
        }
        _page.PaneMoved(this);
    }

    /// Lists the folder again, or runs the search again, keeping the place in the list.
    public async Task ReloadAsync(string? select = null)
    {
        if (SearchMode) { await RunSearchAsync(_search.Text.Trim()); return; }
        if (Folder.Length > 0 && !Directory.Exists(Folder))
        {
            // The folder went away (deleted, renamed or the drive was removed): go to the nearest one that is left.
            var up = Folder;
            while (up.Length > 0 && !Directory.Exists(up)) up = Directory.GetParent(PcFs.Trim(up))?.FullName ?? "";
            await OpenAsync(up, remember: false);
            return;
        }
        var keep = select ?? _list.SelectedItems.OfType<PcRow>().FirstOrDefault()?.Entry.Path;
        await OpenAsync(Folder, remember: false, select: keep);
    }

    async Task GoBackAsync()
    {
        while (_back.Count > 0)
        {
            var p = _back.Pop();
            if (p.Length == 0 || Directory.Exists(p)) { await OpenAsync(p, remember: false); return; }
        }
    }

    async Task GoUpAsync()
    {
        if (SearchMode) { await OpenAsync(Folder, remember: false); return; }
        if (Folder.Length == 0) return;
        var parent = Directory.GetParent(PcFs.Trim(Folder))?.FullName ?? "";
        await OpenAsync(parent, select: Folder);
    }

    async Task GoToAsync()
    {
        var typed = await Ui.AskText(_page.Root, "Go to a folder", Folder, "Open");
        if (typed == null) return;
        var p = Environment.ExpandEnvironmentVariables(typed.Trim().Trim('"'));
        if (p.Equals("This PC", StringComparison.OrdinalIgnoreCase)) { await OpenAsync(""); return; }
        if (p.Length == 2 && p[1] == ':') p += "\\";
        if (File.Exists(p)) { await OpenAsync(Path.GetDirectoryName(p) ?? "", select: p); return; }
        if (!Directory.Exists(p)) { _page.Message("Windows can't find " + p, true); return; }
        await OpenAsync(Path.GetFullPath(p));
    }

    void UpdateCrumbs()
    {
        var names = new List<string> { "This PC" };
        _crumbPaths = new List<string> { "" };
        if (Folder.Length > 0)
        {
            var root = Path.GetPathRoot(Folder) ?? Folder;
            names.Add(root.TrimEnd('\\'));
            _crumbPaths.Add(root);
            var cur = root;
            foreach (var part in Folder[root.Length..].Split('\\', StringSplitOptions.RemoveEmptyEntries))
            {
                cur = Path.Combine(cur, part);
                names.Add(part);
                _crumbPaths.Add(cur);
            }
        }
        _crumbs.ItemsSource = names;
        _backButton.IsEnabled = _back.Count > 0;
        _upButton.IsEnabled = Folder.Length > 0 || SearchMode;
    }

    void Show(List<PcEntry> entries, string emptyText)
    {
        _shown = entries;
        _emptyText = emptyText;
        _list.Items.Clear();
        foreach (var e in PcFs.Sorted(entries, _page.Settings.Keys[Index], _page.Settings.Reversed[Index]))
            _list.Items.Add(new PcRow(e));
        _empty.Text = emptyText;
        _empty.Visibility = _list.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        UpdateStatus();
    }

    public void Resort() => Show(_shown, _emptyText);

    void UpdateStatus()
    {
        int n = _list.Items.Count, s = _list.SelectedItems.Count;
        var text = SearchMode ? (n == 1 ? "1 match" : $"{n} matches") + (n >= PcPage.SearchLimit ? $" (the first {PcPage.SearchLimit})" : "")
            : n == 1 ? "1 item" : $"{n} items";
        if (s > 0) text += $"  ·  {s} selected";
        _status.Text = text;
        _upButton.IsEnabled = Folder.Length > 0 || SearchMode;
    }

    void CancelSearch()
    {
        _debounce.Stop();
        _searchCts?.Cancel();
        _searchCts = null;
        _ring.IsActive = false;
    }

    void SearchChanged()
    {
        var q = _search.Text.Trim();
        if (_sub.IsChecked == true && Folder.Length > 0 && q.Length > 0)
        {
            _debounce.Stop();
            _debounce.Start();
            return;
        }
        CancelSearch();
        bool wasSearching = SearchMode;
        SearchMode = false;
        UpdateCrumbs();
        var shown = q.Length == 0 ? _all : _all.Where(e => e.Name.Contains(q, StringComparison.CurrentCultureIgnoreCase)).ToList();
        Show(shown, q.Length == 0 ? "This folder is empty." : $"Nothing in this folder matches “{q}”.");
        if (wasSearching && q.Length == 0 && _list.Items.Count > 0) _list.ScrollIntoView(_list.Items[0]);
    }

    async Task RunSearchAsync(string q)
    {
        if (q.Length == 0 || Folder.Length == 0) { SearchChanged(); return; }
        CancelSearch();
        var cts = new CancellationTokenSource();
        _searchCts = cts;
        _ring.IsActive = true;
        var folder = Folder;
        var hidden = _page.Settings.Hidden;
        try
        {
            var found = await Task.Run(() => PcFs.Search(folder, q, hidden, PcPage.SearchLimit, cts.Token));
            if (cts.IsCancellationRequested || folder != Folder) return;
            SearchMode = true;
            UpdateCrumbs();
            Show(found, $"Nothing in this folder or below matches “{q}”.");
        }
        catch (OperationCanceledException) { }
        catch (Exception e) { if (!cts.IsCancellationRequested) _page.Message("Search stopped: " + e.Message, true); }
        finally { if (_searchCts == cts) _ring.IsActive = false; }
    }

    public async Task ActivateAsync(PcEntry e)
    {
        if (e.IsDir) await OpenAsync(e.Path);
        else _page.OpenFile(e.Path);
    }

    /// For a search result: open its folder with it selected.
    public Task ShowInFolderAsync(PcEntry e) => OpenAsync(Path.GetDirectoryName(PcFs.Trim(e.Path)) ?? "", select: e.Path);

    async Task OnKeyAsync(Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        bool ctrl = Down(VirtualKey.Control);
        switch (e.Key)
        {
            case VirtualKey.Enter when _list.SelectedItem is PcRow row:
                e.Handled = true; await ActivateAsync(row.Entry); break;
            case VirtualKey.Back:
                e.Handled = true; await GoUpAsync(); break;
            case VirtualKey.Delete when Selected().Count > 0:
                e.Handled = true; await _page.DeleteAsync(this); break;
            case VirtualKey.F2:
                e.Handled = true; await _page.RenameAsync(this); break;
            case VirtualKey.F5:
                e.Handled = true; await ReloadAsync(); break;
            case VirtualKey.C when ctrl:
                e.Handled = true; _page.CopyToClipboard(this, cut: false); break;
            case VirtualKey.X when ctrl:
                e.Handled = true; _page.CopyToClipboard(this, cut: true); break;
            case VirtualKey.V when ctrl:
                e.Handled = true; await _page.PasteAsync(this); break;
        }
    }
}

/// This PC: every drive and the usual places, in two panes or tabs, with copy, move, rename, delete,
/// ZIP, search, Info and Send to iPhone.
public sealed class PcPage : UserControl
{
    public const int SearchLimit = 500;
    const long AutoChecksumLimit = 64L * 1024 * 1024;
    readonly MainWindow _win;
    public PcSettings Settings { get; } = PcSettings.Load();
    readonly PcPane[] _panes;
    readonly Border[] _cards = new Border[2];
    PcPane _active;
    readonly Grid _body = new() { ColumnSpacing = 12 };
    readonly ToggleButton _panesButton = new() { Content = "Two panes" };
    readonly ToggleButton _tabsButton = new() { Content = "Tabs" };
    readonly StackPanel _tabStrip = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    readonly ToggleButton[] _tabButtons = { new(), new() };

    // The page's own clipboard, shared by both panes.
    List<string> _clip = new();
    bool _clipCut;

    // The running copy, move, ZIP or extract.
    bool _busy;
    CancellationTokenSource? _opCts;
    readonly Border _progress;
    readonly TextBlock _progName = new() { TextTrimming = TextTrimming.CharacterEllipsis, FontWeight = Ui.SemiBold };
    readonly TextBlock _progMetrics = Ui.Caption("");
    readonly ProgressBar _progBar = new() { Minimum = 0, Maximum = 100 };

    public XamlRoot Root => _win.Content.XamlRoot;

    public PcPage(MainWindow win)
    {
        _win = win;
        _panes = new[] { new PcPane(this, 0), new PcPane(this, 1) };
        _active = _panes[Settings.Tabs ? Settings.Tab : 0];

        _panesButton.Click += (_, _) => SetTabs(false);
        _tabsButton.Click += (_, _) => SetTabs(true);
        var header = Ui.Columns(12, (Ui.Title("This PC"), Ui.Star()), (Ui.Row(6, _panesButton, _tabsButton), Ui.Auto));
        header.Padding = new Thickness(36, 28, 36, 12);

        for (int i = 0; i < 2; i++)
        {
            int k = i;
            _tabButtons[i].Click += (_, _) => { Settings.Tab = k; Settings.Save(); ApplyMode(); };
            _tabStrip.Children.Add(_tabButtons[i]);
            _panes[i].Activated += p => _active = p;
            _cards[i] = Ui.Card(_panes[i], 12);
            _body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetColumn(_cards[i], i);
            _body.Children.Add(_cards[i]);
        }
        _tabStrip.Margin = new Thickness(36, 0, 36, 10);
        _body.Margin = new Thickness(24, 0, 24, 12);

        var cancel = Ui.Button("Cancel", Ui.Glyph.Cancel, click: (_, _) => _opCts?.Cancel());
        cancel.VerticalAlignment = VerticalAlignment.Center;
        var icon = Ui.Icon(Ui.Glyph.Copy, 18);
        icon.VerticalAlignment = VerticalAlignment.Center;
        _progress = new Border
        {
            Child = Ui.Columns(14, (icon, Ui.Auto), (Ui.Stack(4, Orientation.Vertical, _progName, _progMetrics, _progBar), Ui.Star()), (cancel, Ui.Auto)),
            Padding = new Thickness(18, 12, 18, 12),
            Margin = new Thickness(24, 0, 24, 12),
            CornerRadius = new CornerRadius(12),
            Background = Ui.Brush("CardBackgroundFillColorDefaultBrush"),
            BorderBrush = Ui.Brush("CardStrokeColorDefaultBrush"),
            BorderThickness = new Thickness(1),
            Visibility = Visibility.Collapsed,
        };

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.Children.Add(header);
        Grid.SetRow(_tabStrip, 1); root.Children.Add(_tabStrip);
        Grid.SetRow(_body, 2); root.Children.Add(_body);
        Grid.SetRow(_progress, 3); root.Children.Add(_progress);
        Content = root;
        ApplyMode();
        for (int i = 0; i < 2; i++) _ = _panes[i].OpenAsync(Settings.Paths[i], remember: false);
    }

    public void Message(string text, bool isError) => _win.ShowMessage(text, isError);

    void SetTabs(bool tabs)
    {
        if (tabs) Settings.Tab = _active.Index;
        Settings.Tabs = tabs;
        Settings.Save();
        ApplyMode();
    }

    void ApplyMode()
    {
        _panesButton.IsChecked = !Settings.Tabs;
        _tabsButton.IsChecked = Settings.Tabs;
        _tabStrip.Visibility = Settings.Tabs ? Visibility.Visible : Visibility.Collapsed;
        _body.ColumnSpacing = Settings.Tabs ? 0 : 12;
        for (int i = 0; i < 2; i++)
        {
            bool show = !Settings.Tabs || Settings.Tab == i;
            _cards[i].Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            _body.ColumnDefinitions[i].Width = show ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
            _tabButtons[i].IsChecked = Settings.Tab == i;
            UpdateTab(i);
        }
        if (Settings.Tabs) _active = _panes[Settings.Tab];
    }

    void UpdateTab(int i)
    {
        _tabButtons[i].Content = _panes[i].Title;
        ToolTipService.SetToolTip(_tabButtons[i], _panes[i].Folder.Length == 0 ? "This PC" : _panes[i].Folder);
    }

    public void PaneMoved(PcPane pane)
    {
        Settings.Paths[pane.Index] = pane.Folder;
        Settings.Save();
        UpdateTab(pane.Index);
    }

    async Task ReloadAllAsync()
    {
        foreach (var p in _panes) await p.ReloadAsync();
    }

    public void OpenFile(string path)
    {
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
        catch (Exception e) { Message("Windows couldn't open " + Path.GetFileName(path) + ": " + e.Message, true); }
    }

    static MenuFlyoutItem Item(string text, string glyph, Func<Task> act, string keys = "")
    {
        var m = new MenuFlyoutItem { Text = text, Icon = Ui.Icon(glyph), Command = new Command(act) };
        if (keys.Length > 0) m.KeyboardAcceleratorTextOverride = keys;
        return m;
    }

    /// The ⋯ menu, also shown by a right-click on an empty part of the list.
    public void FillPaneMenu(MenuFlyout m, PcPane pane)
    {
        m.Items.Clear();
        if (pane.Folder.Length > 0)
        {
            var paste = Item(_clip.Count == 0 ? "Paste here" : $"Paste {_clip.Count} here", "", () => PasteAsync(pane), "Ctrl+V");
            paste.IsEnabled = _clip.Count > 0 && !pane.SearchMode;
            m.Items.Add(paste);
            var nf = Item("New folder", Ui.Glyph.NewFolder, () => NewFolderAsync(pane));
            nf.IsEnabled = !pane.SearchMode;
            m.Items.Add(nf);
            m.Items.Add(Item("Select all", Ui.Glyph.SelectAll, () => { pane.SelectAll(); return Task.CompletedTask; }, "Ctrl+A"));
            m.Items.Add(new MenuFlyoutSeparator());
        }
        m.Items.Add(Item("Refresh", Ui.Glyph.Refresh, () => pane.ReloadAsync(), "F5"));
        var hidden = new ToggleMenuFlyoutItem { Text = "Show hidden files", IsChecked = Settings.Hidden };
        hidden.Click += async (_, _) =>
        {
            Settings.Hidden = !Settings.Hidden;
            Settings.Save();
            await ReloadAllAsync();
        };
        m.Items.Add(hidden);
        var sort = new MenuFlyoutSubItem { Text = "Sort by" };
        foreach (var key in Enum.GetValues<PcSortKey>())
        {
            bool current = Settings.Keys[pane.Index] == key;
            var label = key == PcSortKey.Date ? "Date modified" : key.ToString();
            if (current) label += Settings.Reversed[pane.Index] ? "  (reversed)" : "";
            var item = new ToggleMenuFlyoutItem { Text = label, IsChecked = current };
            item.Click += (_, _) =>
            {
                // Choosing the current order again reverses it, like on the iPhone.
                Settings.Reversed[pane.Index] = current ? !Settings.Reversed[pane.Index] : false;
                Settings.Keys[pane.Index] = key;
                Settings.Save();
                pane.Resort();
            };
            sort.Items.Add(item);
        }
        m.Items.Add(sort);
    }

    /// The right-click menu of the selected items.
    public MenuFlyout ItemMenu(PcPane pane, PcRow row)
    {
        var m = new MenuFlyout();
        if (row.Entry.IsPlace)
        {
            m.Items.Add(Item("Open", Ui.Glyph.Folder, () => pane.OpenAsync(row.Entry.Path)));
            return m;
        }
        var sel = pane.Selected();
        if (sel.Count == 1)
        {
            var e = sel[0];
            m.Items.Add(Item("Open", e.IsDir ? Ui.Glyph.Folder : "", () => pane.ActivateAsync(e), "Enter"));
            if (!e.IsDir && e.Name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                m.Items.Add(Item("Extract here", Ui.Glyph.Zip, () => ExtractAsync(pane, e)));
            if (pane.SearchMode) m.Items.Add(Item("Show in folder", Ui.Glyph.Folder, () => pane.ShowInFolderAsync(e)));
            m.Items.Add(new MenuFlyoutSeparator());
        }
        m.Items.Add(Item("Copy", Ui.Glyph.Copy, () => { CopyToClipboard(pane, false); return Task.CompletedTask; }, "Ctrl+C"));
        m.Items.Add(Item("Cut", "", () => { CopyToClipboard(pane, true); return Task.CompletedTask; }, "Ctrl+X"));
        if (sel.Count == 1) m.Items.Add(Item("Rename", Ui.Glyph.Rename, () => RenameAsync(pane), "F2"));
        m.Items.Add(Item("Create ZIP", Ui.Glyph.Zip, () => ZipAsync(pane)));
        if (sel.Any(e => !e.IsDir)) m.Items.Add(Item("Send to iPhone", Ui.Glyph.Phone, () => { SendToIphone(pane); return Task.CompletedTask; }));
        if (sel.Count == 1) m.Items.Add(Item("Info", Ui.Glyph.Info, () => ShowInfoAsync(sel[0])));
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(Item("Delete", Ui.Glyph.Delete, () => DeleteAsync(pane), "Delete"));
        return m;
    }

    // Copy and Cut.

    public void CopyToClipboard(PcPane pane, bool cut)
    {
        var sel = pane.Selected();
        if (sel.Count == 0) return;
        _clip = sel.Select(e => e.Path).ToList();
        _clipCut = cut;
        var what = sel.Count == 1 ? $"“{sel[0].Name}”" : $"{sel.Count} items";
        Message($"{(cut ? "Cut" : "Copied")} {what}. Open a folder and press Ctrl+V or choose Paste here.", false);
    }

    public async Task PasteAsync(PcPane pane)
    {
        if (pane.Folder.Length == 0 || pane.SearchMode) { Message("Open a folder first, then paste there.", true); return; }
        if (_clip.Count == 0) { Message("Copy or cut something first.", true); return; }
        var sources = _clip.Where(PcFs.Exists).ToList();
        if (sources.Count < _clip.Count) Message("Some copied items aren't there any more and were left out.", true);
        if (sources.Count == 0) { _clip.Clear(); return; }
        await PasteItemsAsync(sources, pane.Folder, _clipCut);
    }

    async Task<(PcConflict choice, bool forAll)> AskConflictAsync(string name, bool more)
    {
        var all = new CheckBox { Content = "Do the same for the rest" };
        var body = Ui.Stack(12, Orientation.Vertical, Ui.Text("This folder already has an item with that name."));
        if (more) body.Children.Add(all);
        var dialog = new ContentDialog
        {
            XamlRoot = Root,
            Title = $"“{name}” is already here",
            Content = body,
            PrimaryButtonText = "Replace",
            SecondaryButtonText = "Keep both",
            CloseButtonText = "Skip",
            DefaultButton = ContentDialogButton.Secondary,
            Style = Ui.Res<Style>("DefaultContentDialogStyle"),
        };
        var r = await dialog.ShowAsync();
        var choice = r switch
        {
            ContentDialogResult.Primary => PcConflict.Replace,
            ContentDialogResult.Secondary => PcConflict.KeepBoth,
            _ => PcConflict.Skip,
        };
        return (choice, all.IsChecked == true);
    }

    sealed class Meter
    {
        public long Total, Done;
        readonly Stopwatch _clock = Stopwatch.StartNew();
        readonly Queue<(double t, long bytes)> _samples = new();
        long _lastDraw = -1000;

        public bool Due()
        {
            var now = _clock.ElapsedMilliseconds;
            if (now - _lastDraw < 150) return false;
            _lastDraw = now;
            return true;
        }

        /// Bytes per second over the last few seconds.
        public double Speed()
        {
            var t = _clock.Elapsed.TotalSeconds;
            _samples.Enqueue((t, Done));
            while (_samples.Count > 1 && t - _samples.Peek().t > 3) _samples.Dequeue();
            var (t0, b0) = _samples.Peek();
            return t - t0 > 0.3 ? (Done - b0) / (t - t0) : 0;
        }
    }

    void DrawMeter(Meter m)
    {
        if (m.Total <= 0) { _progBar.IsIndeterminate = true; _progMetrics.Text = Fmt.Bytes(m.Done); return; }
        _progBar.IsIndeterminate = false;
        var pct = Math.Min(100, m.Done * 100.0 / m.Total);
        _progBar.Value = pct;
        var speed = m.Speed();
        var text = $"{Fmt.Bytes(m.Done)} of {Fmt.Bytes(m.Total)}  ·  {pct:0}%";
        if (speed > 0)
        {
            text += $"  ·  {Fmt.Bytes(speed)}/s";
            var left = TimeSpan.FromSeconds((m.Total - m.Done) / speed);
            text += left.TotalMinutes >= 1 ? $"  ·  {(int)left.TotalMinutes} min {left.Seconds} s left" : $"  ·  {Math.Max(1, (int)left.TotalSeconds)} s left";
        }
        _progMetrics.Text = text;
    }

    void StartProgress(string label)
    {
        _busy = true;
        _opCts = new CancellationTokenSource();
        _progName.Text = label;
        _progMetrics.Text = "";
        _progBar.IsIndeterminate = true;
        _progBar.Value = 0;
        _progress.Visibility = Visibility.Visible;
    }

    void EndProgress()
    {
        _busy = false;
        _opCts?.Dispose();
        _opCts = null;
        _progress.Visibility = Visibility.Collapsed;
    }

    async Task CopyFileAsync(string from, string to, Meter m, CancellationToken token)
    {
        const int Chunk = 4 * 1024 * 1024;
        var info = new FileInfo(from);
        await using (var src = new FileStream(from, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, Chunk, FileOptions.Asynchronous | FileOptions.SequentialScan))
        await using (var dst = new FileStream(to, FileMode.CreateNew, FileAccess.Write, FileShare.None, Chunk, FileOptions.Asynchronous))
        {
            if (info.Length > 0) dst.SetLength(info.Length);
            var buf = new byte[Chunk];
            int n;
            while ((n = await src.ReadAsync(buf.AsMemory(0, Chunk), token)) > 0)
            {
                await dst.WriteAsync(buf.AsMemory(0, n), token);
                m.Done += n;
                if (m.Due()) DrawMeter(m);
            }
        }
        try { File.SetLastWriteTimeUtc(to, info.LastWriteTimeUtc); } catch { }
    }

    async Task CopyTreeAsync(string from, string to, Meter m, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (File.Exists(from)) { await CopyFileAsync(from, to, m, token); return; }
        Directory.CreateDirectory(to);
        var opts = new EnumerationOptions { IgnoreInaccessible = false, AttributesToSkip = 0, RecurseSubdirectories = false };
        foreach (var child in Directory.EnumerateFileSystemEntries(from, "*", opts).ToList())
            await CopyTreeAsync(child, Path.Combine(to, Path.GetFileName(child)), m, token);
    }

    static void Hide(string path, bool hidden)
    {
        try
        {
            var a = File.GetAttributes(path);
            File.SetAttributes(path, hidden ? a | FileAttributes.Hidden : a & ~FileAttributes.Hidden);
        }
        catch { }
    }

    /// Copies (or moves) items into a folder. Each item goes in under a hidden .NX- name and gets its real name only
    /// when complete. Replace keeps the old item aside until then, so a stop or an error never loses it.
    async Task PasteItemsAsync(List<string> sources, string dest, bool move)
    {
        if (_busy) { Message("Wait for the current copy to finish, or cancel it.", true); return; }
        foreach (var s in sources)
        {
            if (PcFs.IsDir(s) && PcFs.IsInside(dest, s)) { Message($"“{Path.GetFileName(PcFs.Trim(s))}” can't go inside itself.", true); return; }
        }
        StartProgress((move ? "Moving " : "Copying ") + (sources.Count == 1 ? Path.GetFileName(PcFs.Trim(sources[0])) : $"{sources.Count} items") + " to " + dest);
        var token = _opCts!.Token;
        var m = new Meter();
        int done = 0;
        var finished = new List<string>();
        (PcConflict choice, bool forAll)? always = null;
        try
        {
            // Only what has to be copied counts towards the total; a move on the same drive is a rename.
            m.Total = await Task.Run(() => sources.Where(s => !(move && PcFs.SameVolume(s, dest))).Sum(s => PcFs.SizeOf(s, token)), token);
            DrawMeter(m);
            for (int i = 0; i < sources.Count; i++)
            {
                token.ThrowIfCancellationRequested();
                var src = sources[i];
                var name = Path.GetFileName(PcFs.Trim(src));
                var target = Path.Combine(dest, name);
                bool replace = false;
                if (PcFs.Exists(target))
                {
                    if (PcFs.Same(src, target))
                    {
                        // Pasting into the item's own folder: a copy gets a new name, a move has nothing to do.
                        if (move) { finished.Add(src); done++; continue; }
                        target = Path.Combine(dest, PcFs.UniqueName(dest, name));
                    }
                    else
                    {
                        var answer = always ?? await AskConflictAsync(name, i < sources.Count - 1);
                        if (answer.forAll) always = answer;
                        if (answer.choice == PcConflict.Skip)
                        {
                            if (!(move && PcFs.SameVolume(src, dest))) m.Total -= await Task.Run(() => PcFs.SizeOf(src, token), token);
                            continue;
                        }
                        if (answer.choice == PcConflict.KeepBoth) target = Path.Combine(dest, PcFs.UniqueName(dest, name));
                        else if (PcFs.IsDir(target) && PcFs.IsInside(src, target)) { Message($"“{name}” is inside the folder it would replace, so it was skipped.", true); continue; }
                        else replace = true;
                    }
                }
                var stamp = Guid.NewGuid().ToString("N")[..8];
                string? backup = null;
                if (move && PcFs.SameVolume(src, dest))
                {
                    if (replace) { backup = Path.Combine(dest, $".NX-old-{stamp}-{name}"); PcFs.MoveItem(target, backup); Hide(backup, true); }
                    try { PcFs.MoveItem(src, target); }
                    catch { if (backup != null) PcFs.MoveItem(backup, target); throw; }
                }
                else
                {
                    var temp = Path.Combine(dest, $".NX-{stamp}-{name}");
                    try
                    {
                        if (PcFs.IsDir(src)) { Directory.CreateDirectory(temp); Hide(temp, true); }
                        await CopyTreeAsync(src, temp, m, token);
                        Hide(temp, true);
                    }
                    catch
                    {
                        PcFs.TryDeleteForever(temp);
                        throw;
                    }
                    if (replace) { backup = Path.Combine(dest, $".NX-old-{stamp}-{name}"); PcFs.MoveItem(target, backup); Hide(backup, true); }
                    try { PcFs.MoveItem(temp, target); }
                    catch
                    {
                        if (backup != null) PcFs.MoveItem(backup, target);
                        PcFs.TryDeleteForever(temp);
                        throw;
                    }
                    Hide(target, (File.GetAttributes(src) & FileAttributes.Hidden) != 0);
                    if (move) await Task.Run(() => PcFs.DeleteForever(src));
                }
                if (backup != null) await Task.Run(() => PcFs.TryDeleteForever(backup));
                finished.Add(src);
                done++;
                DrawMeter(m);
            }
            Message(done == 0 ? "Nothing was pasted." : (move ? "Moved " : "Copied ") + (done == 1 ? "1 item." : $"{done} items."), false);
        }
        catch (OperationCanceledException)
        {
            Message($"Stopped. {done} of {sources.Count} items were {(move ? "moved" : "copied")}; nothing half-finished was left behind.", true);
        }
        catch (Exception e)
        {
            Message($"{(move ? "Moving" : "Copying")} stopped: {e.Message}", true);
        }
        finally
        {
            // A cut keeps only what still has to move, so Paste carries on from there.
            if (move)
            {
                _clip = _clip.Where(c => !finished.Any(f => PcFs.Same(f, c))).ToList();
                if (_clip.Count == 0) _clipCut = false;
            }
            EndProgress();
            await ReloadAllAsync();
        }
    }

    /// Runs a ZIP or an extract with the progress bar and Cancel.
    async Task RunAsync(string label, Func<CancellationToken, string> work, string doneText)
    {
        if (_busy) { Message("Wait for the current copy to finish, or cancel it.", true); return; }
        StartProgress(label);
        var token = _opCts!.Token;
        try
        {
            var result = await Task.Run(() => work(token), token);
            Message(doneText + " " + Path.GetFileName(result), false);
            EndProgress();
            foreach (var p in _panes) await p.ReloadAsync(p.Shows(Path.GetDirectoryName(result) ?? "") ? result : null);
            return;
        }
        catch (OperationCanceledException) { Message("Stopped. Nothing half-finished was left behind.", true); }
        catch (Exception e) { Message(label + " stopped: " + e.Message, true); }
        EndProgress();
        await ReloadAllAsync();
    }

    // Folder actions.

    public async Task NewFolderAsync(PcPane pane)
    {
        var dir = pane.Folder;
        if (dir.Length == 0 || pane.SearchMode) return;
        var name = await Ui.AskText(Root, "New folder", PcFs.UniqueName(dir, "New folder"), "Create");
        if (name == null) return;
        if (PcFs.BadName(name) is { } why) { Message(why, true); return; }
        var path = Path.Combine(dir, name);
        if (PcFs.Exists(path)) { Message($"“{name}” is already here.", true); return; }
        try { Directory.CreateDirectory(path); }
        catch (Exception e) { Message("Couldn't create the folder: " + e.Message, true); return; }
        await pane.ReloadAsync(path);
    }

    public async Task RenameAsync(PcPane pane)
    {
        var sel = pane.Selected();
        if (sel.Count != 1) return;
        var e = sel[0];
        var name = await Ui.AskText(Root, "Rename", e.Name, "Rename");
        if (name == null || name == e.Name) return;
        if (PcFs.BadName(name) is { } why) { Message(why, true); return; }
        var dir = Path.GetDirectoryName(PcFs.Trim(e.Path))!;
        var to = Path.Combine(dir, name);
        if (PcFs.Exists(to) && !string.Equals(name, e.Name, StringComparison.OrdinalIgnoreCase)) { Message($"“{name}” is already here.", true); return; }
        try { await Task.Run(() => PcFs.Rename(e.Path, to)); }
        catch (Exception x) { Message("Couldn't rename: " + x.Message, true); return; }
        _clip = _clip.Select(c => PcFs.Same(c, e.Path) ? to : c).ToList();
        foreach (var p in _panes) await p.ReloadAsync(p == pane ? to : null);
    }

    public async Task DeleteAsync(PcPane pane)
    {
        var sel = pane.Selected();
        if (sel.Count == 0) return;
        var what = sel.Count == 1 ? $"“{sel[0].Name}”" : $"{sel.Count} items";
        bool bin = PcFs.HasRecycleBin(sel[0].Path);
        var ok = bin
            ? await Ui.Confirm(Root, "Move to the Recycle Bin?", $"{what} will go to the Recycle Bin. You can restore them from there.", "Delete")
            : await Ui.Confirm(Root, "Delete for good?", $"This drive has no Recycle Bin, so {what} will be deleted for good. This can't be undone.", "Delete");
        if (!ok) return;
        var paths = sel.Select(e => e.Path).ToList();
        try
        {
            var complete = await Task.Run(() => PcFs.Recycle(paths));
            if (!complete) Message("Windows stopped before deleting everything.", true);
            else Message(sel.Count == 1 ? "Deleted." : $"Deleted {sel.Count} items.", false);
        }
        catch (Exception e) { Message(e.Message, true); }
        _clip = _clip.Where(PcFs.Exists).ToList();
        await ReloadAllAsync();
    }

    public async Task ZipAsync(PcPane pane)
    {
        var sel = pane.Selected();
        if (sel.Count == 0) return;
        var dir = Path.GetDirectoryName(PcFs.Trim(sel[0].Path))!;
        var suggested = sel.Count == 1 ? (sel[0].IsDir ? sel[0].Name : Path.GetFileNameWithoutExtension(sel[0].Name)) + ".zip" : "Archive.zip";
        var name = await Ui.AskText(Root, "Create ZIP", PcFs.UniqueName(dir, suggested), "Create");
        if (name == null) return;
        if (!name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)) name += ".zip";
        if (PcFs.BadName(name) is { } why) { Message(why, true); return; }
        if (PcFs.Exists(Path.Combine(dir, name))) { Message($"“{name}” is already here.", true); return; }
        var zip = Path.Combine(dir, name);
        var items = sel.Select(e => e.Path).ToList();
        await RunAsync("Creating " + name, t => { PcFs.Zip(items, zip, t); return zip; }, "Created");
    }

    public async Task ExtractAsync(PcPane pane, PcEntry e)
    {
        await RunAsync("Extracting " + e.Name, t => PcFs.Unzip(e.Path, t), "Extracted to");
    }

    public void SendToIphone(PcPane pane)
    {
        var sel = pane.Selected();
        var files = sel.Where(e => !e.IsDir).Select(e => e.Path).ToList();
        if (files.Count == 0) return;
        var phone = _win.IphoneFiles;
        if (!phone.CanReceive)
        {
            Message("Connect and unlock your iPhone first. Files go to the folder open on the iPhone Files page.", true);
            return;
        }
        phone.Receive(files);
        var skipped = sel.Count - files.Count;
        Message($"Sending {(files.Count == 1 ? "1 file" : $"{files.Count} files")} to {phone.Destination}."
            + (skipped > 0 ? " Folders can't be sent yet, so they were left out." : ""), skipped > 0);
    }

    // Info.

    async Task ShowInfoAsync(PcEntry e)
    {
        var list = new StackPanel { Spacing = 10, MinWidth = 440 };
        TextBlock Value(string text, bool mono = false)
        {
            var t = new TextBlock { Text = text, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap };
            if (mono) { t.FontFamily = new FontFamily("Cascadia Mono, Consolas"); t.FontSize = 12; }
            return t;
        }
        void Add(string label, UIElement value) => list.Children.Add(Ui.Stack(2, Orientation.Vertical, Ui.Caption(label), value));

        FileSystemInfo info = e.IsDir ? new DirectoryInfo(e.Path) : new FileInfo(e.Path);
        var ext = Path.GetExtension(e.Name).TrimStart('.').ToUpperInvariant();
        Add("Name", Value(e.Name));
        Add("Kind", Value(e.IsDir ? "Folder" : ext.Length > 0 ? ext + " file" : "File"));
        var size = Value(e.IsDir ? "Calculating…" : $"{Fmt.Bytes(e.Size)} ({e.Size:N0} bytes)");
        Add("Size", size);
        TextBlock? contains = null;
        if (e.IsDir) { contains = Value("Calculating…"); Add("Contains", contains); }
        try
        {
            Add("Created", Value(Fmt.Date(PcFs.Unix(info.CreationTimeUtc))));
            Add("Modified", Value(Fmt.Date(PcFs.Unix(info.LastWriteTimeUtc))));
        }
        catch { }
        Add("Where", Value(Path.GetDirectoryName(PcFs.Trim(e.Path)) ?? ""));

        var cts = new CancellationTokenSource();
        TextBlock? sha = null, md5 = null;
        Button? calc = null;
        if (!e.IsDir)
        {
            sha = Value(e.Size <= AutoChecksumLimit ? "Calculating…" : "Not calculated yet", mono: true);
            md5 = Value(e.Size <= AutoChecksumLimit ? "Calculating…" : "Not calculated yet", mono: true);
            Add("SHA-256", sha);
            Add("MD5", md5);
            if (e.Size > AutoChecksumLimit)
            {
                calc = Ui.Button("Calculate checksums", Ui.Glyph.Shield);
                list.Children.Add(calc);
            }
        }

        async Task Checksums()
        {
            if (sha == null || md5 == null) return;
            sha.Text = md5.Text = "Calculating…";
            if (calc != null) calc.IsEnabled = false;
            try
            {
                var (s, m) = await Task.Run(() => PcFs.Checksums(e.Path, cts.Token));
                sha.Text = s; md5.Text = m;
            }
            catch (OperationCanceledException) { }
            catch (Exception x) { sha.Text = md5.Text = "Couldn't read the file: " + x.Message; }
        }
        if (calc != null) calc.Click += async (_, _) => await Checksums();

        var dialog = new ContentDialog
        {
            XamlRoot = Root,
            Title = "Info",
            Content = new ScrollViewer { Content = list, MaxHeight = 560 },
            CloseButtonText = "Close",
            Style = Ui.Res<Style>("DefaultContentDialogStyle"),
        };
        if (e.IsDir)
        {
            _ = Task.Run(() => PcFs.FolderTotals(e.Path, cts.Token), cts.Token).ContinueWith(t =>
            {
                if (cts.IsCancellationRequested) return;
                if (t.IsCompletedSuccessfully)
                {
                    var (bytes, files, folders) = t.Result;
                    size.Text = $"{Fmt.Bytes(bytes)} ({bytes:N0} bytes)";
                    contains!.Text = $"{files:N0} files and {folders:N0} folders";
                }
                else size.Text = contains!.Text = "Couldn't count everything inside.";
            }, TaskScheduler.FromCurrentSynchronizationContext());
        }
        else if (e.Size <= AutoChecksumLimit) _ = Checksums();
        await dialog.ShowAsync();
        cts.Cancel();
    }
}
