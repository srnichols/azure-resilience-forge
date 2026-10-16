using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Logging.Abstractions;
using ModelContextProtocol.Client;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>Connects the MCP SDK's own client to a test host's <c>/mcp</c> endpoint.</summary>
internal static class McpTestClient
{
    /// <param name="factory">The host to connect to.</param>
    /// <param name="token">A bearer token, or null for a host that signs callers in itself (demo mode).</param>
    public static async Task<McpClient> ConnectAsync(WebApplicationFactory<Program> factory, string? token)
    {
        var http = factory.CreateClient();
        var options = new HttpClientTransportOptions
        {
            Endpoint = new Uri(http.BaseAddress!, "mcp"),
            TransportMode = HttpTransportMode.StreamableHttp,
        };
        if (token is not null)
        {
            options.AdditionalHeaders = new Dictionary<string, string> { ["Authorization"] = $"Bearer {token}" };
        }

        // A cold test host on a busy machine can miss the SDK's 5-second server/discover probe, and
        // TestServer reports the probe's cancellation as a 499 response rather than a timeout, so the
        // client can't fall back and the connect fails. The app supports server/discover: rely on the
        // 60-second connect budget instead.
        var clientOptions = new McpClientOptions { DiscoverProbeTimeout = Timeout.InfiniteTimeSpan };
        var transport = new HttpClientTransport(options, http, NullLoggerFactory.Instance, ownsHttpClient: true);
        return await McpClient.CreateAsync(transport, clientOptions, cancellationToken: TestContext.Current.CancellationToken);
    }
}
