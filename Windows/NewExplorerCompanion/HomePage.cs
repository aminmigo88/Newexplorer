using Microsoft.UI.Xaml;
using Microsoft.UI;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace NewExplorerCompanion;

/// Home: how the iPhone is connected, the PIN when it's needed, the shared folder and Wi-Fi.
public sealed class HomePage : UserControl
{
    readonly MainWindow _win;
    readonly CompanionState _s;
    readonly Border _hero = new();
    readonly Border _folderCard = new();
    readonly Border _wifiCard = new();
    readonly TextBox _pin;
    readonly TextBlock _pinError = Ui.Caption("", secondary: false);
    readonly Button _unlock;
    string _heroKey = "", _folderKey = "", _wifiKey = "";

    public HomePage(MainWindow win, CompanionState s)
    {
        _win = win;
        _s = s;
        _pin = new TextBox
        {
            PlaceholderText = "PIN",
            MaxLength = 12,
            Width = 180,
            FontSize = 22,
            CharacterSpacing = 240,
            TextAlignment = TextAlignment.Center,
            InputScope = new Microsoft.UI.Xaml.Input.InputScope
            {
                Names = { new Microsoft.UI.Xaml.Input.InputScopeName(Microsoft.UI.Xaml.Input.InputScopeNameValue.Number) },
            },
        };
        _pinError.Foreground = Ui.Brush("SystemFillColorCriticalBrush");
        _unlock = Ui.Button("Unlock", Ui.Glyph.Unlock, accent: true, click: async (_, _) => await UnlockAsync());
        _unlock.VerticalAlignment = VerticalAlignment.Stretch;
        _pin.KeyDown += async (_, e) =>
        {
            if (e.Key == VirtualKey.Enter) { e.Handled = true; await UnlockAsync(); }
        };

        var cards = Ui.Columns(16, (_folderCard, Ui.Star()), (_wifiCard, Ui.Star()));
        var page = Ui.Stack(16, Orientation.Vertical,
            Ui.Title("Home"),
            _hero,
            cards);
        page.Padding = new Thickness(36, 28, 36, 36);
        page.MaxWidth = 980;
        page.HorizontalAlignment = HorizontalAlignment.Stretch;
        Content = new ScrollViewer { Content = page, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Refresh();
    }

    async Task UnlockAsync()
    {
        _unlock.IsEnabled = false;
        _pinError.Text = "";
        var error = await _s.UnlockAsync(_pin.Text);
        _unlock.IsEnabled = true;
        if (error != null) { _pinError.Text = error; _pin.SelectAll(); _pin.Focus(FocusState.Programmatic); }
        else { _pin.Text = ""; _win.ShowMessage("Unlocked. Photos and Files are ready.", false); }
    }

    public void Refresh()
    {
        var hero = $"{_s.EngineUp}|{_s.EngineMissing}|{_s.UsbState}|{_s.Unlocked}|{_s.Link}|{_s.IphoneVersion}|{J.S(_s.Status, "usb_detail")}";
        if (hero != _heroKey) { _heroKey = hero; _hero.Child = null; _hero.Child = BuildHero(); }
        var folder = $"{_s.EngineUp}|{_s.SharedRoot}";
        if (folder != _folderKey) { _folderKey = folder; _folderCard.Child = BuildFolder(); }
        var wifi = $"{_s.EngineUp}|{J.B(_s.Status, "lan_enabled")}|{J.S(_s.Status, "lan_url")}|{J.S(_s.Status, "lan_token")}|{J.L(_s.Status, "wifi_phones")}|{Visitors().Count}";
        if (wifi != _wifiKey) { _wifiKey = wifi; _wifiCard.Child = BuildWifi(); }
    }

    static Border Pill(string text, string dotBrush)
    {
        return new Border
        {
            Child = Ui.Row(8, Ui.Dot(dotBrush), Ui.Caption(text, secondary: false)),
            Padding = new Thickness(10, 4, 12, 4),
            CornerRadius = new CornerRadius(12),
            Background = Ui.Brush("ControlFillColorSecondaryBrush"),
            HorizontalAlignment = HorizontalAlignment.Left,
        };
    }

    static void Detach(FrameworkElement e)
    {
        if (e.Parent is Panel p) p.Children.Remove(e);
    }

    UIElement BuildHero()
    {
        Detach(_pin);
        Detach(_unlock);
        Detach(_pinError);
        string glyph = Ui.Glyph.Phone, title, detail, pill, dot = "SystemFillColorCautionBrush";
        UIElement? action = null;
        string badgeBrush = "AccentFillColorDefaultBrush";

        if (!_s.EngineUp)
        {
            glyph = Ui.Glyph.Pc;
            if (_s.EngineMissing)
            {
                title = "The Companion engine is missing";
                detail = "Reinstall NewExplorer Companion. The engine, newexplorer-companion.exe, should sit next to this app.";
                pill = "Stopped";
                dot = "SystemFillColorCriticalBrush";
                badgeBrush = "SystemFillColorCriticalBrush";
            }
            else
            {
                title = "Starting NewExplorer Companion…";
                detail = "This takes a moment the first time.";
                pill = "Starting";
                action = new ProgressRing { IsActive = true, Width = 28, Height = 28 };
            }
        }
        else
        {
            switch (_s.UsbState)
            {
                case "no_driver":
                    title = "Windows can't see iPhones yet";
                    detail = J.S(_s.Status, "usb_detail");
                    if (detail.Length == 0) detail = "Install Apple Devices from the Microsoft Store, then plug your iPhone in again.";
                    pill = "Apple driver needed";
                    dot = "SystemFillColorCriticalBrush";
                    glyph = Ui.Glyph.Usb;
                    break;
                case "waiting_for_app":
                    title = "Open NewExplorer on your iPhone";
                    detail = "Your iPhone is plugged in. In NewExplorer, open PC Connection and tap Start USB Cable Mode.";
                    pill = "iPhone found";
                    glyph = Ui.Glyph.Usb;
                    break;
                case "connected" when !_s.Unlocked:
                    title = "Enter the PIN from your iPhone";
                    detail = "NewExplorer shows it on the PC Connection screen.";
                    pill = _s.Link == "wifi" ? "Connected over Wi‑Fi" : "Connected by cable";
                    dot = "SystemFillColorSuccessBrush";
                    glyph = Ui.Glyph.Lock;
                    _pinError.Text = "";
                    action = Ui.Stack(8, Orientation.Vertical, Ui.Row(10, _pin, _unlock), _pinError);
                    break;
                case "connected":
                    title = "Your iPhone is connected";
                    detail = "NewExplorer " + _s.IphoneVersion + (_s.Link == "wifi" ? " over Wi‑Fi." : " over the USB cable.");
                    pill = "Unlocked";
                    dot = "SystemFillColorSuccessBrush";
                    glyph = _s.Link == "wifi" ? Ui.Glyph.Wifi : Ui.Glyph.Phone;
                    badgeBrush = "SystemFillColorSuccessBrush";
                    action = Ui.Row(8,
                        Ui.Button("Photos", Ui.Glyph.Photos, accent: true, click: (_, _) => _win.Navigate("photos")),
                        Ui.Button("Files", Ui.Glyph.Folder, click: (_, _) => _win.Navigate("files")),
                        Ui.Button("Lock", Ui.Glyph.Lock, click: async (_, _) => await _s.LockAsync()));
                    break;
                case var _ when Visitors().Count > 0:
                    // The iPhone browses this PC over Wi-Fi, but hasn't let the PC browse it yet.
                    title = "Your iPhone is browsing this PC";
                    detail = "To see its photos and files here too, open PC Connection in NewExplorer on the iPhone and turn on Let my PC browse over Wi‑Fi.";
                    pill = "One more step";
                    dot = "SystemFillColorSuccessBrush";
                    glyph = Ui.Glyph.Wifi;
                    break;
                default:
                    title = "Connect your iPhone";
                    detail = "Plug it in with a USB‑C cable, then in NewExplorer open PC Connection and tap Start USB Cable Mode. Without a cable: scan the QR code below in NewExplorer, then turn on Let my PC browse over Wi‑Fi in PC Connection.";
                    pill = "Waiting for iPhone";
                    dot = "SystemFillColorNeutralBrush";
                    break;
            }
        }

        var text = Ui.Stack(8, Orientation.Vertical, Pill(pill, dot), Ui.Text(title, "TitleTextBlockStyle"), Ui.Text(detail, secondary: true));
        if (action != null)
        {
            if (action is FrameworkElement fe) fe.Margin = new Thickness(0, 10, 0, 0);
            text.Children.Add(action);
        }
        var grid = Ui.Columns(20, (Ui.Badge(glyph, 64, badgeBrush), Ui.Auto), (text, Ui.Star()));
        var card = Ui.Card(grid, 28);
        if (_s.UsbState == "connected" && !_s.Unlocked && _s.EngineUp)
            _pin.Loaded += FocusPinOnce;
        return card;
    }

    void FocusPinOnce(object sender, RoutedEventArgs e)
    {
        _pin.Loaded -= FocusPinOnce;
        _pin.Focus(FocusState.Programmatic);
    }

    UIElement BuildFolder()
    {
        var path = _s.EngineUp ? _s.SharedRoot : "";
        var change = Ui.Button("Change…", Ui.Glyph.Folder, click: async (_, _) => await _win.ChooseSharedFolderAsync());
        change.IsEnabled = _s.EngineUp;
        var body = Ui.Stack(10, Orientation.Vertical,
            Ui.Row(12, Ui.Badge(Ui.Glyph.Folder, 36), Ui.Text("Shared folder", "SubtitleTextBlockStyle")),
            Ui.Text(path.Length == 0 ? "—" : path, "BodyStrongTextBlockStyle"),
            Ui.Caption("Your iPhone opens this folder from Browse PC, over the cable or Wi‑Fi."),
            change);
        ((FrameworkElement)body.Children[0]).Margin = new Thickness(0, 0, 0, 4);
        return Ui.Card(body);
    }

    // Devices that browsed this PC over Wi-Fi in the last moments (NewExplorer's Browse PC).
    List<string> Visitors()
    {
        var list = new List<string>();
        if (_s.Status?["wifi_visitors"] is System.Text.Json.Nodes.JsonArray arr)
            foreach (var v in arr) { try { if (v != null) list.Add(v.GetValue<string>()); } catch { } }
        return list;
    }

    UIElement BuildWifi()
    {
        bool on = _s.EngineUp && J.B(_s.Status, "lan_enabled");
        var body = Ui.Stack(10, Orientation.Vertical,
            Ui.Row(12, Ui.Badge(Ui.Glyph.Wifi, 36), Ui.Text("Wi‑Fi", "SubtitleTextBlockStyle")));
        if (on)
        {
            var visitors = Visitors();
            if (visitors.Count > 0)
                body.Children.Add(Pill(visitors.Count == 1 ? "Your iPhone is browsing this PC" : $"{visitors.Count} devices are browsing this PC", "SystemFillColorSuccessBrush"));
            var url = J.S(_s.Status, "lan_url");
            var token = J.S(_s.Status, "lan_token");
            var qr = Qr.Image(Qr.PairingLink(url, token, J.S(_s.Status, "lan_fingerprint"), J.S(_s.Status, "hostname")));
            if (qr != null)
            {
                body.Children.Add(Ui.Caption("In NewExplorer on your iPhone: Location menu, Connect to WebDAV / Companion, then Scan QR code."));
                body.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Colors.White),
                    CornerRadius = new CornerRadius(8),
                    Padding = new Thickness(6),
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Child = new Image { Source = qr, Width = 168, Height = 168, Stretch = Stretch.Uniform },
                });
                body.Children.Add(Ui.Caption("Or type these:"));
            }
            else
            {
                body.Children.Add(Ui.Caption("On your iPhone: Location menu, then Connect to WebDAV / Companion."));
            }
            body.Children.Add(Ui.CopyField("Address", url, l => _win.ShowMessage(l + " copied.", false)));
            body.Children.Add(Ui.CopyField("Pairing token", token, l => _win.ShowMessage(l + " copied.", false)));
        }
        else
        {
            body.Children.Add(Ui.Text(_s.EngineUp ? "Off. Your iPhone reaches this PC only over the cable." : "—", secondary: true));
            var turnOn = Ui.Button("Turn on", Ui.Glyph.Wifi, click: async (_, _) =>
            {
                try { await _s.SetConfigAsync(new { lan_enabled = true }); }
                catch (Exception e) { _win.ShowMessage(e.Message, true); }
            });
            turnOn.IsEnabled = _s.EngineUp;
            body.Children.Add(turnOn);
        }
        return Ui.Card(body);
    }
}
