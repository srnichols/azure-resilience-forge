using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for CELL lifecycle management and health monitoring.</summary>
public interface ICellService
{
    /// <summary>All CELLs, or those with one status.</summary>
    /// <param name="statusFilter">A <see cref="CellStatus"/> name (case-insensitive), or null for every CELL.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The filter isn't a <see cref="CellStatus"/> name.</exception>
    Task<IEnumerable<Cell>> ListAsync(string? statusFilter = null, CancellationToken ct = default);

    /// <summary>Returns the CELL with this id, or <see langword="null"/> when none exists.</summary>
    /// <param name="cellId">The CELL id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<Cell?> GetByIdAsync(string cellId, CancellationToken ct = default);

    /// <summary>Creates a provisioning CELL for a customer in a region and consumes one regional capacity slot.</summary>
    /// <param name="customerId">The customer that will own the CELL.</param>
    /// <param name="region">Azure region for the CELL, one of <see cref="CellRegions"/> (any case); stored in lower case.</param>
    /// <param name="type">CELL workload type.</param>
    /// <param name="size">CELL size, one of <see cref="CellSizes"/> (any case); stored in lower case.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, the region or size isn't a known one, or the type isn't a <see cref="CellType"/> member.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The region has no available CELL capacity.</exception>
    Task<Cell> CreateAsync(string customerId, string region, CellType type, string size, CancellationToken ct = default);

    /// <summary>Deletes a CELL and releases its regional capacity slot.</summary>
    /// <param name="cellId">The CELL id to delete.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    Task DeleteAsync(string cellId, CancellationToken ct = default);

    /// <summary>
    /// Computes the CELL's current infrastructure, plugin, network, and data health scores. It records nothing, so
    /// read-only callers (MCP tools marked read-only, GraphQL queries, the health audit) can use it freely; call
    /// <see cref="AssessHealthAsync"/> to keep a score on the CELL.
    /// </summary>
    /// <param name="cellId">The CELL id to assess.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    Task<CellHealthScore> GetHealthAsync(string cellId, CancellationToken ct = default);

    /// <summary>
    /// Computes the CELL's health the way <see cref="GetHealthAsync"/> does and records it as the CELL's latest
    /// assessment (<see cref="Cell.HealthScore"/> and <see cref="Cell.LastHealthCheck"/>). A CELL whose previous
    /// assessment is over 24 hours old scores lower, so regular assessments keep the score from decaying.
    /// </summary>
    /// <param name="cellId">The CELL id to assess.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    Task<CellHealthScore> AssessHealthAsync(string cellId, CancellationToken ct = default);

    /// <summary>Assigns a CELL by mapping recovery tier to type and size, with paired-region fallback on capacity exhaustion.</summary>
    /// <param name="customerId">The customer that will own the assigned CELL.</param>
    /// <param name="region">Preferred Azure region, one of <see cref="CellRegions"/> (any case).</param>
    /// <param name="tier">Recovery tier: <c>gold</c>, <c>silver</c>, or <c>bronze</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, the region isn't a known one, or the tier is unknown.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="BusinessRuleException">Neither the preferred region nor its paired region has capacity.</exception>
    Task<Cell> AssignAsync(string customerId, string region, string tier, CancellationToken ct = default);

    /// <summary>
    /// Returns regional CELL capacity totals, used slots, available slots, and utilization percentage. It only reads:
    /// asking about a region records nothing.
    /// </summary>
    /// <param name="region">Azure region to assess, one of <see cref="CellRegions"/> (any case).</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The region isn't a known one; a made-up region has no capacity to report.</exception>
    Task<CellCapacity> GetCapacityAsync(string region, CancellationToken ct = default);

    /// <summary>Creates a secondary CELL in another region and links it to the primary CELL.</summary>
    /// <param name="primaryCellId">The primary CELL id.</param>
    /// <param name="secondaryRegion">Azure region for the secondary CELL, one of <see cref="CellRegions"/>; it must differ from the primary region.</param>
    /// <param name="pairingMode">How the pair relates, one of <see cref="PairingModes"/> (any case). Recorded on both CELLs.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The primary CELL id does not exist.</exception>
    /// <exception cref="ConflictException">The primary CELL is already paired.</exception>
    /// <exception cref="ArgumentException">The secondary region or the pairing mode isn't a known one, or the secondary region matches the primary region.</exception>
    Task<Cell> PairAsync(string primaryCellId, string secondaryRegion, string pairingMode, CancellationToken ct = default);

    /// <summary>Returns pairing state as JSON with <c>CellId</c>, <c>IsPaired</c>, paired ids, region and mode, and <c>SyncStatus</c>.</summary>
    /// <param name="cellId">The CELL id to inspect.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    Task<object> GetPairStatusAsync(string cellId, CancellationToken ct = default);

    /// <summary>Marks the primary CELL failed, activates its paired CELL when present, and returns failover metadata.</summary>
    /// <param name="cellId">The CELL id to fail over from.</param>
    /// <param name="reason">Operator-supplied reason included in the result.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The CELL has no paired secondary CELL.</exception>
    Task<object> FailoverAsync(string cellId, string reason, CancellationToken ct = default);
}
