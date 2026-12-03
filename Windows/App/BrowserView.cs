using System.Collections.ObjectModel;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Shapes;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.UI;

namespace CodexSessionManager.Windows;

internal sealed partial class BrowserView : Grid, IDisposable
{
    private const string SidebarReorderFormat = "CodexSessionManager.SidebarReorder";
    private readonly CoreClient _core;
    private readonly bool _demo;
    private readonly nint _windowHandle;
    private readonly Grid _sidebarSurface = new();
    private readonly Grid _detailSurface = new();
    private readonly ColumnDefinition _sidebarWidth = new();
    private readonly ObservableCollection<SidebarTile> _rows = [];
    private readonly ListView _list = new();
    private readonly Border _insertionLine = new() { Height = 2, CornerRadius = new CornerRadius(1), IsHitTestVisible = false };
    private readonly SidebarDivider _divider;
    private readonly StackPanel _emptySidebar = new() { Spacing = 10, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _warning = new() { FontSize = 11, Height = 16, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock _scope = new() { FontSize = 11 };
    private readonly ContentPresenter _details = new()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch
    };
    private readonly TextBlock _detailPrompt = new()
    {
        Text = "选择工作区或会话查看详情", FontSize = 13,
        TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, Margin = new Thickness(24),
        HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
        Visibility = Visibility.Collapsed
    };
    private readonly Button _refresh = new()
    {
        Content = Glyph("\uE72C", 15), Width = 28, Height = 28, MinWidth = 0, MinHeight = 0,
        Padding = new Thickness(0), BorderThickness = new Thickness(0), CornerRadius = new CornerRadius(14),
        VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0)
    };
    private BrowserSnapshot? _snapshot;
    private BrowserDetails? _shownDetails;
    private ScrollViewer? _detailScroll;
    private Storyboard? _detailFade;
    private SidebarTile? _dragSource;
    private (SidebarTile Tile, BrowserCommand Move)? _dropTarget;
    private bool _dark;
    private double _preferredSidebarWidth = BrowserWindowLayout.DefaultSidebarWidth;

    public BrowserView(bool demo, double clientWidth, nint windowHandle)
    {
        _demo = demo;
        _windowHandle = windowHandle;
        _divider = new SidebarDivider(this);
        _core = new CoreClient(DispatcherQueue);
        _core.Snapshot += Update;
        _core.Failed += ConnectionFailed;
        ConfigureLayout();
        ApplySidebarWidth(clientWidth);
        ActualThemeChanged += (_, _) => ApplyTheme();
        ApplyTheme();
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        if (double.IsFinite(availableSize.Width)) ApplySidebarWidth(availableSize.Width);
        return base.MeasureOverride(availableSize);
    }

