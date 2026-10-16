using System.Buffers;
using System.IO.Pipelines;
using System.Net.WebSockets;
using System.Text;

namespace Forge.ControlPlane.Tests.Events;

/// <summary>
/// A connected server/client <see cref="WebSocket"/> pair over in-memory pipes. Both ends are the
/// framework's real WebSocket implementation, and each direction applies back-pressure once 64 KB
/// is unread, like a TCP connection with a stalled reader.
/// </summary>
internal sealed class WebSocketPair : IDisposable
{
    private WebSocketPair(WebSocket server, WebSocket client)
    {
        Server = server;
        Client = client;
    }

    public WebSocket Server { get; }

    public WebSocket Client { get; }

    public static WebSocketPair Create()
    {
        var clientToServer = new Pipe();
        var serverToClient = new Pipe();
        var server = WebSocket.CreateFromStream(
            new DuplexPipeStream(clientToServer.Reader, serverToClient.Writer),
            new WebSocketCreationOptions { IsServer = true });
        var client = WebSocket.CreateFromStream(
            new DuplexPipeStream(serverToClient.Reader, clientToServer.Writer),
            new WebSocketCreationOptions { IsServer = false });
        return new WebSocketPair(server, client);
    }

    public void Dispose()
    {
        Client.Dispose();
        Server.Dispose();
    }

    private sealed class DuplexPipeStream(PipeReader input, PipeWriter output) : Stream
    {
        // Cancelled on dispose so a write blocked by back-pressure fails the way Kestrel fails it when a
        // connection is aborted. Not disposed itself: a write racing with dispose may still read its token.
        private readonly CancellationTokenSource _aborted = new();

        public override bool CanRead => true;

        public override bool CanSeek => false;

        public override bool CanWrite => true;

        public override long Length => throw new NotSupportedException();

        public override long Position
        {
            get => throw new NotSupportedException();
            set => throw new NotSupportedException();
        }

        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            var result = await input.ReadAsync(cancellationToken);
            var data = result.Buffer;
            if (data.IsEmpty)
            {
                // Writer completed (peer closed) or the read was cancelled on dispose: end of stream.
                input.AdvanceTo(data.End);
                return 0;
            }

            var count = (int)Math.Min(data.Length, buffer.Length);
            data.Slice(0, count).CopyTo(buffer.Span);
            input.AdvanceTo(data.GetPosition(count));
            return count;
        }

        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

        public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default)
        {
            using var writeCancelled = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, _aborted.Token);
            await output.WriteAsync(buffer, writeCancelled.Token);
        }

        public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

        public override Task FlushAsync(CancellationToken cancellationToken) =>
            output.FlushAsync(cancellationToken).AsTask();

        public override void Flush()
        {
            // Writes flush as they go; there is never buffered data to push.
        }

        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

        public override void SetLength(long value) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                // Fail any blocked write, signal end-of-stream to the peer, and release a pending read.
                // The reader is not completed here because an in-flight read may still advance it.
                _aborted.Cancel();
                output.Complete();
                input.CancelPendingRead();
            }

            base.Dispose(disposing);
        }
    }
}

/// <summary>Client-side helpers for reading whole messages in tests.</summary>
internal static class WebSocketTestExtensions
{
    /// <summary>Receives the next complete text message, or <c>null</c> when the peer sends a close frame.</summary>
    public static async Task<string?> ReceiveTextAsync(this WebSocket socket, CancellationToken cancellationToken)
    {
        var message = new ArrayBufferWriter<byte>();
        while (true)
        {
            var result = await socket.ReceiveAsync(message.GetMemory(4096), cancellationToken);
            if (result.MessageType == WebSocketMessageType.Close)
            {
                return null;
            }

            message.Advance(result.Count);
            if (result.EndOfMessage)
            {
                return Encoding.UTF8.GetString(message.WrittenSpan);
            }
        }
    }

    public static Task SendTextAsync(this WebSocket socket, string text, CancellationToken cancellationToken) =>
        socket.SendAsync(Encoding.UTF8.GetBytes(text), WebSocketMessageType.Text, endOfMessage: true, cancellationToken);
}
