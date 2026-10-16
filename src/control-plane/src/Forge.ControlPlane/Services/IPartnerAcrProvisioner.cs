using System.Text.RegularExpressions;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Provisions per-partner Azure Container Registry scope maps. Each partner
/// receives a least-privilege scope map named <c>partner-{partnerId}</c> with
/// content + metadata permissions restricted to the
/// <c>repositories/partner/{partnerId}/*</c> prefix.
///
/// Real deployments with a partner registry configured (<c>PartnerAcr:RegistryName</c>,
/// <c>PartnerAcr:SubscriptionId</c> and <c>PartnerAcr:ResourceGroupName</c>; the Bicep sets them only
/// for a Premium registry, which scope maps require): <see cref="AzurePartnerAcrProvisioner"/>.
/// Demo mode, or no registry configured: <see cref="InMemoryPartnerAcrProvisioner"/>.
///
/// Mirrors the Bicep module <c>src/control-plane/infra/partner-acr-scope.bicep</c>;
/// when both are touched they MUST stay in lock-step. Phase-11 Slice C2.
/// </summary>
public interface IPartnerAcrProvisioner
{
    /// <summary>
    /// Creates the scope map for <paramref name="partnerId"/> if it does not
    /// exist, or returns the existing one. Idempotent.
    /// </summary>
    /// <exception cref="ArgumentException">
    /// Thrown when <paramref name="partnerId"/> fails
    /// <see cref="PartnerId.Validate"/> rules.
    /// </exception>
    Task<ScopeMapResult> EnsureScopeMapAsync(string partnerId, CancellationToken ct = default);

    /// <summary>
    /// Deletes the scope map for <paramref name="partnerId"/> if it exists.
    /// Idempotent — returns <c>false</c> when nothing was deleted.
    /// </summary>
    Task<bool> DeleteScopeMapAsync(string partnerId, CancellationToken ct = default);
}

/// <summary>Result of an ACR scope-map provisioning call.</summary>
/// <param name="ScopeMapId">Full Azure resource id of the scope map.</param>
/// <param name="ScopeMapName">Scope-map name (<c>partner-{partnerId}</c>).</param>
/// <param name="RepositoryPrefix">Repository prefix the scope map is bound to.</param>
/// <param name="Actions">Actions granted by the scope map (least-privilege set).</param>
public record ScopeMapResult(
    string ScopeMapId,
    string ScopeMapName,
    string RepositoryPrefix,
    IReadOnlyList<string> Actions);

/// <summary>
/// Validation + derivation helpers for partner identifiers. Kept here (not in
/// the Azure impl) so dev / in-memory paths enforce identical rules to the
/// Bicep parameter (<c>partner-acr-scope.bicep</c>).
/// </summary>
public static partial class PartnerId
{
    // Mirrors the Bicep @minLength(4) / @maxLength(32) constraints and the
    // ARM scope-map name regex (lowercase alphanumeric + dash, must start and
    // end with alphanumeric so the resulting `partner-{id}` is also valid).
    [GeneratedRegex("^[a-z0-9][a-z0-9-]{2,30}[a-z0-9]$")]
    private static partial Regex Pattern();

    /// <summary>
    /// Returns the partner id when valid, otherwise throws
    /// <see cref="ArgumentException"/>. Throwing belongs to the service
    /// boundary so the controller / GraphQL resolver translates it to a
    /// 400-class response via ProblemDetails.
    /// </summary>
    public static string Validate(string partnerId, string paramName = "partnerId")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(partnerId, paramName);
        if (!Pattern().IsMatch(partnerId))
        {
            throw new ArgumentException(
                $"Partner id '{partnerId}' is invalid. Must be 4–32 chars, lowercase alphanumeric or dash, start and end with alphanumeric.",
                paramName);
        }
        return partnerId;
    }

    /// <summary>Derives the scope-map name (<c>partner-{partnerId}</c>).</summary>
    public static string ScopeMapName(string partnerId) => $"partner-{partnerId}";

    /// <summary>Derives the repository prefix (<c>partner/{partnerId}</c>).</summary>
    public static string RepositoryPrefix(string partnerId) => $"partner/{partnerId}";

    /// <summary>
    /// Least-privilege action set granted to each partner. Mirrors the Bicep
    /// module exactly.
    /// </summary>
    public static IReadOnlyList<string> BuildActions(string partnerId)
    {
        var prefix = RepositoryPrefix(partnerId);
        return new[]
        {
            $"repositories/{prefix}/*/content/read",
            $"repositories/{prefix}/*/content/write",
            $"repositories/{prefix}/*/content/delete",
            $"repositories/{prefix}/*/metadata/read",
            $"repositories/{prefix}/*/metadata/write",
        };
    }
}
