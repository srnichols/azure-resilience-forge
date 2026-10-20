using System.Collections.Concurrent;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Demo-mode seal store. Holds sealed payloads in memory: each manifest can be sealed once, but the
/// seals vanish when the process restarts and nothing is written to immutable storage. Real
/// deployments use <see cref="BlobManifestSealStore"/>.
/// </summary>
public sealed class InMemoryManifestSealStore : IManifestSealStore
{
    private readonly ConcurrentDictionary<string, SealedEntry> _entries = new();
    private readonly TimeProvider _time;

    public InMemoryManifestSealStore(TimeProvider timeProvider)
    {
        _time = timeProvider;
    }

    private sealed record SealedEntry(byte[] Payload, SignResult Signature, DateTimeOffset SealedAt);

    public Task<SealResult> SealAsync(string manifestId, byte[] payload, SignResult signature, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(manifestId);
        ArgumentNullException.ThrowIfNull(payload);
        ArgumentNullException.ThrowIfNull(signature);

        var sealedAt = _time.GetUtcNow();
        var entry = new SealedEntry(payload, signature, sealedAt);
        if (!_entries.TryAdd(manifestId, entry))
            throw new ConflictException($"Manifest '{manifestId}' is already sealed in the in-memory store.");

        return Task.FromResult(new SealResult($"memory://manifests/{manifestId}", sealedAt));
    }
}
