using Microsoft.UI.Xaml;

namespace CodexSessionManager.Windows;

public sealed partial class BrowserApplication : Application
{
    private BrowserWindow? _window;

    public BrowserApplication() => InitializeComponent();

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var demo = Environment.GetCommandLineArgs().Contains("--demo", StringComparer.Ordinal);
        _window = new BrowserWindow(demo);
        _window.Activate();
    }
}
