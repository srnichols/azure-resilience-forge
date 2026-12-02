using System.ComponentModel;
using ModelContextProtocol;

namespace Forge.ControlPlane.Mcp;

/// <summary>
/// MCP server configuration for the Forge Control Plane.
/// Streamable HTTP transport (stateless) on /mcp. Tool discovery is automatic via
/// [McpServerTool] attributes on static methods in Mcp/Tools/* and Mcp/Workflows/*.
///
/// Registration in Program.cs:
///   builder.Services.AddMcpServer()
///       .WithHttpTransport()
///       .AddAuthorizationFilters()
///       .WithForgeTools();
///   app.MapMcp("/mcp").RequireAuthorization(ForgeAuthentication.ApiPolicy);
///
/// Authentication (ForgeAuthentication):
///   - Real deployments: Entra ID bearer tokens; a 401 carries RFC 9728 protected resource
///     metadata at /.well-known/oauth-protected-resource/mcp so MCP clients can find Entra ID.
///   - Demo mode: every request is signed in as the demo operator.
///
/// Authorization: every tool class requires operator or platform.admin, and every tool
/// that changes state also requires platform.admin. Tools the caller may not use are left out of
/// tools/list and refused by tools/call. Each tool's annotations say whether it is read-only,
/// destructive or idempotent, so agent hosts can decide when to ask for confirmation.
/// </summary>
public static class ForgeMcpServer
{
    /// <summary>
    /// Registers all MCP tool classes with the MCP server builder.
    /// Call from Program.cs after <c>builder.Services.AddMcpServer().WithHttpTransport()</c>.
    /// </summary>
    public static IMcpServerBuilder WithForgeTools(this IMcpServerBuilder mcpBuilder)
    {
        return mcpBuilder
            // Failures reach the agent with a code and the service's own message instead of "An error occurred", and
            // an argument of absurd size is refused up front (the guard sits inside the error filter, so its refusal
            // is reported like any other).
            .WithRequestFilters(filters => filters
                .AddCallToolFilter(McpErrorFilter.Create())
                .AddCallToolFilter(McpArgumentGuard.Create()))
            .WithTools<Tools.CellTools>()
            .WithTools<Tools.CustomerTools>()
            .WithTools<Tools.DrTools>()
            .WithTools<Tools.PluginTools>()
            .WithTools<Tools.InfraTools>()
            .WithTools<Tools.ManifestTools>()
            .WithTools<Tools.RecoveryTools>()
            .WithTools<Tools.PlatformTools>()
            .WithTools<Tools.CatalogTools>()
            .WithTools<Tools.ForensicsTools>()
            .WithTools<Tools.ScanTools>()
            .WithTools<Tools.StageTools>()
            .WithTools<Tools.ProtectionTools>()
            .WithTools<Tools.ScenarioTools>()
            // Composite agent workflows
            .WithTools<Workflows.FullOnboardingWorkflow>()
            .WithTools<Workflows.DrValidationDrillWorkflow>()
            .WithTools<Workflows.IncidentResponseWorkflow>()
            .WithTools<Workflows.HealthAuditWorkflow>()
            .WithTools<Workflows.DriftRemediationWorkflow>()
            .WithTools<Workflows.PluginRolloutWorkflow>();
    }
}
