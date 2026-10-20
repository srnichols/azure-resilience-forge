using Microsoft.AspNetCore.Components.Authorization;

namespace Forge.ControlPlane;

/// <summary>
/// Entra ID app roles the control plane authorizes against (ADR-018): mutations need
/// <see cref="PlatformAdmin"/>; reading needs any role in <see cref="ReadAccess"/>.
/// </summary>
public static class ForgeRoles
{
    /// <summary>Full control: every mutation, admin pages and state-changing MCP tools.</summary>
    public const string PlatformAdmin = "platform.admin";

    /// <summary>Day-to-day operations: read access, including the read-only MCP tools.</summary>
    public const string Operator = "operator";

    /// <summary>
    /// Pipelines and other unattended callers (an application-only app role): the same read access
    /// as <see cref="Operator"/>, and never a mutation.
    /// </summary>
    public const string Automation = "Forge.Automation";

    /// <summary>Every role that may read, as an <c>[Authorize(Roles = ...)]</c> list.</summary>
    public const string ReadAccess = Operator + "," + PlatformAdmin + "," + Automation;

    /// <summary>
    /// Whether the signed-in user may make changes. Components use it to guard a write in code as well as
    /// hiding its button, so the rule holds however the handler is reached.
    /// </summary>
    /// <param name="authenticationState">The cascading authentication state; null when there is none.</param>
    public static async Task<bool> CanChangeAsync(Task<AuthenticationState>? authenticationState) =>
        authenticationState is not null && (await authenticationState).User.IsInRole(PlatformAdmin);
}
