namespace Forge.ControlPlane.Services;

/// <summary>
/// The <see cref="IPartnerAcrProvisioner"/> of a real deployment that has no Premium partner registry configured.
/// Registering a partner needs a scope map, and scope maps exist only on a Premium registry, so registration is refused
/// at once with what to configure. The in-memory provisioner is for demo mode only: outside it, pretending to provision
/// would tell a partner it has registry access that does not exist.
/// </summary>
public sealed class UnavailablePartnerAcrProvisioner : IPartnerAcrProvisioner
{
    /// <summary>What a caller is told. It names the settings so an administrator knows what to change.</summary>
    internal const string RefusalMessage =
        "Partners can't be registered here: this environment has no Premium Azure Container Registry for per-partner " +
        "scope maps. Set PartnerAcr:RegistryName, PartnerAcr:SubscriptionId and PartnerAcr:ResourceGroupName (the " +
        "control-plane Bicep sets them when acrSku is Premium).";

    public Task<ScopeMapResult> EnsureScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        PartnerId.Validate(partnerId);
        return Task.FromException<ScopeMapResult>(new BusinessRuleException(RefusalMessage));
    }

    // No scope map was ever created, so there is nothing to delete.
    public Task<bool> DeleteScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        PartnerId.Validate(partnerId);
        return Task.FromResult(false);
    }
}
