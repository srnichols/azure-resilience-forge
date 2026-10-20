using System.Diagnostics;
using HotChocolate.Diagnostics;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Forge.ControlPlane;

/// <summary>
/// What the control plane exports to Azure Monitor beyond the distro's own HTTP, Azure SDK and
/// runtime instrumentation: the composite MCP workflow spans, and the traces and metrics that
/// ASP.NET Core 10 (Blazor circuits, navigation and events; sign-in and authorization),
/// Hot Chocolate and the MCP SDK publish. A source or meter that isn't registered here is dropped.
/// </summary>
public static class ForgeTelemetry
{
    /// <summary>Spans for the composite MCP workflows, one per run.</summary>
    public const string WorkflowSourceName = "Forge.ControlPlane.Mcp.Workflows";

    /// <summary>The MCP C# SDK's ActivitySource and Meter (named so while the MCP semantic conventions are experimental).</summary>
    public const string McpSdkName = "Experimental.ModelContextProtocol";

    /// <summary>The ActivitySource Hot Chocolate's instrumentation writes to.</summary>
    public const string GraphQLSourceName = "HotChocolate.Diagnostics";

    /// <summary>ASP.NET Core 10 activity sources: Blazor navigation, event handling and circuits.</summary>
    public static readonly IReadOnlyList<string> AspNetCoreSources =
    [
        "Microsoft.AspNetCore.Components",
        "Microsoft.AspNetCore.Components.Server.Circuits",
    ];

    /// <summary>
    /// ASP.NET Core 10 meters: Blazor navigation, events, rendering and circuits; authentication
    /// challenges and authorization results.
    /// </summary>
    public static readonly IReadOnlyList<string> AspNetCoreMeters =
    [
        "Microsoft.AspNetCore.Components",
        "Microsoft.AspNetCore.Components.Lifecycle",
        "Microsoft.AspNetCore.Components.Server.Circuits",
        "Microsoft.AspNetCore.Authentication",
        "Microsoft.AspNetCore.Authorization",
    ];

    /// <summary>The source every workflow span starts from.</summary>
    public static ActivitySource Workflows { get; } = new(WorkflowSourceName);

    /// <summary>Exports the Forge, ASP.NET Core, Hot Chocolate and MCP SDK traces and metrics.</summary>
    public static TBuilder AddForgeInstrumentation<TBuilder>(this TBuilder builder)
        where TBuilder : IOpenTelemetryBuilder
    {
        ArgumentNullException.ThrowIfNull(builder);
        builder
            .WithTracing(tracing => tracing
                .AddSource(WorkflowSourceName, McpSdkName)
                .AddSource([.. AspNetCoreSources])
                .AddHotChocolateInstrumentation())
            .WithMetrics(metrics => metrics
                .AddMeter(McpSdkName)
                .AddMeter([.. AspNetCoreMeters]));
        return builder;
    }

    /// <summary>
    /// Hot Chocolate spans per request (HTTP, parse, validate, compile, format, DataLoader batches),
    /// named after the operation. No per-field resolver spans: they would multiply the telemetry
    /// volume by the size of every selection set. Documents and variables stay out, as they can
    /// carry customer data.
    /// </summary>
    public static void ConfigureGraphQL(InstrumentationOptions options)
    {
        ArgumentNullException.ThrowIfNull(options);
        options.Scopes = ActivityScopes.Default & ~ActivityScopes.ResolveFieldValue;
        options.EnableResolveFieldValue = false;
        options.IncludeOperationNameInSpanName = true;
    }

    /// <summary>Marks a span failed, with the exception as a span event.</summary>
    public static void RecordFailure(this Activity? activity, Exception exception)
    {
        ArgumentNullException.ThrowIfNull(exception);
        activity?.SetStatus(ActivityStatusCode.Error, exception.GetType().Name);
        activity?.AddException(exception);
    }
}
