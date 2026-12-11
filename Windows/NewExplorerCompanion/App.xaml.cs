using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace NewExplorerCompanion;

public partial class App : Application
{
    public static App? Instance { get; private set; }
    readonly string[] _args;
    MainWindow? _window;

    public App(string[] args)
    {
        _args = args;
        Instance = this;
        InitializeComponent();
        UnhandledException += (_, e) =>
        {
            // Keep the window open; the page that failed shows its own message.
            e.Handled = true;
            _window?.ShowMessage("Something went wrong: " + e.Message, isError: true);
        };
    }

    protected override void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs e)
    {
        _window = new MainWindow(Options.Parse(_args));
        _window.Activate();
    }

    public void OnRedirected(AppActivationArguments e)
    {
        string? commandLine = null;
        if (e.Data is Windows.ApplicationModel.Activation.ILaunchActivatedEventArgs launch)
            commandLine = launch.Arguments;
        var options = Options.ParseCommandLine(commandLine);
        _window?.DispatcherQueue.TryEnqueue(() => _window.BringToFront(options));
    }
}
