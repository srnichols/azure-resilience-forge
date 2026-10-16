using System.Diagnostics;
using System.Net.WebSockets;
using System.Text.Json;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Microsoft.AspNetCore.Http;
using Xunit;

namespace Forge.ControlPlane.Tests.Events;

/// <summary>
/// Verifies <see cref="ForgeEventHub"/> over a real in-memory WebSocket pair:
///   1. Messages from the client never drop the connection.
///   2. Heartbeats keep flowing (interval shortened for the test).
///   3. Concurrent broadcasts and heartbeats are all delivered — one send at a time per socket.
///   4. Late joiners replay the most recent events, in order, up to the ring-buffer size.
///   5. A client-initiated close completes the handshake and unregisters the client.
///   6. Server shutdown sends a close frame instead of dropping the connection.
///   7. A client that stops reading is disconnected without blocking broadcasts.
///   8. A failing in-process subscriber does not stop the others.
///   9. Non-WebSocket requests are rejected, and an outbox too small for the replay is refused.
/// </summary>
public sealed class ForgeEventHubTests
{
    private const string HeartbeatJson = """{"type":"heartbeat"}""";
    private static readonly TimeSpan TestTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan NoHeartbeat = TimeSpan.FromHours(1);

    [Fact]
    public async Task ClientMessages_DoNotDropTheConnection()
    {
        using var timeout = new CancellationTokenSource(TestTimeout);
        var hub = CreateHub(heartbeat: TimeSpan.FromMilliseconds(50));
        using var pair = WebSocketPair.Create();
        var serving = hub.HandleConnectionAsync(pair.Server, timeout.Token);

        await pair.Client.SendTextAsync("""{"labels":["portal"]}""", timeout.Token);
        await pair.Client.SendTextAsync("""{"labels":["agent"]}""", timeout.Token);

        Assert.Equal(HeartbeatJson, await pair.Client.ReceiveTextAsync(timeout.Token));
        Assert.Equal(HeartbeatJson, await pair.Client.ReceiveTextAsync(timeout.Token));

        await hub.BroadcastAsync(NewEvent(1));
        Assert.Equal("evt-0001", ExtractId(await ReceiveNonHeartbeatAsync(pair.Client, timeout.Token)));
        Assert.False(serving.IsCompleted);
        Assert.Equal(1, hub.ConnectionCount);
    }

    [Fact]
    public async Task ConcurrentBroadcastsAndHeartbeats_AreAllDelivered()
    {
        using var timeout = new CancellationTokenSource(TestTimeout);
        var hub = CreateHub(heartbeat: TimeSpan.FromMilliseconds(1));
        using var pair = WebSocketPair.Create();
        var serving = hub.HandleConnectionAsync(pair.Server, timeout.Token);
        const int eventCount = 200;

        await Task.WhenAll(Enumerable.Range(0, eventCount)
            .Select(i => Task.Run(() => hub.BroadcastAsync(NewEvent(i)), timeout.Token)));

        var outstanding = Enumerable.Range(0, eventCount).Select(i => $"evt-{i:D4}").ToHashSet();
        while (outstanding.Count > 0)
        {
            outstanding.Remove(ExtractId(await ReceiveNonHeartbeatAsync(pair.Client, timeout.Token)));
        }

        Assert.False(serving.IsCompleted);
        Assert.Equal(1, hub.ConnectionCount);
    }

    [Fact]
    public async Task LateJoiners_ReplayTheMostRecentEvents_InOrder()
    {
        using var timeout = new CancellationTokenSource(TestTimeout);
        var hub = CreateHub();
        for (var i = 0; i < ForgeEventHub.RingBufferSize + 50; i++)
        {
            await hub.BroadcastAsync(NewEvent(i));
        }

        using var pair = WebSocketPair.Create();
        _ = hub.HandleConnectionAsync(pair.Server, timeout.Token);

        var replayed = new List<string>();
        for (var i = 0; i < ForgeEventHub.RingBufferSize; i++)
        {
            replayed.Add(ExtractId(await ReceiveNonHeartbeatAsync(pair.Client, timeout.Token)));
        }

        Assert.Equal(Enumerable.Range(50, ForgeEventHub.RingBufferSize).Select(i => $"evt-{i:D4}"), replayed);
    }

