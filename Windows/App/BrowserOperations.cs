using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using WinRT.Interop;
using Windows.Storage.Pickers;

namespace CodexSessionManager.Windows;

internal sealed partial class BrowserView
{
    private BrowserOperation? _shownOperation;
    private string? _pickerToken;
    private string? _dismissedOperation;
    private CompactContentDialog? _operationDialog;
    private bool _confirmingOperation;

    public bool CompletingOperation => _confirmingOperation || _shownOperation?.Phase == "running";
    public bool ChoosingDirectory => _shownOperation?.Phase == "chooseDirectory";

    private FrameworkElement OperationFooter(BrowserDetails details)
    {
        var footer = new Grid { ColumnSpacing = 10 };
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var status = details.Activity ?? details.Actions?.DeletionDisabled;
        if (status is not null)
        {
            var hint = SecondaryText(status, 12);
            hint.TextTrimming = TextTrimming.CharacterEllipsis;
            hint.VerticalAlignment = VerticalAlignment.Center;
            ToolTipService.SetToolTip(hint, status);
            footer.Children.Add(hint);
        }
        if (details.Actions is { } actions)
        {
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            if (details.Key.StartsWith("session:", StringComparison.Ordinal))
                buttons.Children.Add(OperationButton("迁移工作区", Symbol.Folder, "migrate", details.Key, actions.MigrationDisabled));
            var command = details.Key.StartsWith("workspace:", StringComparison.Ordinal) ? "cleanupWorkspace" : "delete";
            buttons.Children.Add(OperationButton("删除", Symbol.Delete, command, details.Key, actions.DeletionDisabled));
            Grid.SetColumn(buttons, 1);
            footer.Children.Add(buttons);
        }
        return footer;
    }

    private Button OperationButton(string title, Symbol symbol, string command, string key, string? reason)
    {
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        content.Children.Add(new SymbolIcon(symbol) { VerticalAlignment = VerticalAlignment.Center });
        content.Children.Add(new TextBlock { Text = title, VerticalAlignment = VerticalAlignment.Center });
        var button = new Button { Content = content, IsEnabled = reason is null };
        AutomationProperties.SetName(button, title);
        if (reason is not null) AutomationProperties.SetHelpText(button, reason);
        button.Click += (_, _) => _core.Send(new BrowserCommand(command, key));
        return button;
    }

    private void AppendOperationMenu(MenuFlyout menu, BrowserRow row)
    {
        if (row.Actions is not { } actions) return;
        if (menu.Items.Count > 0) menu.Items.Add(new MenuFlyoutSeparator());
        if (row.Kind == "session")
        {
            var migrate = new MenuFlyoutItem
            {
                Text = "迁移工作区",
                Icon = new SymbolIcon(Symbol.Folder),
                IsEnabled = actions.MigrationDisabled is null
            };
            migrate.Click += (_, _) => _core.Send(new BrowserCommand("migrate", row.Key));
            menu.Items.Add(migrate);
        }
        var delete = new MenuFlyoutItem
        {
            Text = "删除",
            Icon = new SymbolIcon(Symbol.Delete),
            IsEnabled = actions.DeletionDisabled is null
        };
        delete.Click += (_, _) => _core.Send(new BrowserCommand(row.Kind == "workspace" ? "cleanupWorkspace" : "delete", row.Key));
        menu.Items.Add(delete);
    }

    private void PresentOperation(BrowserOperation? operation)
    {
        if (operation is null)
        {
            _shownOperation = null;
            _dismissedOperation = null;
            _confirmingOperation = false;
            _operationDialog?.Hide();
            return;
        }
        if (_dismissedOperation == operation.Token) return;
        if (_shownOperation is { } prior && (prior with { Entries = operation.Entries }) == operation
            && prior.Entries.SequenceEqual(operation.Entries)) return;
        _shownOperation = operation;
        _confirmingOperation = false;
        if (operation.Phase == "chooseDirectory")
        {
            if (_pickerToken == operation.Token) return;
            _pickerToken = operation.Token;
            _ = PickDirectory(operation);
            return;
        }
        if (_operationDialog is { } dialog) FillOperationDialog(dialog, operation);
        else _ = ShowOperationDialog(operation);
    }

