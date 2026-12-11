using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace NewExplorerCompanion;

/// One thing waiting to move: a save to the PC, an upload to the iPhone or a ZIP.
public sealed class TransferJob
{
    public required string Kind; // save, upload, zip
    public required string Label;
    public List<object> Items = new();          // save and zip: the engine's item shapes
    public List<string> Files = new();          // upload: paths on this PC
    public string Root = "", Folder = "/";      // upload destination on the iPhone
    public string? ZipPath;                     // zip destination on this PC
    public Action? Done;
}

/// Runs transfers one after another, like the old dashboard, and draws the bar at the bottom of the
/// window: what is moving, how far it got, its speed, Cancel, and the jobs still waiting.
public sealed class TransferQueue
{
    readonly CompanionState _state;
    readonly Action<string, bool> _toast;
    readonly Queue<TransferJob> _waiting = new();
    TransferJob? _active;
    string? _uploadJob;
    bool _stopUploads;
    JsonNode? _snapshot;
    JsonArray _phone = new();
    CancellationTokenSource? _zipCancel;

    // The bar.
    public Border View { get; }
    readonly TextBlock _name = new() { TextTrimming = TextTrimming.CharacterEllipsis, FontWeight = Ui.SemiBold };
    readonly TextBlock _metrics = Ui.Caption("");
    readonly ProgressBar _bar = new() { Minimum = 0, Maximum = 100, IsIndeterminate = true };
    readonly Button _cancel;
    readonly Button _queueButton;
    readonly StackPanel _queueList = new() { Spacing = 6, MinWidth = 280 };
    readonly StackPanel _phoneRows = new() { Spacing = 6 };
    readonly Grid _mine;
    readonly FontIcon _icon = Ui.Icon(Ui.Glyph.Download, 18);

