using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.Storage.Pickers;
using Windows.System;

namespace NewExplorerCompanion;

/// The window: a Mica background, a title bar drawn into the content, a navigation pane on the left,
/// the transfer bar at the bottom and a full-window photo viewer.
public sealed class MainWindow : Window
{
    public CompanionState State { get; }
    public TransferQueue Transfers { get; }
    readonly NavigationView _nav = new();
    readonly Grid _pageHost = new();
    readonly HomePage _home;
    readonly PhotosPage _photos;
    readonly FilesPage _files;
    readonly PcPage _pc;
    readonly SettingsPage _settings;
    readonly InfoBar _toast = new() { IsClosable = true, MaxWidth = 560, Visibility = Visibility.Collapsed };
    readonly Grid _viewer = new() { Visibility = Visibility.Collapsed };
    readonly Image _viewerImage = new() { Stretch = Stretch.Uniform };
    readonly TextBlock _viewerName = new() { FontWeight = Ui.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
    readonly TextBlock _viewerNote = new() { Opacity = 0.75 };
    readonly ProgressRing _viewerRing = new() { Width = 40, Height = 40 };
    IReadOnlyList<PhotoItem> _viewerItems = Array.Empty<PhotoItem>();
    int _viewerIndex;
    string _viewerFormat = "jpeg";
    Action<PhotoItem>? _viewerSave;
    int _viewerGen;
    Button? _viewerClose;
    DispatcherTimer? _toastTimer;
    readonly IntPtr _hwnd;

    public MainWindow(Options options)
    {
        Title = "NewExplorer Companion";
        _hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true;
        try
        {
            AppWindow.TitleBar.ExtendsContentIntoTitleBar = true;
            AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
            AppWindow.TitleBar.ButtonBackgroundColor = Colors.Transparent;
            AppWindow.TitleBar.ButtonInactiveBackgroundColor = Colors.Transparent;
        }
        catch { }
        try { AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "app.ico")); } catch { }

        var baseUri = options.UiUrl ?? new Uri($"http://127.0.0.1:{Engine.ConfiguredUiPort()}/");
        State = new CompanionState(new CompanionApi(baseUri), DispatcherQueue);
        Transfers = new TransferQueue(State, (m, err) => ShowMessage(m, err));
        _home = new HomePage(this, State);
        _photos = new PhotosPage(this, State);
        _files = new FilesPage(this, State);
        _pc = new PcPage(this);
        _settings = new SettingsPage(this, State);

