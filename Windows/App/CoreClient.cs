using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Dispatching;

namespace CodexSessionManager.Windows;

internal record BrowserCommand(string Kind, string? Key = null, string? Target = null, string? Name = null, bool? After = null);
internal record BrowserCategory(string Key, string Name, bool IsStandard);
internal record BrowserValue(string Title, string? Target, string? Hint);
internal record BrowserField(string Title, BrowserValue[] Values, bool Monospace);
internal record BrowserActions(string? MigrationDisabled, string? DeletionDisabled);
internal record BrowserOperationEntry(string Title, string? Subtitle);
internal record BrowserOperation(
    string Token, string Phase, string Title, string? Message, string? Path, bool Workspace, BrowserOperationEntry[] Entries);
internal record BrowserDetails(string Key, string Title, string? Status, string? Activity, bool Active, BrowserField[] Fields,
    BrowserActions? Actions);
internal record BrowserRow(
    string Key, string Kind, string Title, string? Path, string? Status, string? Destination, string? DestinationKey,
    string Category, int Depth, int[] Levels, bool NextSibling, bool HasChildren, bool IsExpanded,
    bool Separator, bool Active, bool Selected, bool CanReorder, BrowserActions? Actions);
internal record BrowserSnapshot(
    bool Demo, bool Loading, string? Error, string? Warning, BrowserRow[] Rows,
    BrowserCategory[] Categories, BrowserDetails? Details, string? Reveal, BrowserOperation? Operation);

internal sealed class CoreClient : IDisposable
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly DispatcherQueue _dispatcher;
    private Process? _process;
    private bool _closing;

    public event Action<BrowserSnapshot>? Snapshot;
    public event Action<string>? Failed;

    public CoreClient(DispatcherQueue dispatcher) => _dispatcher = dispatcher;

    public void Open(bool demo)
    {
        if (_process is { HasExited: false }) return;
        _process?.Dispose();
        _process = null;
        try
        {
            var root = AppContext.BaseDirectory;
            var settings = new ProcessStartInfo(Path.Combine(root, "SessionCoreHost.exe"))
            {
                WorkingDirectory = root,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardInputEncoding = new UTF8Encoding(false),
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            settings.ArgumentList.Add("--data");
            settings.ArgumentList.Add(Path.Combine(root, "Data"));
            if (demo) settings.ArgumentList.Add("--demo");
            _process = Process.Start(settings) ?? throw new InvalidOperationException();
            _ = ReadSnapshots(_process);
            _process.BeginErrorReadLine();
        }
        catch (Exception error) when (error is IOException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            Failed?.Invoke("无法启动会话读取进程");
        }
    }

    public void Send(BrowserCommand command)
    {
        if (_process is not { HasExited: false }) return;
        try
        {
            _process.StandardInput.WriteLine(JsonSerializer.Serialize(command, Json));
            _process.StandardInput.Flush();
        }
        catch (IOException) when (_closing) { }
        catch (IOException) { Failed?.Invoke("会话读取连接已关闭"); }
        catch (InvalidOperationException) when (_closing) { }
    }

    public void Dispose()
    {
        _closing = true;
        if (_process is not { } process) return;
        try
        {
            if (!process.HasExited)
            {
                Send(new BrowserCommand("quit"));
                process.StandardInput.Close();
                if (!process.WaitForExit(1500)) process.Kill(entireProcessTree: true);
            }
        }
        catch (InvalidOperationException) { }
        catch (System.ComponentModel.Win32Exception) { }
        finally { process.Dispose(); _process = null; }
    }

    private async Task ReadSnapshots(Process process)
    {
        try
        {
            while (await process.StandardOutput.ReadLineAsync().ConfigureAwait(false) is { } line)
            {
                if (JsonSerializer.Deserialize<BrowserSnapshot>(line, Json) is { } snapshot)
                    _dispatcher.TryEnqueue(() => { if (!_closing && _process == process) Snapshot?.Invoke(snapshot); });
            }
        }
        catch (Exception error) when (error is IOException or JsonException or InvalidOperationException) { }
        finally
        {
            _dispatcher.TryEnqueue(() =>
            {
                if (!_closing && _process == process) Failed?.Invoke("会话读取连接已关闭");
            });
        }
    }
}
