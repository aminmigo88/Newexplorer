using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace NewExplorerCompanion;

/// Small readers for the engine's JSON, which mixes numbers, strings and nulls.
public static class J
{
    public static string S(JsonNode? n, string key)
    {
        var v = n?[key];
        if (v is null) return "";
        try { return v.GetValue<string>(); } catch { return v.ToJsonString(); }
    }

    public static string? SN(JsonNode? n, string key)
    {
        var v = n?[key];
        if (v is null) return null;
        try { return v.GetValue<string>(); } catch { return null; }
    }

    public static long? LN(JsonNode? n, string key)
    {
        var v = n?[key];
        if (v is null) return null;
        try { return v.GetValue<long>(); } catch { }
        try { return (long)v.GetValue<double>(); } catch { }
        try { return long.Parse(v.GetValue<string>()); } catch { }
        return null;
    }

    public static long L(JsonNode? n, string key) => LN(n, key) ?? 0;

    public static double D(JsonNode? n, string key)
    {
        var v = n?[key];
        if (v is null) return 0;
        try { return v.GetValue<double>(); } catch { }
        try { return v.GetValue<long>(); } catch { }
        return 0;
    }

    public static bool B(JsonNode? n, string key)
    {
        var v = n?[key];
        if (v is null) return false;
        try { return v.GetValue<bool>(); } catch { return false; }
    }

    public static JsonArray A(JsonNode? n, string key) => n?[key] as JsonArray ?? new JsonArray();

    public static string Q(string s) => Uri.EscapeDataString(s);
}

/// The engine's local dashboard API (127.0.0.1 only). GET / hands out the session cookie that every
/// other call needs; the engine makes a new one each time it starts, so a 403 fetches it again.
public sealed class CompanionApi
{
    readonly HttpClient _http;
    string? _cookie;
    readonly SemaphoreSlim _sessionLock = new(1, 1);

    public Uri BaseUri { get; }

    public CompanionApi(Uri baseUri)
    {
        BaseUri = baseUri;
        var handler = new SocketsHttpHandler
        {
            UseCookies = false,
            UseProxy = false,
            AutomaticDecompression = DecompressionMethods.None,
            MaxConnectionsPerServer = 16,
            PooledConnectionIdleTimeout = TimeSpan.FromSeconds(20),
        };
        _http = new HttpClient(handler) { Timeout = Timeout.InfiniteTimeSpan };
    }

    Uri U(string path) => new(BaseUri, path);

    public async Task<bool> HealthAsync()
    {
        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(2));
            using var r = await _http.GetAsync(U("/_nx_ui/health"), cts.Token);
            return r.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    async Task EnsureSessionAsync(bool renew, CancellationToken ct)
    {
        await _sessionLock.WaitAsync(ct);
        try
        {
            if (_cookie != null && !renew) return;
            using var r = await _http.GetAsync(U("/"), ct);
            r.EnsureSuccessStatusCode();
            if (r.Headers.TryGetValues("Set-Cookie", out var values))
            {
                foreach (var v in values)
                {
                    var pair = v.Split(';')[0].Trim();
                    if (pair.Contains('=')) { _cookie = pair; break; }
                }
            }
            if (_cookie == null) throw new IOException("The Companion engine didn't start a session.");
        }
        finally { _sessionLock.Release(); }
    }

    HttpRequestMessage Build(HttpMethod method, string path, Func<HttpContent?>? body)
    {
        var req = new HttpRequestMessage(method, U(path)) { Content = body?.Invoke() };
        if (_cookie != null) req.Headers.TryAddWithoutValidation("Cookie", _cookie);
        return req;
    }

    /// Sends one request. `body` is a factory so the request can be sent again after the session is renewed.
    public async Task<HttpResponseMessage> SendAsync(HttpMethod method, string path, Func<HttpContent?>? body = null,
        CancellationToken ct = default, bool stream = false, bool bodyCanRepeat = true)
    {
        await EnsureSessionAsync(false, ct);
        var option = stream ? HttpCompletionOption.ResponseHeadersRead : HttpCompletionOption.ResponseContentRead;
        HttpResponseMessage resp;
        using (var req = Build(method, path, body))
            resp = await _http.SendAsync(req, option, ct);
        if (resp.StatusCode == HttpStatusCode.Forbidden && bodyCanRepeat)
        {
            resp.Dispose();
            await EnsureSessionAsync(true, ct);
            using var again = Build(method, path, body);
            resp = await _http.SendAsync(again, option, ct);
        }
        return resp;
    }

