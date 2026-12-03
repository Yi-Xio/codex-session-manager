using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace CodexSessionManager.Windows;

internal sealed class CompactContentDialog : ContentDialog
{
    private const double ButtonSpacing = 8;

    public CompactContentDialog() => Opened += (_, _) => UpdateActionLayout();

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        UpdateActionLayout();
    }

    public void UpdateActionLayout()
    {
        if (GetTemplateChild("BackgroundElement") is FrameworkElement surface)
            surface.MinHeight = 0;

        if (GetTemplateChild("CommandSpace") is not Grid actions) return;
        var padding = actions.Padding;
        actions.Padding = new Thickness(padding.Left, 12, padding.Right, 12);

        var occupiedColumns = new SortedSet<int>();
        foreach (var button in actions.Children.OfType<Button>())
        {
            button.HorizontalAlignment = HorizontalAlignment.Right;
            button.MinWidth = 64;
            var buttonPadding = button.Padding;
            button.Padding = new Thickness(14, buttonPadding.Top, 14, buttonPadding.Bottom);
            if (button.Content is string { Length: > 0 })
                occupiedColumns.Add(Grid.GetColumn(button));
        }
        if (occupiedColumns.Count == 0) return;

        // WinUI assigns columns according to the visible native buttons.
        // Let the first occupied column fill the row and give later buttons their natural width.
        for (var index = 0; index < actions.ColumnDefinitions.Count; index++)
        {
            var width = index == occupiedColumns.Min
                ? new GridLength(1, GridUnitType.Star)
                : occupiedColumns.Contains(index)
                    ? GridLength.Auto
                    : new GridLength(index > occupiedColumns.Min && occupiedColumns.Contains(index + 1) ? ButtonSpacing : 0);
            actions.ColumnDefinitions[index].Width = width;
        }
    }
}
