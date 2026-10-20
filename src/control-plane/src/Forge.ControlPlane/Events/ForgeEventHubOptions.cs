namespace Forge.ControlPlane.Events;

/// <summary>Tuning for <see cref="ForgeEventHub"/>. The defaults suit production.</summary>
public sealed class ForgeEventHubOptions
{
    /// <summary>
    /// How often each client is sent an application-level <c>{"type":"heartbeat"}</c> message and a
    /// WebSocket ping. Default: 30 seconds.
    /// </summary>
    public TimeSpan HeartbeatInterval { get; set; } = TimeSpan.FromSeconds(30);

    /// <summary>
    /// How long to wait for the pong that answers a ping before the connection is treated as dead
    /// and aborted. Default: 30 seconds.
    /// </summary>
    public TimeSpan KeepAliveTimeout { get; set; } = TimeSpan.FromSeconds(30);

    /// <summary>
    /// How long a closing connection may take to flush queued messages and complete the close
    /// handshake before it is aborted. Default: 5 seconds.
    /// </summary>
    public TimeSpan CloseTimeout { get; set; } = TimeSpan.FromSeconds(5);

    /// <summary>
    /// Messages that may wait to be sent to one client. A client that falls this far behind is
    /// disconnected, and can reconnect to replay the ring buffer. Must be at least
    /// <see cref="ForgeEventHub.RingBufferSize"/> so the late-join replay fits. Default: 512.
    /// </summary>
    public int ClientOutboxCapacity { get; set; } = 512;
}
