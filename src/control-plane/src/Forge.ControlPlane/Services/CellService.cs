using System.Collections.Concurrent;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// CELL lifecycle management with capacity tracking, 4-dimension health scoring,
/// and intelligent assignment based on recovery tier, region, and available capacity.
/// </summary>
public sealed class CellService : ICellService
{
    private readonly ConcurrentDictionary<string, Cell> _cells = new();
    private readonly ConcurrentDictionary<string, RegionCapacity> _regionCapacity = new();
    private readonly TimeProvider _time;
    private readonly Func<ICustomerService>? _customers;

    private const int DefaultRegionCapacity = 50;

    /// <param name="timeProvider">The clock for CELL timestamps and health checks.</param>
    /// <param name="customers">
    /// Finds the <see cref="ICustomerService"/>, so a CELL is only created for a customer that exists. It's a
    /// factory because <see cref="CustomerService"/> already depends on this service (it assigns each customer's CELL)
    /// and the two can't be built from each other. <see langword="null"/> skips the check, for tests of the other
    /// CELL rules; the app always supplies it.
    /// </param>
    public CellService(TimeProvider timeProvider, Func<ICustomerService>? customers = null)
    {
        _time = timeProvider;
        _customers = customers;
    }

    /// <summary>Tracks capacity per region.</summary>
    private sealed record RegionCapacity(int Total, int Used)
    {
        public int Available => Total - Used;
    }

    public Task<IEnumerable<Cell>> ListAsync(string? statusFilter = null, CancellationToken ct = default)
    {
        IEnumerable<Cell> results = _cells.Values;
        if (!string.IsNullOrEmpty(statusFilter))
        {
            // A filter that doesn't name a status must not quietly match every CELL: callers such as
            // workflow_plugin_rollout act on whatever this returns.
            if (!EnumNames.TryParse<CellStatus>(statusFilter, out var status))
            {
                throw new ArgumentException(
                    $"Unknown CELL status '{statusFilter}'. Valid values: {string.Join(", ", Enum.GetNames<CellStatus>())}.",
                    nameof(statusFilter));
            }

            results = results.Where(c => c.Status == status);
        }

        return Task.FromResult(results);
    }

    public Task<Cell?> GetByIdAsync(string cellId, CancellationToken ct = default)
        => Task.FromResult<Cell?>(_cells.GetValueOrDefault(cellId));

    public async Task<Cell> CreateAsync(string customerId, string region, CellType type, string size, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        region = CellRegions.Normalize(region);
        size = CellSizes.Normalize(size);
        if (!Enum.IsDefined(type))
        {
            // A number from a caller binds to any CellType value, defined or not.
            throw new ArgumentException($"Unknown CELL type '{type}'. Valid values: {string.Join(", ", Enum.GetNames<CellType>())}.", nameof(type));
        }

        await RequireCustomerAsync(customerId, ct).ConfigureAwait(false);

        if (!TryReserveSlot(region))
        {
            var capacity = GetOrCreateRegionCapacity(region);
            throw new BusinessRuleException($"Region '{region}' has no available capacity ({capacity.Used}/{capacity.Total} CELLs used).");
        }

        return AddCell(customerId, region, type, size);
    }

    public Task DeleteAsync(string cellId, CancellationToken ct = default)
    {
        if (!_cells.TryRemove(cellId, out var removed))
            throw new NotFoundException($"Cell '{cellId}' not found.");

        DecrementRegionUsage(removed.Region);
        return Task.CompletedTask;
    }

    public Task<CellHealthScore> GetHealthAsync(string cellId, CancellationToken ct = default)
    {
        if (!_cells.TryGetValue(cellId, out var cell))
            throw new NotFoundException($"Cell '{cellId}' not found.");

        return Task.FromResult(ComputeHealthScore(cell, _time.GetUtcNow()));
    }

    public Task<CellHealthScore> AssessHealthAsync(string cellId, CancellationToken ct = default)
    {
        var now = _time.GetUtcNow();
        var assessed = _cells.Update(
            cellId,
            current => current with { HealthScore = ComputeHealthScore(current, now), LastHealthCheck = now },
            $"Cell '{cellId}' not found.");
        return Task.FromResult(assessed.HealthScore!);
    }

    public async Task<Cell> AssignAsync(string customerId, string region, string tier, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        region = CellRegions.Normalize(region);
        ArgumentException.ThrowIfNullOrWhiteSpace(tier);

        // Intelligent assignment: match recovery tier → CELL type + size
        var (cellType, size) = MapTierToCellSpec(tier);

        await RequireCustomerAsync(customerId, ct).ConfigureAwait(false);

        // Take a slot in the requested region; fall back to its paired region when it's full.
        if (!TryReserveSlot(region))
        {
            var fallbackRegion = CellRegions.PairOf(region);
            if (!TryReserveSlot(fallbackRegion))
                throw new BusinessRuleException($"No capacity in '{region}' or paired region '{fallbackRegion}'.");
            region = fallbackRegion;
        }

        return AddCell(customerId, region, cellType, size);
    }