    public TransferQueue(CompanionState state, Action<string, bool> toast)
    {
        _state = state;
        _toast = toast;
        _cancel = Ui.Button("Cancel", Ui.Glyph.Cancel, click: async (_, _) => await CancelAsync());
        _queueButton = new Button { Content = "Queue (0)" };
        _queueButton.Flyout = new Flyout { Content = _queueList, Placement = FlyoutPlacementMode.TopEdgeAlignedRight };
        var text = Ui.Stack(4, Orientation.Vertical, _name, _metrics, _bar);
        _icon.VerticalAlignment = VerticalAlignment.Center;
        _mine = Ui.Columns(14, (_icon, Ui.Auto), (text, Ui.Star()), (_queueButton, Ui.Auto), (_cancel, Ui.Auto));
        _queueButton.VerticalAlignment = VerticalAlignment.Center;
        _cancel.VerticalAlignment = VerticalAlignment.Center;
        View = new Border
        {
            Child = Ui.Stack(10, Orientation.Vertical, _mine, _phoneRows),
            Padding = new Thickness(18, 12, 18, 12),
            Margin = new Thickness(16, 0, 16, 16),
            CornerRadius = new CornerRadius(12),
            Background = Ui.Brush("AcrylicInAppFillColorDefaultBrush"),
            BorderBrush = Ui.Brush("SurfaceStrokeColorDefaultBrush"),
            BorderThickness = new Thickness(1),
            Visibility = Visibility.Collapsed,
            Shadow = new Microsoft.UI.Xaml.Media.ThemeShadow(),
            Translation = new System.Numerics.Vector3(0, 0, 24),
        };
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(600) };
        timer.Tick += async (_, _) => await PollAsync();
        timer.Start();
    }

    public bool Busy => _active != null || _waiting.Count > 0;

    public void Add(TransferJob job)
    {
        _waiting.Enqueue(job);
        Render();
        _ = RunNextAsync();
    }

    async Task RunNextAsync()
    {
        if (_active != null || _waiting.Count == 0) return;
        _active = _waiting.Dequeue();
        _snapshot = null;
        Render();
        var job = _active;
        try
        {
            switch (job.Kind)
            {
                case "upload": await UploadAsync(job); break;
                case "zip": await ZipAsync(job); break;
                default: await SaveAsync(job); break;
            }
        }
        catch (Exception e)
        {
            _toast(e.Message, true);
        }
        finally
        {
            _active = null;
            _uploadJob = null;
            _stopUploads = false;
            _snapshot = null;
            _zipCancel = null;
            job.Done?.Invoke();
            Render();
            _ = RunNextAsync();
        }
    }

    async Task SaveAsync(TransferJob job)
    {
        var r = await _state.Api.SendJsonAsync(HttpMethod.Post, "/_nx_ui/save-from-iphone", new { items = job.Items });
        var saved = J.L(r, "saved");
        _toast($"Saved {saved} item{(saved == 1 ? "" : "s")} to {J.S(r, "destination")}", false);
    }

    async Task UploadAsync(TransferJob job)
    {
        int done = 0;
        for (int i = 0; i < job.Files.Count; i++)
        {
            if (_stopUploads) break;
            var path = job.Files[i];
            var name = Path.GetFileName(path);
            _uploadJob = Guid.NewGuid().ToString();
            _snapshot = null;
            Render();
            var dest = job.Folder == "/" ? "/" + name : job.Folder.TrimEnd('/') + "/" + name;
            var url = CompanionApi.Phone($"/_nx_usb/files/upload?root={J.Q(job.Root)}&path={J.Q(dest)}&overwrite=1&job={J.Q(_uploadJob)}&index={i + 1}&count={job.Files.Count}");
            var length = new FileInfo(path).Length;
            using var r = await _state.Api.SendAsync(HttpMethod.Put, url, () =>
            {
                var content = new StreamContent(File.OpenRead(path), 1 << 20);
                content.Headers.ContentLength = length;
                content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/octet-stream");
                return content;
            });
            if (!r.IsSuccessStatusCode && (int)r.StatusCode == 409 && _stopUploads) break;
            if (!r.IsSuccessStatusCode) throw new IOException(await r.Content.ReadAsStringAsync());
            done++;
        }
        _toast(_stopUploads ? $"Upload stopped after {done} of {job.Files.Count}." : $"Copied {done} of {job.Files.Count} to your iPhone.", false);
    }

    async Task ZipAsync(TransferJob job)
    {
        _zipCancel = new CancellationTokenSource();
        var tmp = job.ZipPath! + ".part";
        try
        {
            using var r = await _state.Api.SendAsync(HttpMethod.Post, "/_nx_ui/download-zip",
                () => CompanionApi.Json(new { items = job.Items }), _zipCancel.Token, stream: true);
            if (!r.IsSuccessStatusCode) throw new IOException(await r.Content.ReadAsStringAsync());
            await using (var src = await r.Content.ReadAsStreamAsync(_zipCancel.Token))
            await using (var dst = File.Create(tmp))
            {
                var buffer = new byte[1 << 20];
                long total = 0;
                var started = DateTime.UtcNow;
                int n;
                while ((n = await src.ReadAsync(buffer, _zipCancel.Token)) > 0)
                {
                    await dst.WriteAsync(buffer.AsMemory(0, n), _zipCancel.Token);
                    total += n;
                    var secs = Math.Max(0.001, (DateTime.UtcNow - started).TotalSeconds);
                    _snapshot = new JsonObject
                    {
                        ["name"] = Path.GetFileName(job.ZipPath),
                        ["bytes"] = total,
                        ["speed"] = total / secs,
                        ["state"] = "copying",
                        ["direction"] = "iPhone to PC",
                        ["count"] = 1,
                        ["index"] = 1,
                    };
                }
            }
            File.Move(tmp, job.ZipPath!, true);
            _toast("ZIP saved to " + job.ZipPath, false);
        }
        catch (OperationCanceledException)
        {
            try { File.Delete(tmp); } catch { }
            _toast("ZIP cancelled.", false);
        }
        catch
        {
            try { File.Delete(tmp); } catch { }
            throw;
        }
    }

    async Task CancelAsync()
    {
        _cancel.IsEnabled = false;
        try
        {
            if (_active?.Kind == "zip") { _zipCancel?.Cancel(); return; }
            if (_uploadJob != null)
            {
                _stopUploads = true;
                await _state.Api.SendJsonAsync(HttpMethod.Post, CompanionApi.Phone("/_nx_usb/upload-cancel?job=" + J.Q(_uploadJob)), null);
                return;
            }
            var id = J.SN(_snapshot, "id");
            if (id != null)
                await _state.Api.SendJsonAsync(HttpMethod.Post, "/_nx_ui/transfer/cancel?id=" + J.Q(id), null);
        }
        catch (Exception e) { _toast(e.Message, true); }
    }

    bool _polling;
    async Task PollAsync()
    {
        if (_polling || !_state.EngineUp) return;
        _polling = true;
        try
        {
            if (_active != null && _active.Kind != "zip")
            {
                var job = _uploadJob;
                var snap = job != null
                    ? await _state.Api.GetJsonAsync(CompanionApi.Phone("/_nx_usb/upload-status?job=" + J.Q(job)))
                    : await _state.Api.GetJsonAsync("/_nx_ui/transfer");
                if (job == _uploadJob) _snapshot = snap;
            }
            _phone = await _state.Api.GetJsonAsync("/_nx_ui/phone-transfers") as JsonArray ?? new JsonArray();
        }
        catch { /* A missed status read must not stop a copy. */ }
        finally
        {
            _polling = false;
            Render();
        }
    }

    static string Metrics(JsonNode? p)
    {
        var bytes = J.D(p, "bytes");
        var total = J.LN(p, "total");
        var speed = J.D(p, "speed");
        var dir = J.S(p, "direction");
        var parts = new List<string>();
        if (dir.Length > 0) parts.Add(dir.Replace(" to ", " → "));
        parts.Add(total is > 0 ? $"{Fmt.Bytes(bytes)} of {Fmt.Bytes(total.Value)}" : Fmt.Bytes(bytes));
        if (total is > 0) parts.Add($"{Math.Min(100, 100 * bytes / total.Value):0}%");
        if (speed > 0) parts.Add($"{speed / 1e6:0.0} MB/s");
        return string.Join("  ·  ", parts);
    }

    void Render()
    {
        var p = _snapshot;
        var state = J.S(p, "state");
        bool running = state is "preparing" or "copying";
        bool mine = _active != null;
        _mine.Visibility = mine ? Visibility.Visible : Visibility.Collapsed;
        if (mine)
        {
            _icon.Glyph = _active!.Kind == "upload" ? Ui.Glyph.Upload : _active.Kind == "zip" ? Ui.Glyph.Zip : Ui.Glyph.Download;
            if (running)
            {
                var count = J.L(p, "count");
                _name.Text = J.S(p, "name") + (count > 1 ? $"  ({J.L(p, "index")} of {count})" : "");
                _metrics.Text = Metrics(p);
                var total = J.LN(p, "total");
                if (total is > 0)
                {
                    _bar.IsIndeterminate = false;
                    _bar.Value = Math.Min(100, 100 * J.D(p, "bytes") / total.Value);
                }
                else _bar.IsIndeterminate = true;
                bool cancelling = J.B(p, "cancel_requested");
                _cancel.IsEnabled = !cancelling;
                ((TextBlock)((StackPanel)_cancel.Content).Children[1]).Text = cancelling ? "Cancelling…" : "Cancel";
            }
            else
            {
                _name.Text = "Preparing " + _active.Label;
                _metrics.Text = "Starting…";
                _bar.IsIndeterminate = true;
                _cancel.IsEnabled = _active.Kind == "zip";
            }
        }
        _queueButton.Content = $"Queue ({_waiting.Count})";
        _queueButton.Visibility = _waiting.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        _queueList.Children.Clear();
        foreach (var job in _waiting.ToArray())
        {
            var remove = Ui.IconButton(Ui.Glyph.Cancel, "Remove from the queue", (_, _) =>
            {
                var keep = _waiting.Where(j => j != job).ToList();
                _waiting.Clear();
                foreach (var k in keep) _waiting.Enqueue(k);
                Render();
            });
            _queueList.Children.Add(Ui.Columns(8, (Ui.Text(job.Label, wrap: false), Ui.Star()), (remove, Ui.Auto)));
        }

        // Copies the iPhone started (Browse PC on the phone).
        _phoneRows.Children.Clear();
        foreach (var t in _phone)
        {
            var total = J.LN(t, "total");
            var bar = new ProgressBar { Minimum = 0, Maximum = 100 };
            if (total is > 0) bar.Value = Math.Min(100, 100 * J.D(t, "bytes") / total.Value); else bar.IsIndeterminate = true;
            var count = J.L(t, "count");
            var title = Ui.Text("iPhone: " + J.S(t, "name") + (count > 1 ? $"  ({J.L(t, "index")} of {count})" : ""), wrap: false);
            _phoneRows.Children.Add(Ui.Stack(4, Orientation.Vertical, title, Ui.Caption(Metrics(t)), bar));
        }
        View.Visibility = mine || _phone.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }
}
