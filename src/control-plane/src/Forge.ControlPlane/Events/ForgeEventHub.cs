using System.Net.WebSockets;
using System.Text.Json;
using System.Threading.Channels;
using Forge.ControlPlane.Models;
using Microsoft.Extensions.Options;

namespace Forge.ControlPlane.Events;

/// <summary>
/// WebSocket event hub with a ring buffer for late-join replay and a heartbeat for liveness.
/// Broadcasts <see cref="TaskEvent"/>s to connected clients and to in-process subscribers.
/// </summary>
/// <remarks>
/// Each client has a bounded outbox drained by one send loop, so broadcasts and heartbeats only
/// enqueue: they never wait on a slow client, and a socket never has more than one send in flight.
/// A client that falls a full outbox behind is disconnected and can reconnect to replay the ring
/// buffer. Inbound messages are read and discarded so they cannot stall the connection.
/// </remarks>
public sealed partial class ForgeEventHub
{
    /// <summary>Number of recent events replayed to a client when it connects.</summary>
    public const int RingBufferSize = 200;

    private const int ReceiveBufferSize = 4 * 1024;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = false,
    };

    private static readonly ReadOnlyMemory<byte> HeartbeatMessage = """{"type":"heartbeat"}"""u8.ToArray();

    private readonly ForgeEventHubOptions _options;
    private readonly ILogger<ForgeEventHub> _logger;
    private readonly Queue<ReadOnlyMemory<byte>> _ringBuffer = new();
    private readonly Dictionary<Guid, Client> _clients = [];
    private readonly Lock _lock = new();
    private readonly TimeProvider _time;

    public ForgeEventHub(IOptions<ForgeEventHubOptions> options, ILogger<ForgeEventHub> logger, TimeProvider timeProvider)
    {
        ArgumentNullException.ThrowIfNull(options);
        ArgumentNullException.ThrowIfNull(logger);
        ArgumentNullException.ThrowIfNull(timeProvider);
        _options = options.Value;
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(_options.HeartbeatInterval, TimeSpan.Zero);
        ArgumentOutOfRangeException.ThrowIfLessThan(_options.ClientOutboxCapacity, RingBufferSize);
        _logger = logger;
        _time = timeProvider;
    }

    /// <summary>
    /// Raised in-process for every broadcast event, after it is buffered.
    /// Blazor Server components (e.g. the pipeline view) subscribe here to
    /// render live activity without opening a WebSocket back to the same host.
    /// A handler that throws is logged and skipped, so one bad subscriber
    /// cannot break the broadcast fan-out.
    /// </summary>
    public event Action<TaskEvent>? EventBroadcast;

    /// <summary>Number of connected WebSocket clients.</summary>
    public int ConnectionCount
    {
        get
        {
            lock (_lock)
            {
                return _clients.Count;
            }
        }
    }

    /// <summary>
    /// Buffer an event for late joiners, queue it for every connected client, and notify
    /// in-process subscribers. Never waits on a client.
    /// </summary>
    public Task BroadcastAsync(TaskEvent evt)
    {
        ArgumentNullException.ThrowIfNull(evt);
        ReadOnlyMemory<byte> message = JsonSerializer.SerializeToUtf8Bytes(evt, JsonOptions);

        List<Guid>? overflowed = null;
        lock (_lock)
        {
            _ringBuffer.Enqueue(message);
            if (_ringBuffer.Count > RingBufferSize)
            {
                _ringBuffer.Dequeue();
            }

            foreach (var client in _clients.Values)
            {
                if (!client.TryEnqueue(message))
                {
                    (overflowed ??= []).Add(client.Id);
                }
            }
        }

        if (overflowed is not null)
        {
            foreach (var clientId in overflowed)
            {
                LogClientTooSlow(clientId, _options.ClientOutboxCapacity);
            }
        }

        RaiseInProcess(evt);
        return Task.CompletedTask;
    }

    /// <summary>
    /// Accept a WebSocket request and stream events to it until either side closes or
    /// <paramref name="stopping"/> fires. Requests that are not WebSocket upgrades get 400.
    /// </summary>
    public async Task AcceptAsync(HttpContext context, CancellationToken stopping)
    {
        ArgumentNullException.ThrowIfNull(context);
        if (!context.WebSockets.IsWebSocketRequest)
        {
            context.Response.StatusCode = StatusCodes.Status400BadRequest;
            return;
        }

        // Protocol-level pings detect peers that vanished without closing; the application
        // heartbeat below tells clients the server is alive.
        using var socket = await context.WebSockets.AcceptWebSocketAsync(new WebSocketAcceptContext
        {
            KeepAliveInterval = _options.HeartbeatInterval,
            KeepAliveTimeout = _options.KeepAliveTimeout,
        });
        using var connectionEnded = CancellationTokenSource.CreateLinkedTokenSource(context.RequestAborted, stopping);
        await HandleConnectionAsync(socket, connectionEnded.Token);
    }

    /// <summary>
    /// Serve an accepted WebSocket: replay the ring buffer, then stream events and heartbeats until
    /// the client closes, the connection fails, or <paramref name="cancellationToken"/> fires, which
    /// closes the connection gracefully.
    /// </summary>
    public async Task HandleConnectionAsync(WebSocket socket, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(socket);

        var client = new Client(_options.ClientOutboxCapacity);
        using var heartbeatTimer = new PeriodicTimer(_options.HeartbeatInterval, _time);
        Register(client);
        LogClientConnected(client.Id);
        try
        {
            await using var stopRegistration = cancellationToken.Register(
                static state => ((Client)state!).RequestClose(), client);

            var sending = SendLoopAsync(socket, client);
            var heartbeat = HeartbeatLoopAsync(heartbeatTimer, client);
            var receiving = ReceiveLoopAsync(socket, client.Id);

            await Task.WhenAny(sending, receiving, client.CloseRequested);

            Unregister(client);
            client.RequestClose();
            heartbeatTimer.Dispose();
            await CloseAsync(socket, sending, receiving, client.Id);
            await Task.WhenAll(sending, heartbeat, receiving);
        }
        finally
        {
            Unregister(client);
            LogClientDisconnected(client.Id, socket.State);
        }
    }

    private void Register(Client client)
    {
        lock (_lock)
        {
            // Replay and registration share the lock with BroadcastAsync, so every event reaches
            // the client exactly once: either in the replay or through the fan-out.
            foreach (var message in _ringBuffer)
            {
                client.TryEnqueue(message);
            }

            _clients.Add(client.Id, client);
        }
    }

    private void Unregister(Client client)
    {
        lock (_lock)
        {
            _clients.Remove(client.Id);
        }
    }

    private async Task SendLoopAsync(WebSocket socket, Client client)
    {
        try
        {
            await foreach (var message in client.Outbox.ReadAllAsync())
            {
                await socket.SendAsync(message, WebSocketMessageType.Text, endOfMessage: true, CancellationToken.None);
            }
        }
        catch (Exception ex) when (ex is WebSocketException or OperationCanceledException or ObjectDisposedException)
        {
            LogTransportStopped(client.Id, "send", ex);
        }
    }

    private async Task ReceiveLoopAsync(WebSocket socket, Guid clientId)
    {
        var buffer = new byte[ReceiveBufferSize];
        try
        {
            while (true)
            {
                var result = await socket.ReceiveAsync(buffer.AsMemory(), CancellationToken.None);
                if (result.MessageType == WebSocketMessageType.Close)
                {
                    return;
                }

                // Inbound messages (such as client labels) are not used yet; they are discarded.
            }
        }
        catch (Exception ex) when (ex is WebSocketException or OperationCanceledException or ObjectDisposedException)
        {
            LogTransportStopped(clientId, "receive", ex);
        }
    }

    private async Task HeartbeatLoopAsync(PeriodicTimer timer, Client client)
    {
        // Disposing the timer ends the loop: WaitForNextTickAsync then returns false.
        while (await timer.WaitForNextTickAsync())
        {
            if (!client.TryEnqueue(HeartbeatMessage))
            {
                LogClientTooSlow(client.Id, _options.ClientOutboxCapacity);
                return;
            }
        }
    }

    /// <summary>Flush queued messages and complete the close handshake, aborting if the peer stalls.</summary>
    private async Task CloseAsync(WebSocket socket, Task sending, Task receiving, Guid clientId)
    {
        await sending.WaitAsync(_options.CloseTimeout).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        if (sending.IsCompleted && socket.State is WebSocketState.Open or WebSocketState.CloseReceived)
        {
            try
            {
                using var timeout = new CancellationTokenSource(_options.CloseTimeout);
                await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "Server closing", timeout.Token);
            }
            catch (Exception ex) when (ex is WebSocketException or OperationCanceledException)
            {
                LogTransportStopped(clientId, "close", ex);
            }
        }

        await receiving.WaitAsync(_options.CloseTimeout).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        if (!sending.IsCompleted || !receiving.IsCompleted)
        {
            socket.Abort();
        }
    }

    private void RaiseInProcess(TaskEvent evt)
    {
        var handlers = EventBroadcast;
        if (handlers is null)
        {
            return;
        }

        foreach (var handler in handlers.GetInvocationList().Cast<Action<TaskEvent>>())
        {
            try
            {
                handler(evt);
            }
            catch (Exception ex)
            {
                LogSubscriberFailed(evt.Type, ex);
            }
        }
    }

    [LoggerMessage(Level = LogLevel.Debug, Message = "Event hub client {ClientId} connected")]
    private partial void LogClientConnected(Guid clientId);

    [LoggerMessage(Level = LogLevel.Debug, Message = "Event hub client {ClientId} disconnected (socket {State})")]
    private partial void LogClientDisconnected(Guid clientId, WebSocketState state);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Event hub client {ClientId} fell {Capacity} messages behind and was disconnected")]
    private partial void LogClientTooSlow(Guid clientId, int capacity);

    [LoggerMessage(Level = LogLevel.Debug, Message = "Event hub client {ClientId}: {Operation} stopped")]
    private partial void LogTransportStopped(Guid clientId, string operation, Exception exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "In-process event subscriber failed handling {EventType}")]
    private partial void LogSubscriberFailed(string eventType, Exception exception);

    /// <summary>One connected client: its outbox and a signal that the connection should close.</summary>
    private sealed class Client(int outboxCapacity)
    {
        private readonly Channel<ReadOnlyMemory<byte>> _outbox = Channel.CreateBounded<ReadOnlyMemory<byte>>(
            new BoundedChannelOptions(outboxCapacity) { SingleReader = true, FullMode = BoundedChannelFullMode.Wait });

        private readonly TaskCompletionSource _closeRequested = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public Guid Id { get; } = Guid.NewGuid();

        public ChannelReader<ReadOnlyMemory<byte>> Outbox => _outbox.Reader;

        public Task CloseRequested => _closeRequested.Task;

        /// <summary>Queues a message; returns <c>false</c> only when the outbox overflowed.</summary>
        public bool TryEnqueue(ReadOnlyMemory<byte> message)
        {
            if (_outbox.Writer.TryWrite(message))
            {
                return true;
            }

            // Full (the client is too slow) or already completed (the connection is closing).
            var overflowed = _outbox.Writer.TryComplete();
            _closeRequested.TrySetResult();
            return !overflowed;
        }

        public void RequestClose()
        {
            _outbox.Writer.TryComplete();
            _closeRequested.TrySetResult();
        }
    }
}
