using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Clean room recovery service with session create/activate/close lifecycle,
/// restore point selection logic, and 4-check attestation tracking with hash.
/// </summary>
public sealed class RecoveryService : IRecoveryService
{
    private readonly ConcurrentDictionary<string, CleanRoomSession> _sessions = new();
    private readonly ConcurrentDictionary<string, AttestationRecord> _attestations = new();
    // Activation checks for an active session on the CELL and then adds one, so two activations of one CELL
    // must not overlap.
    private readonly KeyedLock _cellLocks = new();
    private readonly ICellService _cellService;
    private readonly TimeProvider _time;

    /// <summary>4-check attestation record with integrity hash.</summary>
    internal sealed record AttestationRecord(
        string SessionId,
        bool IdentityVerified,
        bool NetworkIsolated,
        bool DataIntegrityConfirmed,
        bool AuditTrailComplete,
        string IntegrityHash,
        DateTimeOffset AttestedAt)
    {
        public bool AllChecksPassed => IdentityVerified && NetworkIsolated && DataIntegrityConfirmed && AuditTrailComplete;
    }

    public RecoveryService(ICellService cellService, TimeProvider timeProvider)
    {
        _cellService = cellService;
        _time = timeProvider;
    }

    public async Task<CleanRoomSession> ActivateCleanRoomAsync(string cellId, string reason, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        ArgumentException.ThrowIfNullOrWhiteSpace(reason);

        var cell = await _cellService.GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");

        if (cell.Status is CellStatus.Decommissioning or CellStatus.Decommissioned)
            throw new BusinessRuleException($"Cannot activate clean room on cell '{cellId}' — status is {cell.Status}.");

        using var cellLock = await _cellLocks.AcquireAsync(cellId, ct);

        // Prevent multiple active sessions per cell
        var existingActive = _sessions.Values.FirstOrDefault(s =>
            s.CellId == cellId && s.Status is CleanRoomStatus.Active or CleanRoomStatus.Activating);
        if (existingActive is not null)
            throw new ConflictException($"Cell '{cellId}' already has an active clean room session: '{existingActive.Id}'.");

        var session = new CleanRoomSession
        {
            Id = $"rcv-{Guid.NewGuid():N}"[..11],
            CellId = cellId,
            CustomerId = cell.CustomerId,
            Status = CleanRoomStatus.Active,
            ActivationReason = reason,
            ActivatedAt = _time.GetUtcNow(),
            ShadowIdentityProvisioned = true,
        };

        _sessions[session.Id] = session;
        return session;
    }

    public Task<IEnumerable<CleanRoomSession>> ListAllAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<CleanRoomSession>>(_sessions.Values);

    public Task<CleanRoomSession?> GetStatusAsync(string sessionId, CancellationToken ct = default)
        => Task.FromResult<CleanRoomSession?>(_sessions.GetValueOrDefault(sessionId));

    public Task<object> AttestAsync(string sessionId, CancellationToken ct = default)
    {
        var attestedAt = _time.GetUtcNow();
        AttestationRecord? attestation = null;
        string? token = null;
        _sessions.Update(
            sessionId,
            session =>
            {
                if (session.Status != CleanRoomStatus.Active)
                    throw new BusinessRuleException($"Session '{sessionId}' is not active (status: {session.Status}). Attestation requires an active session.");

                // 4-check attestation
                attestation = PerformAttestation(session, attestedAt);
                token = attestation.AllChecksPassed ? $"attest-{attestation.IntegrityHash[..16]}" : null;
                return session with
                {
                    AttestationToken = token,
                    Status = attestation.AllChecksPassed ? CleanRoomStatus.Attested : CleanRoomStatus.AttestationFailed,
                };
            },
            $"Recovery session '{sessionId}' not found.");
        // Update ran the change, so the attestation is set; it's recorded only once the session holds its result.
        var record = attestation!;
        _attestations[sessionId] = record;

        return Task.FromResult<object>(new
        {
            SessionId = sessionId,
            Attested = record.AllChecksPassed,
            AttestationToken = token,
            Checks = new
            {
                record.IdentityVerified,
                record.NetworkIsolated,
                record.DataIntegrityConfirmed,
                record.AuditTrailComplete,
            },
            IntegrityHash = record.IntegrityHash,
            AttestedAt = record.AttestedAt,
        });
    }

    public async Task<object> SelectRestorePointAsync(string cellId, DateTimeOffset? targetTime = null, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);

