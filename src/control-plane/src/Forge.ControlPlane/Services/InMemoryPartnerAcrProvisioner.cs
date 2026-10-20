using System.Collections.Concurrent;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Dev / test implementation of <see cref="IPartnerAcrProvisioner"/>.
/// Tracks per-partner scope maps in memory and fabricates a stable resource id
/// so dev UIs and integration tests have something to assert against without
/// requiring a real Azure Container Registry.
/// </summary>
public sealed class InMemoryPartnerAcrProvisioner : IPartnerAcrProvisioner
{
    private readonly ConcurrentDictionary<string, ScopeMapResult> _scopeMaps = new(StringComparer.Ordinal);

    public Task<ScopeMapResult> EnsureScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        PartnerId.Validate(partnerId);
        var result = _scopeMaps.GetOrAdd(partnerId, id =>
        {
            var name = PartnerId.ScopeMapName(id);
            return new ScopeMapResult(
                ScopeMapId: $"memory://scopeMaps/{name}",
                ScopeMapName: name,
                RepositoryPrefix: PartnerId.RepositoryPrefix(id),
                Actions: PartnerId.BuildActions(id));
        });
        return Task.FromResult(result);
    }

    public Task<bool> DeleteScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        PartnerId.Validate(partnerId);
        return Task.FromResult(_scopeMaps.TryRemove(partnerId, out _));
    }
}