    public static StringContent Json(object value) =>
        new(JsonSerializer.Serialize(value), Encoding.UTF8, "application/json");

    public async Task<JsonNode?> GetJsonAsync(string path, CancellationToken ct = default)
    {
        using var r = await SendAsync(HttpMethod.Get, path, null, ct);
        var text = await r.Content.ReadAsStringAsync(ct);
        if (!r.IsSuccessStatusCode) throw new ApiException((int)r.StatusCode, Clean(text, r));
        return JsonNode.Parse(text);
    }

    public async Task<JsonNode?> SendJsonAsync(HttpMethod method, string path, object? body, CancellationToken ct = default)
    {
        using var r = await SendAsync(method, path, body == null ? null : () => Json(body), ct);
        var text = await r.Content.ReadAsStringAsync(ct);
        if (!r.IsSuccessStatusCode) throw new ApiException((int)r.StatusCode, Clean(text, r));
        try { return string.IsNullOrWhiteSpace(text) ? null : JsonNode.Parse(text); }
        catch { return null; }
    }

    public async Task<byte[]> GetBytesAsync(string path, CancellationToken ct = default)
    {
        using var r = await SendAsync(HttpMethod.Get, path, null, ct);
        if (!r.IsSuccessStatusCode)
            throw new ApiException((int)r.StatusCode, Clean(await r.Content.ReadAsStringAsync(ct), r));
        return await r.Content.ReadAsByteArrayAsync(ct);
    }

    static string Clean(string text, HttpResponseMessage r)
    {
        text = text.Trim();
        if (text.StartsWith("{"))
        {
            try
            {
                var n = JsonNode.Parse(text);
                var e = J.SN(n, "error") ?? J.SN(n, "message");
                if (!string.IsNullOrEmpty(e)) return e!;
            }
            catch { }
        }
        if (text.Length == 0) return $"{(int)r.StatusCode} {r.ReasonPhrase}";
        return text.Length > 300 ? text[..300] : text;
    }

    /// The iPhone's own API, reached through the engine (which adds the PIN).
    public static string Phone(string path) => "/api/iphone" + path;
}

public sealed class ApiException(int status, string message) : Exception(message)
{
    public int Status { get; } = status;
}

/// Finds and starts newexplorer-companion.exe, the engine that sits beside this app.
public static class Engine
{
    public static string EnginePath => Path.Combine(AppContext.BaseDirectory, "newexplorer-companion.exe");

    public static int ConfiguredUiPort()
    {
        try
        {
            var p = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "NewExplorer", "config.json");
            if (File.Exists(p))
            {
                var n = JsonNode.Parse(File.ReadAllText(p));
                var v = J.LN(n, "ui_port");
                if (v is > 0 and < 65536) return (int)v.Value;
            }
        }
        catch { }
        return 8089;
    }

    public static bool Start()
    {
        if (!File.Exists(EnginePath)) return false;
        try
        {
            Process.Start(new ProcessStartInfo(EnginePath, "--background")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = AppContext.BaseDirectory,
            });
            return true;
        }
        catch { return false; }
    }
}

public static class Fmt
{
    public static string Bytes(double b)
    {
        string[] u = ["bytes", "KB", "MB", "GB", "TB"];
        int i = 0;
        while (b >= 1000 && i < u.Length - 1) { b /= 1000; i++; }
        return i == 0 ? $"{b:0} {u[i]}" : $"{b:0.#} {u[i]}";
    }

    public static string Date(double unixSeconds)
    {
        if (unixSeconds <= 0) return "";
        var d = DateTimeOffset.FromUnixTimeMilliseconds((long)(unixSeconds * 1000)).ToLocalTime();
        var today = DateTimeOffset.Now.Date;
        if (d.Date == today) return "Today " + d.ToString("t");
        if (d.Date == today.AddDays(-1)) return "Yesterday " + d.ToString("t");
        // In a custom format "t" is only the first letter of AM/PM, so add the short time on its own.
        return d.ToString("d MMM yyyy") + ", " + d.ToString("t");
    }

    public static string Duration(double seconds)
    {
        if (seconds <= 0) return "";
        var t = TimeSpan.FromSeconds(Math.Round(seconds));
        return t.TotalHours >= 1 ? t.ToString(@"h\:mm\:ss") : t.ToString(@"m\:ss");
    }
}
