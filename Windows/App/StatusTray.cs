using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using WinRT.Interop;

namespace CodexSessionManager.Windows;

internal sealed class StatusTray : IDisposable
{
    private const uint Add = 0;
    private const uint Delete = 2;
    private const uint TrayMessage = 0x8001;
    private const uint LeftButtonUp = 0x0202;
    private const uint RightButtonUp = 0x0205;
    private const uint MiddleButtonUp = 0x0208;
    private const uint NullMessage = 0;

    private readonly nint _window;
    private readonly nint _icon;
    private readonly Action _open;
    private readonly Action _quit;
    private readonly SubclassProcedure _procedure;
    private readonly uint _shellCreated;
    private readonly bool _subclassed;
    private bool _disposed;
    public bool Available { get; private set; }

    public StatusTray(Window window, string icon, Action open, Action quit)
    {
        _window = WindowNative.GetWindowHandle(window);
        _open = open;
        _quit = quit;
        _procedure = OnWindowMessage;
        _icon = File.Exists(icon) ? LoadImage(nint.Zero, icon, 1, 16, 16, 0x0010) : nint.Zero;
        _shellCreated = RegisterWindowMessage("TaskbarCreated");
        if (_icon == nint.Zero) return;
        _subclassed = SetWindowSubclass(_window, _procedure, 1, 0);
        if (_subclassed) Register();
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (Available)
        {
            var data = MakeData();
            ShellNotifyIcon(Delete, ref data);
            Available = false;
        }
        if (_subclassed) RemoveWindowSubclass(_window, _procedure, 1);
        if (_icon != nint.Zero) DestroyIcon(_icon);
    }

    private void Register()
    {
        var data = MakeData();
        Available = ShellNotifyIcon(Add, ref data);
    }

    private NotifyIconData MakeData() => new()
    {
        Size = (uint)Marshal.SizeOf<NotifyIconData>(), Window = _window, Id = 1, Flags = 7,
        Message = TrayMessage, Icon = _icon, Tip = "CodeX 会话管理", Info = string.Empty, InfoTitle = string.Empty
    };

    private nint OnWindowMessage(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint data)
    {
        if (message == TrayMessage)
        {
            if ((uint)lParam is LeftButtonUp or MiddleButtonUp) _open();
            else if ((uint)lParam == RightButtonUp) ShowMenu();
            return nint.Zero;
        }
        if (message == _shellCreated && !_disposed) Register();
        return DefSubclassProc(window, message, wParam, lParam);
    }

    private void ShowMenu()
    {
        if (!GetCursorPos(out var point)) return;
        var menu = CreatePopupMenu();
        if (menu == nint.Zero) return;
        uint choice;
        try
        {
            AppendMenu(menu, 0, 1, "打开会话管理");
            AppendMenu(menu, 0x0800, 0, null);
            AppendMenu(menu, 0, 2, "退出");
            SetForegroundWindow(_window);
            choice = TrackPopupMenuEx(menu, 0x0102, point.X, point.Y, _window, nint.Zero);
            PostMessage(_window, NullMessage, 0, nint.Zero);
        }
        finally { DestroyMenu(menu); }
        if (choice == 1) _open();
        if (choice == 2) _quit();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Point { public int X; public int Y; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconData
    {
        public uint Size;
        public nint Window;
        public uint Id;
        public uint Flags;
        public uint Message;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public uint State;
        public uint StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public uint Timeout;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public uint InfoFlags;
        public Guid Guid;
        public nint BalloonIcon;
    }

    private delegate nint SubclassProcedure(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint data);

    [DllImport("shell32.dll", EntryPoint = "Shell_NotifyIconW")]
    private static extern bool ShellNotifyIcon(uint command, ref NotifyIconData data);
    [DllImport("comctl32.dll")]
    private static extern bool SetWindowSubclass(nint hwnd, SubclassProcedure callback, nuint id, nuint data);
    [DllImport("comctl32.dll")]
    private static extern bool RemoveWindowSubclass(nint hwnd, SubclassProcedure callback, nuint id);
    [DllImport("comctl32.dll")]
    private static extern nint DefSubclassProc(nint hwnd, uint message, nuint wParam, nint lParam);
    [DllImport("user32.dll", EntryPoint = "LoadImageW", CharSet = CharSet.Unicode)]
    private static extern nint LoadImage(nint module, string name, uint type, int width, int height, uint flags);
    [DllImport("user32.dll")]
    private static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll", EntryPoint = "RegisterWindowMessageW", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessage(string name);
    [DllImport("user32.dll")]
    private static extern nint CreatePopupMenu();
    [DllImport("user32.dll", EntryPoint = "AppendMenuW", CharSet = CharSet.Unicode)]
    private static extern bool AppendMenu(nint menu, uint flags, nuint command, string? text);
    [DllImport("user32.dll")]
    private static extern bool DestroyMenu(nint menu);
    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint hwnd);
    [DllImport("user32.dll")]
    private static extern uint TrackPopupMenuEx(nint menu, uint flags, int x, int y, nint hwnd, nint options);
    [DllImport("user32.dll", EntryPoint = "PostMessageW")]
    private static extern bool PostMessage(nint hwnd, uint message, nuint wParam, nint lParam);
}