    public Task<CellCapacity> GetCapacityAsync(string region, CancellationToken ct = default)
    {
        // A region that isn't one of CellRegions has no capacity to report; the answer for it would be invented.
        region = CellRegions.Normalize(region);

        // A lookup, not GetOrCreate: asking about a region must not add an entry for it.
        var total = _regionCapacity.TryGetValue(region, out var capacity) ? capacity.Total : DefaultRegionCapacity;
        var cellsInRegion = _cells.Values.Count(c => c.Region.Equals(region, StringComparison.OrdinalIgnoreCase));
        return Task.FromResult(new CellCapacity(
            Region: region,
            Available: total - cellsInRegion,
            Total: total,
            Used: cellsInRegion,
            UtilizationPercent: total > 0 ? Math.Round(cellsInRegion * 100.0 / total, 1) : 0));
    }

    public Task<Cell> PairAsync(string primaryCellId, string secondaryRegion, string pairingMode, CancellationToken ct = default)
    {
        secondaryRegion = CellRegions.Normalize(secondaryRegion, nameof(secondaryRegion));
        pairingMode = PairingModes.Normalize(pairingMode);

        if (!_cells.TryGetValue(primaryCellId, out var primary))
            throw new NotFoundException($"Cell '{primaryCellId}' not found.");

        if (primary.PairedCellId is not null)
            throw new ConflictException($"Cell '{primaryCellId}' is already paired with '{primary.PairedCellId}'.");

        if (primary.Region.Equals(secondaryRegion, StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("Secondary region must differ from primary region for CELL pairing.", nameof(secondaryRegion));

        if (!TryReserveSlot(secondaryRegion))
            throw new BusinessRuleException($"Region '{secondaryRegion}' has no available capacity for the secondary CELL.");

        var secondaryId = NewCellId();
        try
        {
            // Claim the primary before the secondary exists, so two pairings of one CELL can't both succeed.
            var claimed = _cells.Update(
                primaryCellId,
                current => current.PairedCellId is null
                    ? current with { PairedCellId = secondaryId, PairedRegion = secondaryRegion, PairingMode = pairingMode }
                    : throw new ConflictException($"Cell '{primaryCellId}' is already paired with '{current.PairedCellId}'."),
                $"Cell '{primaryCellId}' not found.");

            var secondary = new Cell
            {
                Id = secondaryId,
                CustomerId = claimed.CustomerId,
                Region = secondaryRegion,
                Type = claimed.Type,
                Status = CellStatus.Provisioning,
                Size = claimed.Size,
                PairedCellId = primaryCellId,
                PairedRegion = claimed.Region,
                PairingMode = pairingMode,
                PartnerName = claimed.PartnerName,
                CreatedAt = _time.GetUtcNow(),
            };
            _cells[secondaryId] = secondary;

            // A primary deleted while this ran leaves no secondary behind.
            if (!_cells.ContainsKey(primaryCellId))
            {
                _cells.TryRemove(secondaryId, out _);
                throw new NotFoundException($"Cell '{primaryCellId}' not found.");
            }

            return Task.FromResult(secondary);
        }
        catch
        {
            DecrementRegionUsage(secondaryRegion);
            throw;
        }
    }

    public Task<object> GetPairStatusAsync(string cellId, CancellationToken ct = default)
    {
        if (!_cells.TryGetValue(cellId, out var cell))
            throw new NotFoundException($"Cell '{cellId}' not found.");

        string syncStatus = "none";
        if (cell.PairedCellId is not null && _cells.TryGetValue(cell.PairedCellId, out var paired))
        {
            syncStatus = paired.Status == CellStatus.Active ? "synchronized" : "syncing";
        }

        return Task.FromResult<object>(new
        {
            CellId = cellId,
            IsPaired = cell.PairedCellId is not null,
            cell.PairedCellId,
            cell.PairedRegion,
            cell.PairingMode,
            SyncStatus = syncStatus,
        });
    }

    public Task<object> FailoverAsync(string cellId, string reason, CancellationToken ct = default)
    {
        // Mark primary as failed, activate secondary
        var failed = _cells.Update(
            cellId,
            current => current.PairedCellId is not null
                ? current with { Status = CellStatus.Failed }
                : throw new BusinessRuleException($"Cell '{cellId}' has no paired CELL — failover requires CELL pairing."),
            $"Cell '{cellId}' not found.");
        _cells.TryUpdateExisting(failed.PairedCellId!, secondary => secondary with { Status = CellStatus.Active }, out _);

        return Task.FromResult<object>(new
        {
            CellId = cellId,
            FailedOverTo = failed.PairedCellId,
            Status = "failover-initiated",
            Reason = reason,
            InitiatedAt = _time.GetUtcNow(),
        });
    }

    /// <summary>Seed a cell from a demo scenario (used by scenario switching).</summary>
    internal void SeedCell(Cell cell)
    {
        _cells[cell.Id] = cell;
        IncrementRegionUsage(cell.Region);
    }

    /// <summary>Clear all seeded cells and region usage (used by scenario switching).</summary>
    internal void ClearSeed()
    {
        _cells.Clear();
        _regionCapacity.Clear();
    }

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    private static CellHealthScore ComputeHealthScore(Cell cell, DateTimeOffset now)
    {
        // 4-dimension health scoring: infrastructure, plugin, network, data
        double infraScore = cell.Status switch
        {
            CellStatus.Active => 95.0,
            CellStatus.Provisioning => 60.0,
            CellStatus.Degraded => 65.0,
            CellStatus.Failed => 10.0,
            _ => 50.0,
        };

        // Plugin health: check if partner is assigned
        double pluginScore = cell.PartnerName is not null ? 88.0 : 50.0;

        // Network: paired cells get higher score
        double networkScore = cell.PairedCellId is not null ? 95.0 : 80.0;

        // Data: larger cells get slightly lower data health (more surface area)
        double dataScore = cell.Size switch
        {
            CellSizes.Standard => 92.0,
            CellSizes.Large => 88.0,
            CellSizes.XLarge => 85.0,
            _ => 90.0,
        };

        // Apply degradation for stale health checks (>24h without check)
        if (cell.LastHealthCheck.HasValue &&
            now - cell.LastHealthCheck.Value > TimeSpan.FromHours(24))
        {
            infraScore *= 0.9;
            pluginScore *= 0.9;
        }

        return new CellHealthScore(
            Infrastructure: Math.Round(infraScore, 1),
            Plugin: Math.Round(pluginScore, 1),
            Network: Math.Round(networkScore, 1),
            Data: Math.Round(dataScore, 1),
            AssessedAt: now);
    }

    private static (CellType Type, string Size) MapTierToCellSpec(string tier) => tier.ToLowerInvariant() switch
    {
        "gold" => (CellType.RecoveryTwinPersistent, CellSizes.Large),
        "silver" => (CellType.RecoveryTwinPersistent, CellSizes.Standard),
        "bronze" => (CellType.ValidationTwin, CellSizes.Standard),
        _ => throw new ArgumentException($"Unknown recovery tier: '{tier}'. Valid values: gold, silver, bronze.", nameof(tier)),
    };

    /// <summary>
    /// Refuses a CELL for a customer that doesn't exist. Best effort: the customer could still be deleted between
    /// this check and the CELL being stored, which <see cref="ICustomerService.DeleteAsync"/> catches by refusing to
    /// delete a customer that has CELLs.
    /// </summary>
    private async Task RequireCustomerAsync(string customerId, CancellationToken ct)
    {
        if (_customers is not null && await _customers().GetByIdAsync(customerId, ct).ConfigureAwait(false) is null)
            throw new NotFoundException($"Customer '{customerId}' not found.");
    }
    private RegionCapacity GetOrCreateRegionCapacity(string region)
    {
        return _regionCapacity.GetOrAdd(region.ToLowerInvariant(), _ => new RegionCapacity(DefaultRegionCapacity, 0));
    }

    private static string NewCellId() => $"cell-{Guid.NewGuid():N}"[..12];

    /// <summary>Stores a new CELL in a region where the caller has already reserved its slot.</summary>
    private Cell AddCell(string customerId, string region, CellType type, string size)
    {
        var cell = new Cell
        {
            Id = NewCellId(),
            CustomerId = customerId,
            Region = region,
            Type = type,
            Status = CellStatus.Provisioning,
            Size = size,
            CreatedAt = _time.GetUtcNow(),
        };

        _cells[cell.Id] = cell;
        return cell;
    }

    /// <summary>
    /// Takes one of the region's slots, or returns <see langword="false"/> when it's full. Checking the capacity and
    /// counting the CELL separately let concurrent creates overfill a region.
    /// </summary>
    private bool TryReserveSlot(string region)
    {
        var key = region.ToLowerInvariant();
        while (true)
        {
            var current = GetOrCreateRegionCapacity(key);
            if (current.Available <= 0)
                return false;

            if (_regionCapacity.TryUpdate(key, current with { Used = current.Used + 1 }, current))
                return true;
        }
    }

    private void IncrementRegionUsage(string region)
    {
        _regionCapacity.AddOrUpdate(
            region.ToLowerInvariant(),
            _ => new RegionCapacity(DefaultRegionCapacity, 1),
            (_, existing) => existing with { Used = existing.Used + 1 });
    }

    private void DecrementRegionUsage(string region)
    {
        _regionCapacity.AddOrUpdate(
            region.ToLowerInvariant(),
            _ => new RegionCapacity(DefaultRegionCapacity, 0),
            (_, existing) => existing with { Used = Math.Max(0, existing.Used - 1) });
    }
}
