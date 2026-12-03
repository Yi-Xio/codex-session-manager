using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Windows.Graphics;
using WinRT.Interop;

namespace CodexSessionManager.Windows;

internal sealed class BrowserWindow : Window
{
    private readonly BrowserView _view;
    private readonly StatusTray _tray;
    private readonly nint _handle;
    private bool _closing;

    public BrowserWindow(bool demo)
    {
        Title = "CodeX 会话管理";
        _handle = WindowNative.GetWindowHandle(this);
        var icon = Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
        if (File.Exists(icon)) AppWindow.SetIcon(icon);

        var display = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest);
        if (display is { WorkArea: { Width: > 0, Height: > 0 } workArea })
            AppWindow.MoveAndResize(BrowserWindowLayout.InitialBounds(workArea, FrameSize, Dpi), display);
        ApplyMinimumSize();
        AppWindow.Changed += (_, args) =>
        {
            if (args.DidPositionChange || args.DidPresenterChange) ApplyMinimumSize();
        };

        _view = new BrowserView(demo, AppWindow.ClientSize.Width * 96.0 / Dpi, _handle);
        Content = _view;
        _tray = new StatusTray(this, icon, OpenFromTray, Quit);
        AppWindow.Closing += (_, args) =>
        {
            if (_view.CompletingOperation || _view.ChoosingDirectory)
            {
                args.Cancel = true;
                return;
            }
            if (!_closing && _tray.Available)
            {
                args.Cancel = true;
                AppWindow.Hide();
            }
        };
        Closed += (_, _) =>
        {
            _closing = true;
            _tray.Dispose();
            _view.Dispose();
        };
        _view.Open();
    }

    private uint Dpi
    {
        get
        {
            var dpi = GetDpiForWindow(_handle);
            return dpi == 0 ? 96u : dpi;
        }
    }

    private SizeInt32 FrameSize
    {
        get
        {
            var outer = AppWindow.Size;
            var client = AppWindow.ClientSize;
            return new SizeInt32(Math.Max(0, outer.Width - client.Width), Math.Max(0, outer.Height - client.Height));
        }
    }

    private void ApplyMinimumSize()
    {
        if (AppWindow.Presenter is not OverlappedPresenter presenter) return;
        var display = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest);
        if (display?.WorkArea is not { Width: > 0, Height: > 0 } workArea) return;
        var minimum = BrowserWindowLayout.MinimumSize(workArea, FrameSize, Dpi);
        if (presenter.PreferredMinimumWidth != minimum.Width) presenter.PreferredMinimumWidth = minimum.Width;
        if (presenter.PreferredMinimumHeight != minimum.Height) presenter.PreferredMinimumHeight = minimum.Height;
    }

    private void OpenFromTray()
    {
        AppWindow.Show();
        Activate();
        _view.Refresh();
    }

    private void Quit()
    {
        if (_view.ChoosingDirectory) return;
        if (_view.CompletingOperation)
        {
            OpenFromTray();
            return;
        }
        _closing = true;
        Close();
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetDpiForWindow(nint window);
}
