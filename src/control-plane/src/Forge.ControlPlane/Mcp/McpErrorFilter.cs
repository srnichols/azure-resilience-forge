using System.Text.Json;
using Forge.ControlPlane.Services;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp;

/// <summary>
/// Tells an agent why a tool call failed. The SDK answers every exception with "An error occurred invoking 'x'.",
/// which gives a model nothing to correct, so this filter turns a service's deliberate refusals into a tool error
/// whose text starts with a stable code (<c>NOT_FOUND</c>, <c>VALIDATION</c>, <c>CONFLICT</c>,
/// <c>BUSINESS_RULE</c>, <c>UNAVAILABLE</c>) followed by the service's own message, for example
/// <c>NOT_FOUND: Cell 'cell-x' not found.</c> (<see cref="ServiceErrors"/> decides which exceptions are deliberate).
/// </summary>
/// <remarks>
/// <para>
/// An exception that isn't a deliberate refusal passes through, and the SDK logs it as an error and answers with
/// its generic text, so internals never reach the agent. A refused authorization is a protocol error, not a tool
/// error, and also passes through.
/// </para>
/// <para>
/// A value that can't be bound to a tool's parameter (an unknown enum name, a number where text is expected) fails
/// before the tool runs, as a <see cref="JsonException"/>. It is reported as <c>VALIDATION</c> without the
/// exception's own text, which names internal types. The filter can't tell where a <see cref="JsonException"/>
/// came from, so it assumes binding: no tool or service behind one parses JSON today, and one that starts to
/// should wrap its parse failures (in an <see cref="InvalidDataException"/>, say) so they stay unexpected.
/// </para>
/// </remarks>
internal static partial class McpErrorFilter
{
    /// <summary>The filter to register with <c>AddCallToolFilter</c>.</summary>
    public static McpRequestFilter<CallToolRequestParams, CallToolResult> Create() => next => async (request, ct) =>
    {
        try
        {
            return await next(request, ct).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            var tool = request.Params?.Name ?? "unknown";
            var error = Describe(ex, tool);
            if (error is null)
            {
                throw;
            }

            var logger = request.Services?.GetService<ILoggerFactory>()?.CreateLogger("Forge.ControlPlane.Mcp.ToolErrors");
            if (logger is not null)
            {
                LogToolRefused(logger, tool, error.Value.Code, ex);
            }

            return Failure(error.Value);
        }
    };

    /// <summary>The failure to report for an exception, or <see langword="null"/> when it isn't one to report.</summary>
    internal static ServiceError? Describe(Exception exception, string tool) => exception switch
    {
        JsonException => new ServiceError(
            ServiceErrors.CodeOf(ServiceErrorKind.Validation),
            $"The arguments for '{tool}' don't match its input schema: one has the wrong type, or isn't one of the values the schema allows. Check each argument against the tool's input schema.",
            StatusCodes.Status400BadRequest,
            ServiceErrorKind.Validation),
        _ when ServiceErrors.IsRefusal(exception) => ServiceErrors.Describe(exception),
        _ => null,
    };

    private static CallToolResult Failure(ServiceError error) => new()
    {
        IsError = true,
        Content = [new TextContentBlock { Text = $"{error.Code}: {error.Message}" }],
    };

    // A refusal is the answer working as designed (a client error), so it is a warning, not an error.
    [LoggerMessage(Level = LogLevel.Warning, Message = "MCP tool {Tool} refused the call: {Code}")]
    private static partial void LogToolRefused(ILogger logger, string tool, string code, Exception exception);
}
