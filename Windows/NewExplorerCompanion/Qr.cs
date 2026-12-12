using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using QRCoder;

namespace NewExplorerCompanion;

/// The pairing QR code: NewExplorer on the iPhone scans it to fill in this PC's address, pairing token
/// and certificate fingerprint, so nothing has to be typed and no certificate question is asked.
public static class Qr
{
    /// nxcompanion://pair?v=1&url=…&token=…&fp=…&name=…  (the fingerprint is 64 hex digits, no colons).
    public static string PairingLink(string url, string token, string fingerprint, string pcName)
    {
        var fp = new string(fingerprint.Where(Uri.IsHexDigit).ToArray()).ToUpperInvariant();
        return "nxcompanion://pair?v=1"
            + "&url=" + Uri.EscapeDataString(url)
            + "&token=" + Uri.EscapeDataString(token)
            + "&fp=" + fp
            + "&name=" + Uri.EscapeDataString(pcName);
    }

    public static ImageSource? Image(string payload)
    {
        if (!payload.Contains("url=https", StringComparison.OrdinalIgnoreCase)) return null;
        try
        {
            using var generator = new QRCodeGenerator();
            using var data = generator.CreateQrCode(payload, QRCodeGenerator.ECCLevel.M);
            byte[] png = new PngByteQRCode(data).GetGraphic(8);
            var bitmap = new BitmapImage();
            var stream = new MemoryStream(png); // kept open: the bitmap may decode after this returns
            bitmap.SetSource(stream.AsRandomAccessStream());
            return bitmap;
        }
        catch
        {
            return null;
        }
    }
}
