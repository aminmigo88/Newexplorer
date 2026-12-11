using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace NewExplorerCompanion;

/// One window at a time: a second start (the Start menu, the tray's Open, the engine) hands its
/// arguments to the window that is already open and exits.
public static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        var main = AppInstance.FindOrRegisterForKey("NewExplorerCompanion.Window");
        if (!main.IsCurrent)
        {
            var activation = AppInstance.GetCurrent().GetActivatedEventArgs();
            using var done = new ManualResetEventSlim(false);
            Task.Run(async () =>
            {
                try { await main.RedirectActivationToAsync(activation); }
                catch { }
                finally { done.Set(); }
            });
            done.Wait(TimeSpan.FromSeconds(5));
            return 0;
        }
        main.Activated += (_, e) => App.Instance?.OnRedirected(e);
        Application.Start(_ =>
        {
            var context = new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(context);
            _ = new App(args);
        });
        return 0;
    }
}

/// What the command line asks for. The engine passes --ui-url; --page opens one section.
public sealed record Options(Uri? UiUrl, string? Page)
{
    public static Options Parse(IReadOnlyList<string> args)
    {
        Uri? url = null;
        string? page = null;
        for (int i = 0; i < args.Count; i++)
        {
            var a = args[i];
            if (a == "--ui-url" && i + 1 < args.Count)
            {
                if (Uri.TryCreate(args[++i], UriKind.Absolute, out var u)
                    && u.Scheme == "http" && (u.Host == "127.0.0.1" || u.Host == "localhost"))
                    url = new Uri($"http://127.0.0.1:{u.Port}/");
            }
            else if (a == "--page" && i + 1 < args.Count)
            {
                page = args[++i].ToLowerInvariant();
            }
        }
        return new Options(url, page);
    }

    /// The command line of a redirected start, split like Windows does for simple arguments.
    public static Options ParseCommandLine(string? commandLine)
    {
        if (string.IsNullOrWhiteSpace(commandLine)) return new Options(null, null);
        var parts = new List<string>();
        var current = new System.Text.StringBuilder();
        bool quoted = false;
        foreach (var c in commandLine)
        {
            if (c == '"') { quoted = !quoted; continue; }
            if (char.IsWhiteSpace(c) && !quoted)
            {
                if (current.Length > 0) { parts.Add(current.ToString()); current.Clear(); }
                continue;
            }
            current.Append(c);
        }
        if (current.Length > 0) parts.Add(current.ToString());
        return Parse(parts);
    }
}
