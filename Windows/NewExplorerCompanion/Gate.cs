using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace NewExplorerCompanion;

/// Shown in Photos and Files while the iPhone isn't connected or unlocked.
public static class Gate
{
    public static UIElement Build(MainWindow win, CompanionState s, string what)
    {
        string title, detail;
        if (!s.EngineUp) { title = "Starting NewExplorer Companion…"; detail = "One moment."; }
        else if (s.Connected) { title = "Unlock your iPhone first"; detail = $"Enter the PIN from your iPhone on Home to see {what}."; }
        else { title = "Connect your iPhone"; detail = $"Open USB Cable Mode in NewExplorer on your iPhone to see {what}."; }
        var panel = Ui.Stack(12, Orientation.Vertical,
            Ui.Badge(s.Connected ? Ui.Glyph.Lock : Ui.Glyph.Phone, 72),
            Ui.Text(title, "SubtitleTextBlockStyle"),
            Ui.Text(detail, secondary: true),
            Ui.Button("Go to Home", Ui.Glyph.Home, accent: true, click: (_, _) => win.Navigate("home")));
        foreach (var c in panel.Children) ((FrameworkElement)c).HorizontalAlignment = HorizontalAlignment.Center;
        ((TextBlock)panel.Children[2]).TextAlignment = TextAlignment.Center;
        panel.MaxWidth = 420;
        panel.HorizontalAlignment = HorizontalAlignment.Center;
        panel.VerticalAlignment = VerticalAlignment.Center;
        return panel;
    }
}