    private void ConfigureLayout()
    {
        ColumnDefinitions.Add(_sidebarWidth);
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(BrowserWindowLayout.DividerWidth) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Children.Add(_sidebarSurface);
        Grid.SetColumn(_detailSurface, 2);
        Children.Add(_detailSurface);

        Grid.SetColumn(_divider, 1);
        Children.Add(_divider);

        _sidebarSurface.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _sidebarSurface.RowDefinitions.Add(new RowDefinition { Height = new GridLength(26) });
        _sidebarSurface.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        var header = new Grid { Margin = new Thickness(18, 16, 18, 0) };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var labels = new StackPanel { Spacing = 4 };
        var title = new TextBlock { Text = "工作区", FontSize = 16, FontWeight = FontWeights.Bold };
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        _scope.Text = _demo ? "演示数据" : "仅显示 Codex 可列出的已入索引会话";
        labels.Children.Add(title);
        labels.Children.Add(_scope);
        header.Children.Add(labels);
        AutomationProperties.SetName(_refresh, "刷新");
        ToolTipService.SetToolTip(_refresh, "刷新");
        _refresh.Click += (_, _) => Refresh();
        Grid.SetColumn(_refresh, 1);
        header.Children.Add(_refresh);
        _sidebarSurface.Children.Add(header);
        _scope.TextWrapping = TextWrapping.Wrap;
        _warning.Margin = new Thickness(18, 5, 18, 5);
        Grid.SetRow(_warning, 1);
        _sidebarSurface.Children.Add(_warning);

        _list.Margin = new Thickness(8, 0, 8, 12);
        ScrollViewer.SetVerticalScrollBarVisibility(_list, ScrollBarVisibility.Hidden);
        _list.SelectionMode = ListViewSelectionMode.None;
        _list.IsItemClickEnabled = true;
        _list.ItemsSource = _rows;
        _list.ItemContainerTransitions = new TransitionCollection { new RepositionThemeTransition() };
        _list.ItemsPanel = (ItemsPanelTemplate)XamlReader.Load("""
            <ItemsPanelTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
              <ItemsStackPanel ItemsUpdatingScrollMode="KeepItemsInView" />
            </ItemsPanelTemplate>
            """);
        _list.ItemContainerStyle = new Style(typeof(ListViewItem));
        _list.ItemContainerStyle.Setters.Add(new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch));
        _list.ItemContainerStyle.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(0)));
        _list.ItemContainerStyle.Setters.Add(new Setter(FrameworkElement.MinHeightProperty, 0.0));
        _list.ItemClick += (_, args) =>
        {
            if (args.ClickedItem is not SidebarTile tile) return;
            if (tile.Row.Kind != "category") Select(tile.Row);
            else if (tile.Row.HasChildren) Toggle(tile.Row);
        };
        Grid.SetRow(_list, 2);
        _sidebarSurface.Children.Add(_list);
        Grid.SetRow(_emptySidebar, 2);
        _sidebarSurface.Children.Add(_emptySidebar);

        _detailSurface.Children.Add(_details);
        _detailSurface.Children.Add(_detailPrompt);
        ShowLoading();
    }

    private void ApplySidebarWidth(double clientWidth)
    {
        var width = BrowserWindowLayout.SidebarWidth(clientWidth, _preferredSidebarWidth);
        if (width != _sidebarWidth.Width.Value || !_sidebarWidth.Width.IsAbsolute)
            _sidebarWidth.Width = new GridLength(width);
    }

    private void ResizeSidebar(double requestedWidth)
    {
        var width = BrowserWindowLayout.SidebarWidth(ActualWidth, requestedWidth);
        if (width == _sidebarWidth.Width.Value) return;
        _preferredSidebarWidth = width;
        _sidebarWidth.Width = new GridLength(width);
    }

    public void Open() => _core.Open(_demo);

    public void Refresh()
    {
        Open();
        _core.Send(new BrowserCommand("refresh"));
    }

    public void Dispose() => _core.Dispose();

    private void Select(BrowserRow row) => _core.Send(new BrowserCommand("select", row.Key));
    private void Toggle(BrowserRow row) => _core.Send(new BrowserCommand("toggle", row.Key));

    private void Update(BrowserSnapshot snapshot)
    {
        var completed = _shownOperation?.Phase == "running" && snapshot.Operation?.Phase == "result";
        _snapshot = snapshot;
        _warning.Text = snapshot.Warning ?? string.Empty;
        _refresh.IsEnabled = !snapshot.Loading && snapshot.Operation is null;
        PresentOperation(snapshot.Operation);
        if (completed)
        {
            var remaining = snapshot.Rows.Select(row => row.Key).ToHashSet(StringComparer.Ordinal);
            for (var index = _rows.Count - 1; index >= 0; index--)
                if (!remaining.Contains(_rows[index].Row.Key)) _rows.RemoveAt(index);
        }
        UpdateRows(snapshot);
        UpdateOperationDetails(snapshot, completed);
        if (snapshot.Rows.Length > 0)
        {
            _emptySidebar.Children.Clear();
            _emptySidebar.Visibility = Visibility.Collapsed;
        }
        else if (snapshot.Error is { } error) ShowFailure(error);
        else if (snapshot.Loading) ShowLoading();
        else ShowEmpty("没有可显示的会话");
    }

    private void UpdateOperationDetails(BrowserSnapshot snapshot, bool completed)
    {
        if (_detailFade is not null)
        {
            if (snapshot.Details is null) return;
            _detailFade.Stop();
            _detailFade = null;
        }
        if (completed && snapshot.Details is null && _shownDetails is not null
            && new global::Windows.UI.ViewManagement.UISettings().AnimationsEnabled)
        {
            var fade = new Storyboard();
            var opacity = new DoubleAnimation { From = 1, To = 0, Duration = TimeSpan.FromMilliseconds(160) };
            Storyboard.SetTarget(opacity, _details);
            Storyboard.SetTargetProperty(opacity, "Opacity");
            fade.Children.Add(opacity);
            fade.Completed += (_, _) =>
            {
                if (_detailFade != fade) return;
                _detailFade = null;
                fade.Stop();
                ApplyOperationDetails(_snapshot ?? snapshot);
            };
            _detailFade = fade;
            fade.Begin();
            return;
        }
        ApplyOperationDetails(snapshot);
    }

    private void ApplyOperationDetails(BrowserSnapshot snapshot)
    {
        UpdateDetails(snapshot.Details);
        _detailPrompt.Visibility = snapshot.Details is null
            && snapshot.Rows.Any(row => row.Kind == "workspace" || row is { Kind: "category", HasChildren: true })
            ? Visibility.Visible : Visibility.Collapsed;
    }

    private void UpdateRows(BrowserSnapshot snapshot)
    {
        var canMoveCategories = snapshot.Categories.Length > 1;
        var workspaceReorderGroups = snapshot.Rows
            .Where(row => row.Kind == "workspace")
            .GroupBy(row => row.Category)
            .Where(group => group.Count() > 1)
            .Select(group => group.Key)
            .ToHashSet(StringComparer.Ordinal);
        for (var i = 0; i < snapshot.Rows.Length; i++)
        {
            var row = snapshot.Rows[i];
            var canMoveWorkspaces = workspaceReorderGroups.Contains(row.Category);
            if (row.CanReorder && !(row.Kind == "category" ? canMoveCategories : canMoveWorkspaces))
                row = row with { CanReorder = false };
            var old = i;
            while (old < _rows.Count && _rows[old].Row.Key != row.Key) old++;
            if (old == _rows.Count)
                _rows.Insert(i, new SidebarTile(this, row));
            else
            {
                if (old != i) _rows.Move(old, i);
                _rows[i].Update(row);
            }
            var next = i + 1 < snapshot.Rows.Length ? snapshot.Rows[i + 1] : null;
            _rows[i].AllowDrop = row.CanReorder
                || (canMoveCategories && StartsBlock(next, "category"))
                || (canMoveWorkspaces && row.Kind != "category" && StartsBlock(next, "workspace"));
        }
        while (_rows.Count > snapshot.Rows.Length) _rows.RemoveAt(_rows.Count - 1);
        if (_dropTarget is { } preview && MoveAt(preview.Tile, preview.Move.After == true) != preview.Move)
            ClearDropTarget();
        if (snapshot.Reveal is { } reveal && _rows.FirstOrDefault(tile => tile.Row.Key == reveal) is { } target)
            _list.ScrollIntoView(target);
    }

    private static bool StartsBlock(BrowserRow? next, string kind) =>
        next is null || next.Kind == "category" || next.Kind == kind;

    private BrowserCommand? MoveAt(SidebarTile tile, bool after)
    {
        if (_dragSource is not { Row.CanReorder: true } source || !_rows.Contains(source)) return null;
        var kind = source.Row.Kind;
        if (kind == "workspace" && (tile.Row.Kind == "category" || tile.Row.Category != source.Row.Category))
            return null;

        var index = _rows.IndexOf(tile);
        if (index < 0 || (!after && tile.Row.Kind != kind)) return null;
        var boundary = after ? index + 1 : index;
        var next = boundary < _rows.Count ? _rows[boundary].Row : null;
        if (!StartsBlock(next, kind)) return null;

        // The flat list keeps each header and its visible descendants contiguous.
        var previous = boundary - 1;
        while (previous >= 0 && !StartsBlock(_rows[previous].Row, kind)) previous--;
        var preceding = previous >= 0 ? _rows[previous].Row : null;
        if (next?.Key == source.Row.Key || preceding?.Key == source.Row.Key) return null;
        var target = after ? preceding : next;
        if (target is not { CanReorder: true } || target.Kind != kind) return null;
        return new BrowserCommand("move", source.Row.Key, target.Key, After: after);
    }

    private void PreviewDrop(SidebarTile tile, BrowserCommand? move)
    {
        if (_dropTarget is { } current && current.Tile == tile && current.Move == move) return;
        ClearDropTarget();
        if (move is null) return;
        _insertionLine.Margin = new Thickness(_dragSource?.Row.Kind == "category" ? 8 : 12, 0, 8, 0);
        _insertionLine.VerticalAlignment = move.After == true ? VerticalAlignment.Bottom : VerticalAlignment.Top;
        tile.Children.Add(_insertionLine);
        _dropTarget = (tile, move);
    }

    private void ClearDropTarget()
    {
        if (_dropTarget is { } target) target.Tile.Children.Remove(_insertionLine);
        _dropTarget = null;
    }

    private void EndReorder()
    {
        _dragSource = null;
        ClearDropTarget();
    }

    private void UpdateDetails(BrowserDetails? details, bool themeChanged = false)
    {
        if (!themeChanged && _details.Content is not null && SameDetails(_shownDetails, details)) return;
        var offset = _shownDetails?.Key == details?.Key ? _detailScroll?.VerticalOffset ?? 0 : 0;
        _shownDetails = details;
        _detailScroll = null;
        if (details is null)
        {
            _details.Content = null;
            return;
        }

        var pane = new Grid();
        pane.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        pane.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var stack = new StackPanel { Margin = new Thickness(32, 28, 32, 24), Spacing = 12 };
        if (details.Status is { } status) stack.Children.Add(SecondaryText(status, 12));
        var heading = new TextBlock
        {
            FontSize = 27, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 0, 0, 10)
        };
        heading.Inlines.Add(new Run { Text = details.Title });
        if (details.Active)
            heading.Inlines.Add(new Run { Text = "  ●", FontSize = 11, Foreground = Brush(50, 192, 91) });
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        stack.Children.Add(heading);

        var fields = new StackPanel();
        foreach (var field in details.Fields)
        {
            if (fields.Children.Count > 0) fields.Children.Add(new Border { Height = 1, Background = Divider });
            var row = new Grid { Padding = new Thickness(15, 12, 15, 12), ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(72) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.Children.Add(SecondaryText(field.Title, 13));
            var values = new StackPanel { Spacing = 4 };
            foreach (var value in field.Values)
            {
                if (value.Target is { } target)
                {
                    var link = new HyperlinkButton
                    {
                        Content = new TextBlock { Text = value.Title, FontSize = 13, TextWrapping = TextWrapping.Wrap },
                        Padding = new Thickness(0), MinWidth = 0
                    };
                    link.Click += (_, _) => _core.Send(new BrowserCommand("jump", target));
                    if (value.Hint is { } hint) ToolTipService.SetToolTip(link, hint);
                    values.Children.Add(link);
                }
                else
                {
                    var text = new TextBlock { Text = value.Title, FontSize = 13, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
                    if (field.Monospace) text.FontFamily = new FontFamily("Cascadia Mono, Consolas");
                    values.Children.Add(text);
                }
            }
            Grid.SetColumn(values, 1);
            row.Children.Add(values);
            fields.Children.Add(row);
        }
        stack.Children.Add(new Border { BorderBrush = Divider, BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12), Child = fields });
        var scroll = new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
        _detailScroll = scroll;
        if (offset > 0) scroll.Loaded += (_, _) => scroll.ChangeView(null, offset, null, true);
        pane.Children.Add(scroll);
        if (details.Activity is not null || details.Actions is not null)
        {
            var footer = new Border
            {
                BorderBrush = Divider, BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(20, 12, 20, 12),
                Child = OperationFooter(details)
            };
            Grid.SetRow(footer, 1);
            pane.Children.Add(footer);
        }
        _details.Content = pane;
    }

    private static bool SameDetails(BrowserDetails? first, BrowserDetails? second)
    {
        if (first is null || second is null) return first is null && second is null;
        return (first with { Fields = second.Fields }) == second && first.Fields.Length == second.Fields.Length
            && first.Fields.Zip(second.Fields).All(pair => pair.First.Title == pair.Second.Title
                && pair.First.Monospace == pair.Second.Monospace && pair.First.Values.SequenceEqual(pair.Second.Values));
    }

    private void ShowLoading()
    {
        _emptySidebar.Visibility = Visibility.Visible;
        _emptySidebar.Children.Clear();
        _emptySidebar.Children.Add(new ProgressRing { IsActive = true, Width = 28, Height = 28, HorizontalAlignment = HorizontalAlignment.Center });
    }

    private void ShowEmpty(string text)
    {
        _emptySidebar.Visibility = Visibility.Visible;
        _emptySidebar.Children.Clear();
        _emptySidebar.Children.Add(SecondaryText(text, 13));
    }

    private void ShowFailure(string error)
    {
        _refresh.IsEnabled = true;
        if (_rows.Count > 0) { _warning.Text = error; return; }
        ShowEmpty("无法读取会话");
        _emptySidebar.Children.Add(new TextBlock { Text = error, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, MaxWidth = 245, Foreground = Secondary });
        var retry = new Button { Content = "重试", HorizontalAlignment = HorizontalAlignment.Center };
        retry.Click += (_, _) => Refresh();
        _emptySidebar.Children.Add(retry);
    }

    private MenuFlyout? ContextMenu(BrowserRow row)
    {
        if (_snapshot is not { } snapshot) return null;
        if (row.Kind == "workspace")
        {
            var menu = new MenuFlyout();
            menu.Opening += (_, _) =>
            {
                menu.Items.Clear();
                var move = new MenuFlyoutSubItem { Text = "移至分类" };
                foreach (var category in _snapshot?.Categories ?? snapshot.Categories)
                {
                    var item = new MenuFlyoutItem { Text = category.Name, IsEnabled = row.Category != category.Key };
                    if (row.Category == category.Key) item.Icon = new SymbolIcon(Symbol.Accept);
                    item.Click += (_, _) => _core.Send(new BrowserCommand("assign", row.Key, category.Key));
                    move.Items.Add(item);
                }
                move.Items.Add(new MenuFlyoutSeparator());
                var create = new MenuFlyoutItem { Text = "新建分类…" };
                create.Click += async (_, _) => await EditCategory(row, null);
                move.Items.Add(create);
                menu.Items.Add(move);
                AppendOperationMenu(menu, row);
            };
            return menu;
        }
        if (row.Kind == "session" && row.Actions is not null)
        {
            var menu = new MenuFlyout();
            AppendOperationMenu(menu, row);
            return menu;
        }
        if (row.Kind != "category" || row.Key == "category:standard") return null;
        var rename = new MenuFlyoutItem { Text = "重命名…" };
        rename.Click += async (_, _) => await EditCategory(row, row.Title);
        var categoryMenu = new MenuFlyout();
        categoryMenu.Items.Add(rename);
        return categoryMenu;
    }

    private async Task EditCategory(BrowserRow row, string? original)
    {
        var input = new TextBox { Text = original ?? string.Empty, PlaceholderText = "分类名称" };
        var validation = SecondaryText(string.Empty, 11);
        validation.MinHeight = 18;
        var content = new StackPanel { Spacing = 5 };
        content.Children.Add(input);
        content.Children.Add(validation);
        var dialog = new CompactContentDialog
        {
            XamlRoot = XamlRoot,
            Title = original is null ? "新建分类" : "重命名分类",
            Content = content,
            PrimaryButtonText = original is null ? "新建并移入" : "保存",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary
        };
        void Validate()
        {
            var name = input.Text.Trim();
            var duplicate = _snapshot?.Categories.Any(category => (original is null || category.Key != row.Key)
                && string.Equals(name, category.Name, StringComparison.CurrentCultureIgnoreCase)) ?? false;
            validation.Text = duplicate ? "已有同名分类" : string.Empty;
            dialog.IsPrimaryButtonEnabled = name.Length > 0 && !duplicate;
        }
        input.TextChanged += (_, _) => Validate();
        Validate();
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            _core.Send(new BrowserCommand(original is null ? "createCategory" : "renameCategory", row.Key, Name: input.Text));
    }

    private void ApplyTheme()
    {
        _dark = ActualTheme == ElementTheme.Dark;
        Background = Divider;
        _sidebarSurface.Background = _dark ? Brush(38, 38, 38) : Brush(245, 245, 245);
        _detailSurface.Background = _dark ? Brush(30, 30, 30) : Brush(253, 253, 253);
        _scope.Foreground = Secondary;
        _warning.Foreground = Secondary;
        _detailPrompt.Foreground = Secondary;
        _insertionLine.Background = Accent;
        _refresh.Background = _dark ? Brush(56, 56, 56) : Brush(231, 231, 231);
        _divider.UpdateTheme();
        foreach (var tile in _rows) tile.Draw();
        UpdateDetails(_snapshot?.Details, themeChanged: true);
    }

    private SolidColorBrush Secondary => _dark ? Brush(166, 166, 166) : Brush(107, 107, 107);
    private SolidColorBrush Divider => _dark ? Brush(69, 69, 69) : Brush(221, 221, 221);
    private SolidColorBrush Selected => _dark ? Brush(39, 61, 92) : Brush(220, 230, 250);
    private SolidColorBrush SelectionOutline => _dark
        ? new SolidColorBrush(Color.FromArgb(125, 96, 174, 255))
        : new SolidColorBrush(Color.FromArgb(95, 20, 101, 211));
    private SolidColorBrush ForkBackground => _dark ? Brush(49, 49, 49) : Brush(232, 232, 232);
    private SolidColorBrush Accent => _dark ? Brush(96, 174, 255) : Brush(20, 101, 211);
    private TextBlock SecondaryText(string text, double size) => new() { Text = text, FontSize = size, Foreground = Secondary, TextWrapping = TextWrapping.Wrap };
    private static SolidColorBrush Brush(byte r, byte g, byte b) => new(Color.FromArgb(255, r, g, b));
    private static FontIcon Glyph(string glyph, double size) => new() { Glyph = glyph, FontSize = size };
    private static Ellipse ActivityDot() => new() { Width = 7, Height = 7, Fill = Brush(50, 192, 91), VerticalAlignment = VerticalAlignment.Center };

    private sealed class SidebarDivider : Grid
    {
        private readonly BrowserView _view;
        private readonly Border _grip = new()
        {
            Width = 4, Height = 26, CornerRadius = new CornerRadius(2), Opacity = 0,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            IsHitTestVisible = false
        };
        private (uint Pointer, double StartX, double StartWidth)? _drag;
        private bool _hovered;

        public SidebarDivider(BrowserView view)
        {
            _view = view;
            Background = new SolidColorBrush(Colors.Transparent);
            Margin = new Thickness(-5, 0, -5, 0);
            ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
            AutomationProperties.SetName(this, "调整侧栏宽度");
            Children.Add(_grip);
            PointerEntered += (_, _) => { _hovered = true; UpdateGrip(); };
            PointerExited += (_, _) => { _hovered = false; UpdateGrip(); };
            PointerPressed += BeginDrag;
            PointerMoved += MoveDrag;
            PointerReleased += ReleaseDrag;
            PointerCanceled += EndDrag;
            PointerCaptureLost += EndDrag;
        }

        public void UpdateTheme() => _grip.Background = _view.Secondary;

        private void BeginDrag(object sender, PointerRoutedEventArgs args)
        {
            if (_drag is not null) return;
            var point = args.GetCurrentPoint(_view);
            if (point.PointerDeviceType == PointerDeviceType.Mouse && !point.Properties.IsLeftButtonPressed) return;
            if (!CapturePointer(args.Pointer)) return;
            _drag = (args.Pointer.PointerId, point.Position.X, _view._sidebarWidth.ActualWidth);
            UpdateGrip();
            args.Handled = true;
        }

        private void MoveDrag(object sender, PointerRoutedEventArgs args)
        {
            if (_drag is not { } drag || drag.Pointer != args.Pointer.PointerId) return;
            var position = args.GetCurrentPoint(_view).Position.X;
            _view.ResizeSidebar(drag.StartWidth + position - drag.StartX);
            args.Handled = true;
        }

        private void ReleaseDrag(object sender, PointerRoutedEventArgs args)
        {
            if (_drag?.Pointer != args.Pointer.PointerId) return;
            MoveDrag(sender, args);
            EndDrag(sender, args);
            ReleasePointerCapture(args.Pointer);
        }

        private void EndDrag(object sender, PointerRoutedEventArgs args)
        {
            if (_drag?.Pointer != args.Pointer.PointerId) return;
            _drag = null;
            UpdateGrip();
        }

        private void UpdateGrip() => _grip.Opacity = _hovered || _drag is not null ? 1 : 0;
    }

    private sealed class SidebarTile : Grid
    {
        private readonly BrowserView _view;
        private readonly StackPanel _body = new();
        public BrowserRow Row { get; private set; }

        public SidebarTile(BrowserView view, BrowserRow row)
        {
            _view = view;
            Row = row;
            Children.Add(_body);
            DragEnter += DragHover;
            DragOver += DragHover;
            DragLeave += (_, _) =>
            {
                if (_view._dropTarget?.Tile == this) _view.ClearDropTarget();
            };
            Drop += DropHere;
            Draw();
        }

        public void Update(BrowserRow row)
        {
            if ((Row with { Levels = row.Levels }) == row && Row.Levels.SequenceEqual(row.Levels)) return;
            Row = row;
            Draw();
        }

        public void Draw()
        {
            _body.Children.Clear();
            var content = new Grid { Padding = new Thickness(9, 0, 9, 0), ColumnSpacing = 4 };
            var inset = Row.Kind == "workspace" ? 10 : Row.Kind == "category" ? 0 : 10 + Row.Depth * 15;
            content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(inset) });
            content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
            content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            content.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            if (Row.Kind == "link")
            {
                var linkBackground = new Border
                {
                    Background = _view.ForkBackground, CornerRadius = new CornerRadius(6),
                    Margin = new Thickness(-5, 3, -4, 3), IsHitTestVisible = false
                };
                Grid.SetColumn(linkBackground, 2);
                Grid.SetColumnSpan(linkBackground, 2);
                content.Children.Add(linkBackground);
            }
            if (Row.Depth > 0 && Row.Kind is "session" or "missing" or "link")
            {
                var lines = new Canvas { IsHitTestVisible = false };
                foreach (var level in Row.Levels) AddLine(lines, 10 + level * 15, 0, 10 + level * 15, 36);
                var x = 10 + (Row.Depth - 1) * 15;
                AddLine(lines, x, 0, x, Row.NextSibling ? 36 : 18);
                AddLine(lines, x, 18, x + 13, 18);
                content.Children.Add(lines);
            }
            if (Row.HasChildren)
            {
                var arrow = new Button
                {
                    Content = Glyph(Row.IsExpanded ? "\uE70D" : "\uE76C", 10), Padding = new Thickness(0),
                    BorderThickness = new Thickness(0), Background = new SolidColorBrush(Colors.Transparent),
                    Width = 18, MinWidth = 0, Height = 24, MinHeight = 0, VerticalAlignment = VerticalAlignment.Center
                };
                AutomationProperties.SetName(arrow, (Row.IsExpanded ? "收起 " : "展开 ") + Row.Title);
                arrow.Click += (_, _) => _view.Toggle(Row);
                Grid.SetColumn(arrow, 1);
                content.Children.Add(arrow);
            }
            var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
            var title = new TextBlock
            {
                Text = Row.Title, FontSize = 13, TextTrimming = TextTrimming.CharacterEllipsis,
                FontWeight = Row.Kind is "category" or "workspace" ? FontWeights.SemiBold : FontWeights.Normal
            };
            if (Row.Kind == "category") title.Foreground = _view.Secondary;
            if (Row.Kind == "missing") title.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            labels.Children.Add(title);
            if (Row.Path is { } path)
            {
                var subtitle = _view.SecondaryText(path, 11);
                subtitle.TextWrapping = TextWrapping.NoWrap;
                subtitle.TextTrimming = TextTrimming.CharacterEllipsis;
                labels.Children.Add(subtitle);
                ToolTipService.SetToolTip(labels, path);
            }
            if (Row.Kind == "workspace" && Row.Status is { } availability) labels.Children.Add(_view.SecondaryText(availability, 11));
            Grid.SetColumn(labels, 2);
            content.Children.Add(labels);

            var trailing = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
            if (Row.Kind != "workspace" && Row.Status is { } status) trailing.Children.Add(_view.SecondaryText(status, 10));
            if (Row.Destination is { } destination && Row.DestinationKey is { } destinationKey)
            {
                var label = _view.SecondaryText(destination, 10);
                label.MaxWidth = 69;
                label.TextWrapping = TextWrapping.NoWrap;
                label.TextTrimming = TextTrimming.CharacterEllipsis;
                var target = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                target.Children.Add(label);
                target.Children.Add(new TextBlock { Text = "↗", FontSize = 10, Foreground = _view.Accent });
                var link = new HyperlinkButton { Content = target, Padding = new Thickness(0), MinWidth = 0, MinHeight = 0 };
                link.Click += (_, _) => _view._core.Send(new BrowserCommand("jump", destinationKey));
                ToolTipService.SetToolTip(link, destination);
                trailing.Children.Add(link);
            }
            if (Row.Active) trailing.Children.Add(ActivityDot());
            if (Row.CanReorder)
            {
                var grip = Glyph("\uE700", 12);
                grip.Foreground = _view.Secondary;
                grip.CanDrag = true;
                AutomationProperties.SetName(grip, "拖动以调整顺序");
                grip.DragStarting += (_, args) =>
                {
                    _view._dragSource = this;
                    args.Data.SetData(SidebarReorderFormat, "move");
                    args.Data.RequestedOperation = DataPackageOperation.Move;
                };
                grip.DropCompleted += (_, _) => _view.EndReorder();
                trailing.Children.Add(grip);
            }
            Grid.SetColumn(trailing, 3);
            content.Children.Add(trailing);

            var tile = new Border
            {
                Child = content, CornerRadius = new CornerRadius(9), MinHeight = Row.Kind == "workspace" ? 49 : 34,
                Background = Row.Selected ? _view.Selected : new SolidColorBrush(Colors.Transparent),
                BorderBrush = Row.Selected ? _view.SelectionOutline : null, BorderThickness = new Thickness(1),
                ContextFlyout = _view.ContextMenu(Row)
            };
            AutomationProperties.SetName(tile, Row.Active ? Row.Title + "，会话使用中" : Row.Title);
            if (Row.Separator) _body.Children.Add(new Border { Background = _view.Divider, Height = 1, Margin = new Thickness(12, 5, 8, 5) });
            _body.Children.Add(tile);
        }

        private void AddLine(Canvas canvas, double x, double y, double endX, double endY) => canvas.Children.Add(
            new Line { X1 = x, Y1 = y, X2 = endX, Y2 = endY, Stroke = _view.Divider, StrokeThickness = 1 });

        private BrowserCommand? MoveAtPointer(DragEventArgs args) => args.DataView.Contains(SidebarReorderFormat)
            ? _view.MoveAt(this, args.GetPosition(this).Y >= ActualHeight / 2) : null;

        private void DragHover(object sender, DragEventArgs args)
        {
            var move = MoveAtPointer(args);
            args.AcceptedOperation = move is null ? DataPackageOperation.None : DataPackageOperation.Move;
            _view.PreviewDrop(this, move);
            args.Handled = true;
        }

        private void DropHere(object sender, DragEventArgs args)
        {
            var move = MoveAtPointer(args);
            if (move is not null && _view._dropTarget is { } target && target.Tile == this && target.Move == move)
            {
                args.AcceptedOperation = DataPackageOperation.Move;
                _view._core.Send(move);
            }
            else args.AcceptedOperation = DataPackageOperation.None;
            _view.EndReorder();
            args.Handled = true;
        }
    }
}
