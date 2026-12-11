using System.Text.Json.Nodes;
using Microsoft.UI.Dispatching;

namespace NewExplorerCompanion;

public sealed record PhoneRoot(string Id, string Title);

/// What the window knows about the engine and the iPhone, refreshed every second and a half.
/// Changed fires on the UI thread.
public sealed class CompanionState
{
    public CompanionApi Api { get; }
    readonly DispatcherQueue _ui;
    DateTime _lastEngineStart = DateTime.MinValue;
    bool _verifying;

    public JsonNode? Status { get; private set; }
    public bool EngineUp { get; private set; }
    public bool EngineMissing { get; private set; }
    public bool Unlocked { get; private set; }
    public List<PhoneRoot> Roots { get; private set; } = new();

    public event Action? Changed;

    public CompanionState(CompanionApi api, DispatcherQueue ui)
    {
        Api = api;
        _ui = ui;
    }

    public string UsbState => J.S(Status, "usb_state");
    public bool Connected => EngineUp && UsbState == "connected";
    /// "usb" or "wifi": how the iPhone is reached right now.
    public string Link => J.SN(Status, "link") ?? "usb";
    public string Version => J.S(Status, "version");
    public string IphoneVersion => J.S(Status, "iphone_version");
    public string SharedRoot => J.S(Status, "shared_root");
    public string Hostname => J.S(Status, "hostname");

    void Raise() => _ui.TryEnqueue(() => Changed?.Invoke());

    public void StartPolling()
    {
        _ = Task.Run(async () =>
        {
            while (true)
            {
                await PollOnceAsync();
                await Task.Delay(1500);
            }
        });
    }

    public async Task PollOnceAsync()
    {
        try
        {
            var status = await Api.GetJsonAsync("/_nx_ui/status");
            var wasUp = EngineUp;
            Status = status;
            EngineUp = true;
            EngineMissing = false;
            bool connected = UsbState == "connected";
            bool pinSet = J.B(status, "pin_set");
            if (!connected || !pinSet)
            {
                if (Unlocked) { Unlocked = false; Roots = new(); }
            }
            else if (!Unlocked && !_verifying)
            {
                _verifying = true;
                try { await LoadRootsAsync(); }
                catch (ApiException e) when (e.Status == 401)
                {
                    try { await Api.SendJsonAsync(HttpMethod.Delete, "/_nx_ui/pin", null); } catch { }
                }
                catch { }
                finally { _verifying = false; }
            }
            Raise();
        }
        catch
        {
            if (EngineUp || Status == null)
            {
                EngineUp = false;
                Unlocked = false;
                Raise();
            }
            if (DateTime.UtcNow - _lastEngineStart > TimeSpan.FromSeconds(20))
            {
                _lastEngineStart = DateTime.UtcNow;
                EngineMissing = !Engine.Start();
                Raise();
            }
        }
    }

    async Task LoadRootsAsync()
    {
        var n = await Api.GetJsonAsync(CompanionApi.Phone("/_nx_usb/roots"));
        var roots = new List<PhoneRoot>();
        foreach (var r in J.A(n, "roots"))
        {
            var id = J.S(r, "id");
            if (id.Length > 0) roots.Add(new PhoneRoot(id, J.S(r, "title")));
        }
        Roots = roots;
        Unlocked = true;
    }

    /// Checks the PIN with the iPhone. Returns an error to show, or null when it worked.
    public async Task<string?> UnlockAsync(string pin)
    {
        var clean = new string(pin.Where(c => !char.IsWhiteSpace(c)).ToArray());
        if (clean.Length == 0) return "Enter the PIN shown on your iPhone.";
        try
        {
            await Api.SendJsonAsync(HttpMethod.Post, "/_nx_ui/pin", new { pin = clean });
            await LoadRootsAsync();
            Raise();
            return null;
        }
        catch (ApiException e) when (e.Status == 401)
        {
            return "That PIN didn't match. After 10 wrong tries your iPhone shows a new one.";
        }
        catch (Exception e)
        {
            return e.Message;
        }
    }

    public async Task LockAsync()
    {
        try { await Api.SendJsonAsync(HttpMethod.Delete, "/_nx_ui/pin", null); } catch { }
        Unlocked = false;
        Roots = new();
        Raise();
    }

    public void ForgetUnlock()
    {
        Unlocked = false;
        Raise();
    }

    public async Task SetConfigAsync(object body)
    {
        await Api.SendJsonAsync(HttpMethod.Post, "/_nx_ui/config", body);
        await PollOnceAsync();
    }
}