    private async Task PickDirectory(BrowserOperation operation)
    {
        try
        {
            var picker = new FolderPicker { CommitButtonText = "迁移会话" };
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, _windowHandle);
            var destination = await picker.PickSingleFolderAsync();
            if (_shownOperation?.Token != operation.Token) return;
            if (destination is null)
            {
                _dismissedOperation = operation.Token;
                _core.Send(new BrowserCommand("dismissOperation", operation.Token));
                return;
            }
            _confirmingOperation = true;
            _core.Send(new BrowserCommand("confirmOperation", operation.Token, destination.Path));
        }
        catch (Exception error) when (error is System.Runtime.InteropServices.COMException or InvalidOperationException)
        {
            _core.Send(new BrowserCommand("dismissOperation", operation.Token));
            _warning.Text = "无法打开系统目录选择器";
        }
    }

    private async Task ShowOperationDialog(BrowserOperation operation)
    {
        var dialog = new CompactContentDialog { XamlRoot = XamlRoot };
        _operationDialog = dialog;
        FillOperationDialog(dialog, operation);
        dialog.PrimaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            if (_shownOperation is not { Phase: "confirm" } current || _confirmingOperation) return;
            _confirmingOperation = true;
            dialog.IsPrimaryButtonEnabled = false;
            _core.Send(new BrowserCommand("confirmOperation", current.Token));
        };
        dialog.Closing += (_, args) => args.Cancel = CompletingOperation;
        try
        {
            await dialog.ShowAsync();
        }
        finally
        {
            _operationDialog = null;
            if (_shownOperation?.Token == operation.Token && !CompletingOperation)
            {
                _shownOperation = null;
                _dismissedOperation = operation.Token;
                _core.Send(new BrowserCommand("dismissOperation", operation.Token));
            }
        }
    }

    private void FillOperationDialog(CompactContentDialog dialog, BrowserOperation operation)
    {
        var progress = operation.Phase == "running" || operation.Phase == "checking";
        dialog.Title = progress ? null : operation.Title;
        dialog.PrimaryButtonText = operation.Phase == "confirm" ? "永久删除" : string.Empty;
        dialog.IsPrimaryButtonEnabled = operation.Phase == "confirm";
        dialog.CloseButtonText = operation.Phase switch
        {
            "confirm" => "取消",
            "blocked" or "checking" => "关闭",
            "result" => "确定",
            _ => string.Empty
        };
        dialog.DefaultButton = progress ? ContentDialogButton.None : ContentDialogButton.Close;
        if (progress)
        {
            var content = new StackPanel
            {
                Spacing = 10, Margin = new Thickness(0, 6, 0, 6),
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center
            };
            var ring = new ProgressRing { IsActive = true, Width = 32, Height = 32, HorizontalAlignment = HorizontalAlignment.Center };
            AutomationProperties.SetName(ring, operation.Title);
            var status = new TextBlock { Text = operation.Title, HorizontalAlignment = HorizontalAlignment.Center, TextAlignment = TextAlignment.Center };
            content.Children.Add(ring);
            content.Children.Add(status);
            var frame = new Grid { MinWidth = operation.Workspace ? 380 : 220 };
            if (operation.Workspace) frame.Height = 232;
            frame.Children.Add(content);
            dialog.Content = frame;
            dialog.UpdateActionLayout();
            return;
        }

        var details = new StackPanel { Spacing = 12, MinWidth = operation.Workspace ? 380 : 220 };
        if (operation.Path is { } path) details.Children.Add(DialogText(path));
        if (operation.Entries.Length > 0)
        {
            var entries = new StackPanel { Spacing = 10, Padding = new Thickness(12, 8, 12, 8) };
            foreach (var entry in operation.Entries)
            {
                var row = new StackPanel { Spacing = 3 };
                row.Children.Add(DialogText(entry.Title));
                if (entry.Subtitle is { } subtitle) row.Children.Add(DialogText(subtitle, secondary: true));
                entries.Children.Add(row);
            }
            details.Children.Add(new Border
            {
                BorderBrush = Divider, BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(8),
                Child = new ScrollViewer { Content = entries, MaxHeight = 164 }
            });
        }
        if (operation.Message is { Length: > 0 } message) details.Children.Add(DialogText(message));
        dialog.Content = operation.Workspace
            ? new ScrollViewer
            {
                Content = details, Height = 232, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
            }
            : details;
        dialog.UpdateActionLayout();
    }

    private TextBlock DialogText(string text, bool secondary = false)
    {
        var block = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, FontSize = secondary ? 12 : 14 };
        if (secondary) block.Foreground = Secondary;
        return block;
    }

    private void ConnectionFailed(string error)
    {
        if (CompletingOperation && _shownOperation is { } operation)
        {
            PresentOperation(operation with { Phase = "result", Title = "结果待确认", Message = error });
        }
        ShowFailure(error);
    }
}
