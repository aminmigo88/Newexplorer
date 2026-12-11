using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;

namespace NewExplorerCompanion;

/// Building blocks shared by every page, so the window reads as one design: Fluent cards with
/// rounded corners on the Mica background, the system's type ramp and Segoe Fluent icons.
public static class Ui
{
    public static T Res<T>(string key) => (T)Application.Current.Resources[key];
    public static Brush Brush(string key) => Res<Brush>(key);

    public static class Glyph
    {
        public const string Home = "", Phone = "", Photos = "", Folder = "",
            Settings = "", Wifi = "", Usb = "", Lock = "", Unlock = "",
            Save = "", Zip = "", Upload = "", NewFolder = "", Delete = "",
            Rename = "", Refresh = "", Copy = "", Up = "", Cancel = "",
            Video = "", Document = "", Shield = "", Check = "", Error = "",
            Prev = "", Next = "", Close = "", SelectAll = "", Plug = "",
            Info = "", Pc = "", Play = "", Download = "";
    }

    public static FontIcon Icon(string glyph, double size = 16) => new() { Glyph = glyph, FontSize = size };

    public static TextBlock Text(string text, string style = "BodyTextBlockStyle", bool secondary = false, bool wrap = true)
    {
        var t = new TextBlock
        {
            Text = text,
            Style = Res<Style>(style),
            TextWrapping = wrap ? TextWrapping.WrapWholeWords : TextWrapping.NoWrap,
            TextTrimming = TextTrimming.CharacterEllipsis,
        };
        if (secondary) t.Foreground = Brush("TextFillColorSecondaryBrush");
        return t;
    }

    public static TextBlock Title(string text) => Text(text, "TitleTextBlockStyle", wrap: false);
    public static TextBlock Subtitle(string text) => Text(text, "SubtitleTextBlockStyle");
    public static TextBlock Strong(string text) => Text(text, "BodyStrongTextBlockStyle");
    public static TextBlock Caption(string text, bool secondary = true) => Text(text, "CaptionTextBlockStyle", secondary);

    public static Border Card(UIElement child, double padding = 20)
    {
        return new Border
        {
            Child = child,
            Padding = new Thickness(padding),
            CornerRadius = new CornerRadius(12),
            Background = Brush("CardBackgroundFillColorDefaultBrush"),
            BorderBrush = Brush("CardStrokeColorDefaultBrush"),
            BorderThickness = new Thickness(1),
        };
    }

    public static StackPanel Stack(double spacing = 8, Orientation o = Orientation.Vertical, params UIElement[] children)
    {
        var s = new StackPanel { Spacing = spacing, Orientation = o };
        foreach (var c in children) s.Children.Add(c);
        return s;
    }

    public static StackPanel Row(double spacing, params UIElement[] children) => Stack(spacing, Orientation.Horizontal, children);

    public static Button Button(string label, string? glyph = null, bool accent = false, RoutedEventHandler? click = null)
    {
        object content = label;
        if (glyph != null)
            content = Row(8, Icon(glyph, 14), new TextBlock { Text = label, VerticalAlignment = VerticalAlignment.Center });
        var b = new Button { Content = content };
        if (accent) b.Style = Res<Style>("AccentButtonStyle");
        if (click != null) b.Click += click;
        return b;
    }

    public static Button IconButton(string glyph, string tip, RoutedEventHandler? click = null)
    {
        var b = new Button
        {
            Content = Icon(glyph, 15),
            Padding = new Thickness(9, 7, 9, 7),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0),
        };
        ToolTipService.SetToolTip(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, tip);
        if (click != null) b.Click += click;
        return b;
    }

    /// A round badge with an icon, used at the start of a card.
    public static Border Badge(string glyph, double size = 44, string brushKey = "AccentFillColorDefaultBrush")
    {
        return new Border
        {
            Width = size,
            Height = size,
            CornerRadius = new CornerRadius(size / 2),
            Background = Brush(brushKey),
            Child = new FontIcon
            {
                Glyph = glyph,
                FontSize = size * 0.45,
                Foreground = Brush("TextOnAccentFillColorPrimaryBrush"),
            },
            VerticalAlignment = VerticalAlignment.Top,
        };
    }

    public static Border Dot(string brushKey) => new()
    {
        Width = 8, Height = 8, CornerRadius = new CornerRadius(4), Background = Brush(brushKey),
        VerticalAlignment = VerticalAlignment.Center,
    };

    /// A label above a value that can be copied, such as the Wi-Fi address.
    public static Grid CopyField(string label, string value, Action<string> copied)
    {
        var g = new Grid { ColumnSpacing = 8 };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var text = Stack(2, Orientation.Vertical, Caption(label), new TextBlock
        {
            Text = value.Length == 0 ? "—" : value,
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.Wrap,
            FontFamily = new FontFamily("Cascadia Mono, Consolas"),
            FontSize = 13,
        });
        g.Children.Add(text);
        if (value.Length > 0)
        {
            var b = IconButton(Glyph.Copy, "Copy " + label.ToLowerInvariant(), (_, _) =>
            {
                var dp = new DataPackage();
                dp.SetText(value);
                Clipboard.SetContent(dp);
                copied(label);
            });
            b.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(b, 1);
            g.Children.Add(b);
        }
        return g;
    }

    public static Grid Columns(double spacing, params (UIElement el, GridLength width)[] cells)
    {
        var g = new Grid { ColumnSpacing = spacing };
        for (int i = 0; i < cells.Length; i++)
        {
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = cells[i].width });
            Grid.SetColumn((FrameworkElement)cells[i].el, i);
            g.Children.Add(cells[i].el);
        }
        return g;
    }

    public static GridLength Star(double v = 1) => new(v, GridUnitType.Star);
    public static GridLength Auto => GridLength.Auto;
    public static GridLength Px(double v) => new(v);

    public static async Task<BitmapImage> Bitmap(byte[] bytes, int decodeWidth = 0)
    {
        var bmp = new BitmapImage();
        if (decodeWidth > 0) bmp.DecodePixelWidth = decodeWidth;
        using var ms = new MemoryStream(bytes);
        await bmp.SetSourceAsync(ms.AsRandomAccessStream());
        return bmp;
    }

    public static async Task<string?> AskText(XamlRoot root, string title, string initial, string primary)
    {
        var box = new TextBox { Text = initial, SelectionStart = 0, MinWidth = 320 };
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            Title = title,
            Content = box,
            PrimaryButtonText = primary,
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
            Style = Res<Style>("DefaultContentDialogStyle"),
        };
        box.Loaded += (_, _) =>
        {
            box.Focus(FocusState.Programmatic);
            var dot = initial.LastIndexOf('.');
            box.Select(0, dot > 0 ? dot : initial.Length);
        };
        var r = await dialog.ShowAsync();
        var v = box.Text.Trim();
        return r == ContentDialogResult.Primary && v.Length > 0 ? v : null;
    }

    public static async Task<bool> Confirm(XamlRoot root, string title, string message, string primary)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            Title = title,
            Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = primary,
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
            Style = Res<Style>("DefaultContentDialogStyle"),
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    public static Windows.UI.Text.FontWeight SemiBold => Microsoft.UI.Text.FontWeights.SemiBold;
}
