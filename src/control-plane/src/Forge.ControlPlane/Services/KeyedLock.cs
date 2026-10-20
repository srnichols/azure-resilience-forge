using System.Collections.Concurrent;

namespace Forge.ControlPlane.Services;

/// <summary>
/// One async lock per key, for a change that touches several keys or awaits in the middle: onboarding a customer
/// reads it, assigns a CELL and then marks it onboarded, so two onboardings of one customer must not overlap.
/// A lock's lifetime is the service's, which is fine for the in-memory stores' few hundred entities.
/// </summary>
internal sealed class KeyedLock
{
    private readonly ConcurrentDictionary<string, SemaphoreSlim> _gates = new(StringComparer.Ordinal);

    /// <summary>Waits for the key's lock; dispose the result to release it.</summary>
    public async Task<Releaser> AcquireAsync(string key, CancellationToken ct)
    {
        var gate = _gates.GetOrAdd(key, _ => new SemaphoreSlim(1, 1));
        await gate.WaitAsync(ct).ConfigureAwait(false);
        return new Releaser(gate);
    }

    /// <summary>Releases a key's lock when disposed.</summary>
    public readonly struct Releaser(SemaphoreSlim gate) : IDisposable
    {
        public void Dispose() => gate.Release();
    }
}
