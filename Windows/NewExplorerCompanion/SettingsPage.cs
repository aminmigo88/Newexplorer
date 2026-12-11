using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace NewExplorerCompanion;

/// Settings: Wi-Fi sharing, start with Windows, the shared folder, addresses for other apps, and versions.
public sealed class SettingsPage : UserControl
{
    readonly MainWindow _win;
    readonly CompanionState _s;
    readonly ToggleSwitch _wifi = new() { OnContent = "On", OffContent = "Off" };
    readonly ToggleSwitch _startup = new() { OnContent = "On", OffContent = "Off" };
    readonly TextBlock _folder = Ui.Text("—", "BodyStrongTextBlockStyle");
    readonly StackPanel _wifiDetails = new() { Spacing = 12 };
    readonly StackPanel _webdav = new() { Spacing = 12 };
    readonly TextBlock _about = Ui.Text("", secondary: true);
    string _key = "";
    bool _setting;

    public SettingsPage(MainWindow win, CompanionState s)
    {
        _win = win;
        _s = s;
        _wifi.Toggled += async (_, _) => await Set(new { lan_enabled = _wifi.IsOn });
        _startup.Toggled += async (_, _) => await Set(new { autostart = _startup.IsOn });

        var change = Ui.Button("Change…", Ui.Glyph.Folder, click: async (_, _) => await _win.ChooseSharedFolderAsync());
        var page = Ui.Stack(12, Orientation.Vertical,
            Ui.Title("Settings"),
            Section("Connection"),
            Setting(Ui.Glyph.Wifi, "Share over Wi‑Fi",
                "Your iPhone can reach this PC on the same Wi‑Fi, encrypted with HTTPS. When off, it works over the USB cable only.", _wifi),
            Ui.Card(_wifiDetails),
            Section("This PC"),
            Setting(Ui.Glyph.Folder, "Shared folder", null, change, _folder),
            Setting(Ui.Glyph.Pc, "Start with Windows",
                "Runs quietly in the system tray, so your iPhone connects as soon as you plug it in.", _startup),
            Section("Other apps"),
            Ui.Card(_webdav),
            Section("About"),
            Ui.Card(_about));
        page.Padding = new Thickness(36, 28, 36, 36);
        page.MaxWidth = 980;
        Content = new ScrollViewer { Content = page };
        Refresh();
    }

    static TextBlock Section(string text)
    {
        var t = Ui.Strong(text);
        t.Margin = new Thickness(2, 14, 0, 0);
        return t;
    }

    static Border Setting(string glyph, string title, string? detail, FrameworkElement control, UIElement? extra = null)
    {
        var text = Ui.Stack(2, Orientation.Vertical, Ui.Text(title));
        if (detail != null) text.Children.Add(Ui.Caption(detail));
        if (extra != null) text.Children.Add(extra);
        control.VerticalAlignment = VerticalAlignment.Center;
        var icon = Ui.Icon(glyph, 20);
        icon.VerticalAlignment = VerticalAlignment.Center;
        return Ui.Card(Ui.Columns(16, (icon, Ui.Auto), (text, Ui.Star()), (control, Ui.Auto)), 18);
    }

    async Task Set(object body)
    {
        if (_setting) return;
        try { await _s.SetConfigAsync(body); }
        catch (Exception e) { _win.ShowMessage(e.Message, true); _key = ""; Refresh(); }
    }

    public void Refresh()
    {
        var st = _s.Status;
        var key = $"{_s.EngineUp}|{J.B(st, "lan_enabled")}|{J.B(st, "autostart")}|{_s.SharedRoot}|{J.S(st, "lan_url")}|{J.S(st, "lan_token")}|{J.S(st, "lan_fingerprint")}|{_s.IphoneVersion}";
        if (key == _key) return;
        _key = key;
        _setting = true;
        _wifi.IsOn = J.B(st, "lan_enabled");
        _startup.IsOn = J.B(st, "autostart");
        _setting = false;
        _wifi.IsEnabled = _startup.IsEnabled = _s.EngineUp;
        _folder.Text = _s.SharedRoot.Length == 0 ? "—" : _s.SharedRoot;

        void Copied(string l) => _win.ShowMessage(l + " copied.", false);
        _wifiDetails.Children.Clear();
        _wifiDetails.Children.Add(Ui.Caption("On your iPhone: Location menu, then Connect to WebDAV / Companion. Enter the address and pairing token, then check that the certificate matches."));
        _wifiDetails.Children.Add(Ui.CopyField("Address", J.S(st, "lan_url"), Copied));
        _wifiDetails.Children.Add(Ui.CopyField("Pairing token", J.S(st, "lan_token"), Copied));
        _wifiDetails.Children.Add(Ui.CopyField("Certificate (SHA‑256)", J.S(st, "lan_fingerprint"), Copied));

        _webdav.Children.Clear();
        _webdav.Children.Add(Ui.Text("WebDAV apps such as WinSCP can open your iPhone over the cable."));
        _webdav.Children.Add(Ui.CopyField("WebDAV address", new Uri(_s.Api.BaseUri, "/iphone/dav/").ToString(), Copied));
        _webdav.Children.Add(Ui.Caption("Use any user name, and the PIN shown on your iPhone as the password."));

        _about.Text = $"NewExplorer Companion {(_s.Version.Length > 0 ? _s.Version : "—")}"
            + (_s.Hostname.Length > 0 ? $"\nThis PC: {_s.Hostname}" : "")
            + (_s.IphoneVersion.Length > 0 ? $"\niPhone: NewExplorer {_s.IphoneVersion}" : "");
    }
}
