using Windows.Graphics;

namespace CodexSessionManager.Windows;

internal static class BrowserWindowLayout
{
    public const double DefaultSidebarWidth = 380;
    public const int DividerWidth = 1;
    private const int MinimumSidebarWidth = 360;
    private const int MaximumSidebarWidth = 520;
    private const int MinimumDetailWidth = 360;
    private const int WorkAreaMargin = 16;

    public static RectInt32 InitialBounds(RectInt32 workArea, SizeInt32 frame, uint dpi)
    {
        var size = FitWindow(workArea, frame, dpi, 960, 620);
        return new RectInt32(
            workArea.X + (workArea.Width - size.Width) / 2,
            workArea.Y + (workArea.Height - size.Height) / 2,
            size.Width,
            size.Height);
    }

    public static SizeInt32 MinimumSize(RectInt32 workArea, SizeInt32 frame, uint dpi) =>
        FitWindow(workArea, frame, dpi, 720, 420);

    public static double SidebarWidth(double clientWidth, double preferredWidth)
    {
        var available = Math.Max(0, clientWidth - DividerWidth);
        var detail = Math.Min(MinimumDetailWidth, available * 0.60);
        var maximum = Math.Min(MaximumSidebarWidth, available - detail);
        return Math.Clamp(preferredWidth, Math.Min(MinimumSidebarWidth, maximum), maximum);
    }

    private static SizeInt32 FitWindow(RectInt32 workArea, SizeInt32 frame, uint dpi, int width, int height)
    {
        var margin = Pixels(WorkAreaMargin, dpi) * 2;
        return new SizeInt32(
            Math.Min(Pixels(width, dpi) + frame.Width, Math.Max(1, workArea.Width - margin)),
            Math.Min(Pixels(height, dpi) + frame.Height, Math.Max(1, workArea.Height - margin)));
    }

    private static int Pixels(int dips, uint dpi) => (int)Math.Round(dips * (dpi / 96.0));
}