        // Title bar.
        var appIcon = new Image
        {
            Width = 18, Height = 18, Margin = new Thickness(16, 0, 12, 0),
            Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "app.ico"))),
        };
        var titleText = Ui.Caption("NewExplorer Companion", secondary: false);
        titleText.VerticalAlignment = VerticalAlignment.Center;
        var titleBar = new Grid { Height = 48, Background = new SolidColorBrush(Colors.Transparent) };
        titleBar.Children.Add(Ui.Row(0, appIcon, titleText));
        ((StackPanel)titleBar.Children[0]).VerticalAlignment = VerticalAlignment.Center;

        // Navigation.
        _nav.PaneDisplayMode = NavigationViewPaneDisplayMode.Left;
        _nav.IsBackButtonVisible = NavigationViewBackButtonVisible.Collapsed;
        _nav.IsSettingsVisible = true;
        _nav.OpenPaneLength = 232;
        _nav.IsPaneToggleButtonVisible = true;
        _nav.MenuItems.Add(NavItem("Home", Ui.Glyph.Home, "home"));
        _nav.MenuItems.Add(NavItem("This PC", Ui.Glyph.Pc, "pc"));
        _nav.MenuItems.Add(NavItem("Photos", Ui.Glyph.Photos, "photos"));
        _nav.MenuItems.Add(NavItem("iPhone Files", Ui.Glyph.Folder, "files"));
        _nav.SelectionChanged += (_, e) =>
        {
            if (e.IsSettingsSelected) ShowPage(_settings);
            else if (e.SelectedItem is NavigationViewItem item) ShowPage((item.Tag as string) switch
            {
                "photos" => _photos,
                "files" => _files,
                "pc" => _pc,
                _ => _home,
            });
        };

        // Content: the page, the transfer bar under it, and messages on top.
        var contentGrid = new Grid();
        contentGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        contentGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        contentGrid.Children.Add(_pageHost);
        Grid.SetRow(Transfers.View, 1);
        contentGrid.Children.Add(Transfers.View);
        _toast.HorizontalAlignment = HorizontalAlignment.Right;
        _toast.VerticalAlignment = VerticalAlignment.Top;
        _toast.Margin = new Thickness(0, 16, 24, 0);
        _toast.Translation = new System.Numerics.Vector3(0, 0, 32);
        _toast.Shadow = new ThemeShadow();
        // A closed InfoBar still casts its shadow, so keep it out of the layout until a message shows.
        _toast.Closed += (_, _) => _toast.Visibility = Visibility.Collapsed;
        contentGrid.Children.Add(_toast);
        Grid.SetRowSpan(_toast, 2);
        _nav.Content = contentGrid;

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.Children.Add(titleBar);
        Grid.SetRow(_nav, 1);
        root.Children.Add(_nav);
        BuildViewer();
        Grid.SetRowSpan(_viewer, 2);
        root.Children.Add(_viewer);
        root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler(OnKeyDown), true);
        // Windows 10 has no Mica; use the plain window background there.
        if (!Microsoft.UI.Composition.SystemBackdrops.MicaController.IsSupported())
            root.Background = Ui.Brush("SolidBackgroundFillColorBaseBrush");
        Content = root;
        SetTitleBar(titleBar);

        SizeAndCenter(1220, 800);
        State.Changed += () =>
        {
            _home.Refresh();
            _photos.Refresh();
            _files.Refresh();
            _settings.Refresh();
        };
        Navigate(options.Page ?? "home");
        State.StartPolling();
    }

    /// The iPhone Files page, where This PC sends files to the iPhone folder that is open there.
    public FilesPage IphoneFiles => _files;

    static NavigationViewItem NavItem(string text, string glyph, string tag) =>
        new() { Content = text, Icon = Ui.Icon(glyph), Tag = tag };

    void ShowPage(UIElement page)
    {
        if (_pageHost.Children.Count == 1 && _pageHost.Children[0] == page) return;
        _pageHost.Children.Clear();
        _pageHost.Children.Add(page);
        page.Transitions = new TransitionCollection { new EntranceThemeTransition { FromVerticalOffset = 24 } };
    }

    public void Navigate(string page)
    {
        if (page == "settings") { _nav.SelectedItem = _nav.SettingsItem; ShowPage(_settings); return; }
        foreach (var o in _nav.MenuItems)
        {
            if (o is NavigationViewItem item && (string)item.Tag == page) { _nav.SelectedItem = item; return; }
        }
        _nav.SelectedItem = _nav.MenuItems[0];
    }

    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hwnd);

    void SizeAndCenter(int width, int height)
    {
        double scale = Math.Max(1, GetDpiForWindow(_hwnd) / 96.0);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        int w = Math.Min((int)(width * scale), area.Width);
        int h = Math.Min((int)(height * scale), area.Height);
        AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X + (area.Width - w) / 2, area.Y + (area.Height - h) / 2, w, h));
    }

    public void BringToFront(Options options)
    {
        if (AppWindow.Presenter is OverlappedPresenter p && p.State == OverlappedPresenterState.Minimized) p.Restore();
        AppWindow.Show();
        Activate();
        SetForegroundWindow(_hwnd);
        if (options.Page != null) Navigate(options.Page);
    }

    public void ShowMessage(string text, bool isError)
    {
        _toast.Severity = isError ? InfoBarSeverity.Error : InfoBarSeverity.Success;
        _toast.Title = "";
        _toast.Message = text;
        _toast.Visibility = Visibility.Visible;
        _toast.IsOpen = true;
        _toastTimer?.Stop();
        _toastTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(isError ? 8 : 4) };
        _toastTimer.Tick += (_, _) => { _toast.IsOpen = false; _toastTimer?.Stop(); };
        _toastTimer.Start();
    }

    // Pickers. Desktop apps hand the window to each picker before showing it.
    T Own<T>(T picker) where T : class
    {
        WinRT.Interop.InitializeWithWindow.Initialize(picker, _hwnd);
        return picker;
    }

    public async Task ChooseSharedFolderAsync()
    {
        var picker = Own(new FolderPicker { SuggestedStartLocation = PickerLocationId.DocumentsLibrary });
        picker.FileTypeFilter.Add("*");
        var folder = await picker.PickSingleFolderAsync();
        if (folder == null) return;
        try
        {
            await State.SetConfigAsync(new { shared_root = folder.Path });
            ShowMessage("Your iPhone now sees " + folder.Path, false);
        }
        catch (Exception e) { ShowMessage(e.Message, true); }
    }

    public async Task<string?> PickZipAsync(string suggested)
    {
        var picker = Own(new FileSavePicker { SuggestedStartLocation = PickerLocationId.Downloads, SuggestedFileName = suggested });
        picker.FileTypeChoices.Add("ZIP archive", new List<string> { ".zip" });
        var file = await picker.PickSaveFileAsync();
        return file?.Path;
    }

    public async Task<List<string>> PickFilesAsync()
    {
        var picker = Own(new FileOpenPicker { SuggestedStartLocation = PickerLocationId.DocumentsLibrary });
        picker.FileTypeFilter.Add("*");
        var files = await picker.PickMultipleFilesAsync();
        return files?.Select(f => f.Path).Where(p => !string.IsNullOrEmpty(p)).ToList() ?? new List<string>();
    }

    // The photo viewer: the picture over a dark backdrop, previous and next, Save to PC.
    void BuildViewer()
    {
        _viewer.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(236, 12, 12, 14));
        _viewer.RequestedTheme = ElementTheme.Dark;
        _viewer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _viewer.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var save = Ui.Button("Save to PC", Ui.Glyph.Save, accent: true, click: (_, _) =>
        {
            if (_viewerIndex < _viewerItems.Count) _viewerSave?.Invoke(_viewerItems[_viewerIndex]);
        });
        _viewerClose = Ui.IconButton(Ui.Glyph.Close, "Close (Esc)", (_, _) => CloseViewer());
        var close = _viewerClose;
        var bar = Ui.Columns(12,
            (Ui.Stack(0, Orientation.Vertical, _viewerName, _viewerNote), Ui.Star()),
            (save, Ui.Auto), (close, Ui.Auto));
        bar.Padding = new Thickness(24, 56, 16, 12);
        _viewer.Children.Add(bar);

        var stage = new Grid { Margin = new Thickness(16, 0, 16, 24) };
        stage.Children.Add(_viewerImage);
        _viewerRing.HorizontalAlignment = HorizontalAlignment.Center;
        _viewerRing.VerticalAlignment = VerticalAlignment.Center;
        stage.Children.Add(_viewerRing);
        var prev = Ui.IconButton(Ui.Glyph.Prev, "Previous (Left arrow)", (_, _) => StepViewer(-1));
        var next = Ui.IconButton(Ui.Glyph.Next, "Next (Right arrow)", (_, _) => StepViewer(1));
        foreach (var (b, h) in new[] { (prev, HorizontalAlignment.Left), (next, HorizontalAlignment.Right) })
        {
            b.HorizontalAlignment = h;
            b.VerticalAlignment = VerticalAlignment.Center;
            b.Width = 48; b.Height = 64;
            b.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(70, 255, 255, 255));
            b.CornerRadius = new CornerRadius(10);
            stage.Children.Add(b);
        }
        Grid.SetRow(stage, 1);
        _viewer.Children.Add(stage);
    }

    public void ShowViewer(IReadOnlyList<PhotoItem> items, int index, string format, Action<PhotoItem> save)
    {
        _viewerItems = items;
        _viewerIndex = index;
        _viewerFormat = format;
        _viewerSave = save;
        _viewer.Visibility = Visibility.Visible;
        _viewerClose?.Focus(FocusState.Programmatic);
        _ = LoadViewerAsync();
    }

    void CloseViewer()
    {
        _viewerGen++;
        _viewer.Visibility = Visibility.Collapsed;
        _viewerImage.Source = null;
    }

    void StepViewer(int delta)
    {
        var i = _viewerIndex + delta;
        if (i < 0 || i >= _viewerItems.Count) return;
        _viewerIndex = i;
        _ = LoadViewerAsync();
    }

    async Task LoadViewerAsync()
    {
        var gen = ++_viewerGen;
        var item = _viewerItems[_viewerIndex];
        _viewerName.Text = item.Name;
        var when = item.Date > 0 ? Fmt.Date(item.Date) : "";
        _viewerNote.Text = $"{_viewerIndex + 1} of {_viewerItems.Count}" + (when.Length > 0 ? "  ·  " + when : "")
            + (item.IsVideo ? "  ·  Video " + Fmt.Duration(item.Duration) + ". Save it to the PC to play it." : "");
        _viewerImage.Source = null;
        _viewerRing.IsActive = true;
        try
        {
            // Videos show their poster frame; photos come as JPEG at full size.
            var path = item.IsVideo
                ? "/_nx_usb/photos/thumb?id=" + J.Q(item.Id) + "&size=1600"
                : "/_nx_usb/photos/download?id=" + J.Q(item.Id) + "&format=jpeg";
            var bytes = await State.Api.GetBytesAsync(CompanionApi.Phone(path));
            if (gen != _viewerGen) return;
            _viewerImage.Source = await Ui.Bitmap(bytes, 2560);
        }
        catch (Exception e)
        {
            if (gen == _viewerGen) ShowMessage("Couldn't open " + item.Name + ": " + e.Message, true);
        }
        finally
        {
            if (gen == _viewerGen) _viewerRing.IsActive = false;
        }
    }

    void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (_viewer.Visibility != Visibility.Visible) return;
        switch (e.Key)
        {
            case VirtualKey.Escape: CloseViewer(); e.Handled = true; break;
            case VirtualKey.Left: StepViewer(-1); e.Handled = true; break;
            case VirtualKey.Right: StepViewer(1); e.Handled = true; break;
        }
    }
}
