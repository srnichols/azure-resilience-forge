using Forge.ControlPlane.Services;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The partner registry as a catalog sees it: it records the scope maps it is asked to create and delete, and fails
/// either call on demand. It stands in for <see cref="AzurePartnerAcrProvisioner"/>, which needs a real Premium registry.
/// </summary>
internal sealed class FakePartnerAcrProvisioner : IPartnerAcrProvisioner
{
    /// <summary>The partners a scope map was created for, in order.</summary>
    public List<string> Ensured { get; } = [];

    /// <summary>The partners a scope map was deleted for, in order.</summary>
    public List<string> Deleted { get; } = [];

    /// <summary>When set, creating a scope map fails with this exception.</summary>
    public Exception? EnsureFailure { get; set; }

    /// <summary>When set, deleting a scope map fails with this exception.</summary>
    public Exception? DeleteFailure { get; set; }

    public Task<ScopeMapResult> EnsureScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        if (EnsureFailure is not null)
        {
            return Task.FromException<ScopeMapResult>(EnsureFailure);
        }

        Ensured.Add(partnerId);
        return Task.FromResult(new ScopeMapResult(
            ScopeMapId: $"fake://scopeMaps/{PartnerId.ScopeMapName(partnerId)}",
            ScopeMapName: PartnerId.ScopeMapName(partnerId),
            RepositoryPrefix: PartnerId.RepositoryPrefix(partnerId),
            Actions: PartnerId.BuildActions(partnerId)));
    }

    public Task<bool> DeleteScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        if (DeleteFailure is not null)
        {
            return Task.FromException<bool>(DeleteFailure);
        }

        Deleted.Add(partnerId);
        return Task.FromResult(true);
    }
}