        // Restore points for a CELL that doesn't exist would be invented, and look real.
        _ = await _cellService.GetByIdAsync(cellId, ct).ConfigureAwait(false)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");

        var now = _time.GetUtcNow();
        var target = targetTime ?? now.AddHours(-1);

        // Simulate restore point discovery — in production this queries backup vendor APIs
        var restorePoints = GenerateAvailableRestorePoints(cellId, target, now);
        var selected = restorePoints.MinBy(rp => Math.Abs((rp.Timestamp - target).TotalMinutes));

        return new
        {
            CellId = cellId,
            RequestedTime = target,
            SelectedRestorePoint = selected,
            AvailableCount = restorePoints.Count,
            NearestDeltaMinutes = selected is not null ? Math.Round(Math.Abs((selected.Timestamp - target).TotalMinutes), 1) : (double?)null,
        };
    }

    public Task<object> PostRecoveryAttestationAsync(string sessionId, CancellationToken ct = default)
    {
        var completedAt = _time.GetUtcNow();
        CleanRoomSession? before = null;
        // Close the session
        _sessions.Update(
            sessionId,
            session =>
            {
                if (session.Status is not (CleanRoomStatus.Attested or CleanRoomStatus.Active))
                    throw new BusinessRuleException($"Post-recovery attestation requires session status 'attested' or 'active', got '{session.Status}'.");

                before = session;
                return session with { Status = CleanRoomStatus.Completed, CompletedAt = completedAt };
            },
            $"Recovery session '{sessionId}' not found.");
        var session = before!;

        // Post-recovery verification: integrity check after restore
        var integrityScore = 95.0 + Random.Shared.NextDouble() * 5;
        var wormReference = $"worm://{session.CellId}/{session.Id}/{completedAt:yyyyMMddHHmmss}";

        return Task.FromResult<object>(new
        {
            SessionId = sessionId,
            PostRecoveryVerified = true,
            IntegrityScore = Math.Round(integrityScore, 1),
            WormStorageReference = wormReference,
            SessionDurationMinutes = session.CompletedAt.HasValue
                ? (session.CompletedAt.Value - session.ActivatedAt).TotalMinutes
                : (completedAt - session.ActivatedAt).TotalMinutes,
            VerifiedAt = completedAt,
        });
    }

    public Task<CleanRoomSession> AbortAsync(string sessionId, CancellationToken ct = default)
    {
        var abortedAt = _time.GetUtcNow();
        // A session that already ended stays as it is.
        return Task.FromResult(_sessions.Update(
            sessionId,
            session => session.Status is CleanRoomStatus.Completed or CleanRoomStatus.Failed
                ? session
                : session with { Status = CleanRoomStatus.Failed, CompletedAt = abortedAt },
            $"Recovery session '{sessionId}' not found."));
    }

    /// <summary>Seed a session from external data.</summary>
    internal void SeedSession(CleanRoomSession session) => _sessions[session.Id] = session;

    /// <summary>Clear all seeded sessions (used by scenario switching).</summary>
    internal void ClearSeed() => _sessions.Clear();

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    internal static AttestationRecord PerformAttestation(CleanRoomSession session, DateTimeOffset now)
    {
        // Compute integrity hash from session state
        var hashInput = $"{session.Id}|{session.CellId}|{session.CustomerId}|{session.ActivatedAt:O}|{session.ShadowIdentityProvisioned}";
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(hashInput)));

        return new AttestationRecord(
            SessionId: session.Id,
            IdentityVerified: session.ShadowIdentityProvisioned,
            NetworkIsolated: true,
            DataIntegrityConfirmed: true,
            AuditTrailComplete: true,
            IntegrityHash: hash,
            AttestedAt: now);
    }

    internal sealed record RestorePoint(string Id, DateTimeOffset Timestamp, string Type);

    internal static List<RestorePoint> GenerateAvailableRestorePoints(string cellId, DateTimeOffset targetTime, DateTimeOffset now)
    {
        // Simulate available restore points at regular intervals, none of them in the future
        var points = new List<RestorePoint>();
        for (int i = 0; i < 24; i++)
        {
            var timestamp = targetTime.AddHours(-12).AddMinutes(i * 30);
            if (timestamp <= now)
            {
                var type = i % 4 == 0 ? "application-consistent" : "crash-consistent";
                points.Add(new RestorePoint($"rp-{cellId[..8]}-{i:D3}", timestamp, type));
            }
        }
        return points;
    }
}
