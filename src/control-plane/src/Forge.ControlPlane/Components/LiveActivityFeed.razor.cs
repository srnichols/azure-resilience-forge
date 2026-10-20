using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Components;

namespace Forge.ControlPlane.Components;

/// <summary>
/// Streaming list of recent agent audit entries. Once the component is interactive it polls
/// <see cref="IAgentCatalogService"/> on a <see cref="PeriodicTimer"/>, merging new entries on the
/// renderer's context, and it stops polling when disposed.
/// </summary>
public sealed partial class LiveActivityFeed : IDisposable
{
    private readonly CancellationTokenSource _disposed = new();
    private PeriodicTimer? _pollTimer;
    private List<AgentAuditEntry> _entries = [];
    private bool _polling = true;
    private DateTimeOffset _lastFetch = DateTimeOffset.MinValue;

    [Parameter]
    public int MaxItems { get; set; } = 25;

    [Parameter]
    public int PollIntervalSeconds { get; set; } = 10;

    [Inject]
    private IAgentCatalogService AgentCatalog { get; set; } = default!;

    [Inject]
    private ILogger<LiveActivityFeed> Logger { get; set; } = default!;

    [Inject]
    private TimeProvider Time { get; set; } = default!;

    protected override async Task OnInitializedAsync()
    {
        var entries = await AgentCatalog.GetRecentAuditAsync(limit: MaxItems, ct: _disposed.Token);
        _entries = entries.OrderByDescending(e => e.Timestamp).ToList();
        if (_entries.Count > 0)
        {
            _lastFetch = _entries[0].Timestamp;
        }
    }

    protected override void OnAfterRender(bool firstRender)
    {
        // Only interactive renders get here; a prerendered instance is discarded without polling.
        if (firstRender && !_disposed.IsCancellationRequested)
        {
            _pollTimer = new PeriodicTimer(TimeSpan.FromSeconds(Math.Max(1, PollIntervalSeconds)), Time);
            _ = PollAsync(_pollTimer);
        }
    }

    public void Dispose()
    {
        // Cancelled but not disposed: an in-flight poll may still read the token, and a source
        // without a timer holds nothing that needs releasing.
        _disposed.Cancel();

        // Ends the polling loop: WaitForNextTickAsync returns false once the timer is disposed.
        _pollTimer?.Dispose();
    }

    private async Task PollAsync(PeriodicTimer timer)
    {
        // A tick can already be due when the component is disposed: don't start a poll after that.
        while (await timer.WaitForNextTickAsync() && !_disposed.IsCancellationRequested)
        {
            if (_polling)
            {
                await PollOnceAsync();
            }
        }
    }

    private async Task PollOnceAsync()
    {
        try
        {
            var entries = await AgentCatalog.GetRecentAuditAsync(limit: MaxItems, ct: _disposed.Token);
            await InvokeAsync(() =>
            {
                if (!_disposed.IsCancellationRequested && MergeNewEntries(entries))
                {
                    StateHasChanged();
                }
            });
        }
        catch (OperationCanceledException) when (_disposed.IsCancellationRequested)
        {
            LogPollingStopped(Logger);
        }
        catch (Exception ex)
        {
            LogPollFailed(Logger, PollIntervalSeconds, ex);
        }
    }

    private bool MergeNewEntries(IEnumerable<AgentAuditEntry> entries)
    {
        var newEntries = entries
            .Where(e => e.Timestamp > _lastFetch)
            .OrderByDescending(e => e.Timestamp)
            .ToList();
        if (newEntries.Count == 0)
        {
            return false;
        }

        _entries.InsertRange(0, newEntries);
        if (_entries.Count > MaxItems)
        {
            _entries.RemoveRange(MaxItems, _entries.Count - MaxItems);
        }

        _lastFetch = _entries[0].Timestamp;
        return true;
    }

    private void TogglePolling() => _polling = !_polling;

    [LoggerMessage(Level = LogLevel.Warning, Message = "Live activity poll failed; retrying in {IntervalSeconds}s")]
    private static partial void LogPollFailed(ILogger logger, int intervalSeconds, Exception exception);

    [LoggerMessage(Level = LogLevel.Debug, Message = "Live activity polling stopped: the feed was disposed mid-poll")]
    private static partial void LogPollingStopped(ILogger logger);
}