    [Fact]
    public async Task ClientClose_CompletesTheHandshakeAndUnregistersTheClient()
    {
        using var timeout = new CancellationTokenSource(TestTimeout);
        var hub = CreateHub();
        using var pair = WebSocketPair.Create();
        var serving = hub.HandleConnectionAsync(pair.Server, timeout.Token);

        await pair.Client.CloseAsync(WebSocketCloseStatus.NormalClosure, "bye", timeout.Token);
        await serving.WaitAsync(timeout.Token);

        Assert.Equal(WebSocketState.Closed, pair.Client.State);
        Assert.Equal(0, hub.ConnectionCount);
        await hub.BroadcastAsync(NewEvent(1));
    }

    [Fact]
    public async Task ServerShutdown_SendsACloseFrame()
    {
        using var timeout = new CancellationTokenSource(TestTimeout);
        using var shutdown = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token);
        var hub = CreateHub();
        using var pair = WebSocketPair.Create();
        var serving = hub.HandleConnectionAsync(pair.Server, shutdown.Token);

        await shutdown.CancelAsync();

        Assert.Null(await pair.Client.ReceiveTextAsync(timeout.Token));
        await pair.Client.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "bye", timeout.Token);
        await serving.WaitAsync(timeout.Token);
        Assert.Equal(WebSocketState.Closed, pair.Client.State);
        Assert.Equal(0, hub.ConnectionCount);
    }

    [Fact]
    public async Task SlowClient_IsDisconnected_WithoutBlockingBroadcasts()
    {
        using var timeout = new CancellationTokenSource(TestTimeout);
        var hub = CreateHub(
            outboxCapacity: ForgeEventHub.RingBufferSize,
            closeTimeout: TimeSpan.FromMilliseconds(200));
        using var pair = WebSocketPair.Create();
        var serving = hub.HandleConnectionAsync(pair.Server, timeout.Token);
        var payload = new string('x', 1024);

        // The client never reads, so the 64 KB pipe fills, then the hub's outbox for this client.
        var stopwatch = Stopwatch.StartNew();
        for (var i = 0; i < 1000; i++)
        {
            await hub.BroadcastAsync(NewEvent(i, payload)).WaitAsync(timeout.Token);
        }

        stopwatch.Stop();

        await serving.WaitAsync(timeout.Token);
        Assert.Equal(0, hub.ConnectionCount);
        Assert.True(stopwatch.Elapsed < TimeSpan.FromSeconds(5), $"Broadcasting took {stopwatch.Elapsed}.");
    }

    [Fact]
    public async Task FailingInProcessSubscriber_DoesNotStopOtherSubscribers()
    {
        var hub = CreateHub();
        TaskEvent? received = null;
        hub.EventBroadcast += _ => throw new InvalidOperationException("Subscriber failure");
        hub.EventBroadcast += e => received = e;

        await hub.BroadcastAsync(NewEvent(7));

        Assert.Equal("evt-0007", received?.Id);
    }

    [Fact]
    public async Task AcceptAsync_RejectsRequestsThatAreNotWebSocketUpgrades()
    {
        var hub = CreateHub();
        var context = new DefaultHttpContext();

        await hub.AcceptAsync(context, CancellationToken.None);

        Assert.Equal(StatusCodes.Status400BadRequest, context.Response.StatusCode);
        Assert.Equal(0, hub.ConnectionCount);
    }

    [Fact]
    public void Constructor_RejectsAnOutboxSmallerThanTheReplay()
    {
        Assert.Throws<ArgumentOutOfRangeException>(
            () => CreateHub(outboxCapacity: ForgeEventHub.RingBufferSize - 1));
    }

    private static ForgeEventHub CreateHub(
        TimeSpan? heartbeat = null,
        int outboxCapacity = 512,
        TimeSpan? closeTimeout = null) =>
        TestEventHub.Create(new ForgeEventHubOptions
        {
            HeartbeatInterval = heartbeat ?? NoHeartbeat,
            CloseTimeout = closeTimeout ?? TimeSpan.FromSeconds(2),
            ClientOutboxCapacity = outboxCapacity,
        });

    private static TaskEvent NewEvent(int sequence, string? payload = null) => new()
    {
        Id = $"evt-{sequence:D4}",
        Type = "test-event",
        Source = "hub-tests",
        Payload = payload,
    };

    private static async Task<string> ReceiveNonHeartbeatAsync(WebSocket client, CancellationToken cancellationToken)
    {
        while (true)
        {
            var message = await client.ReceiveTextAsync(cancellationToken)
                ?? throw new InvalidOperationException("The hub closed the connection.");
            if (message != HeartbeatJson)
            {
                return message;
            }
        }
    }

    private static string ExtractId(string message)
    {
        using var document = JsonDocument.Parse(message);
        return document.RootElement.GetProperty("id").GetString()!;
    }
}
