using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>Read-only CELL fields for authenticated GraphQL callers.</summary>
[ExtendObjectType("Query")]
public class CellQueries
{
    /// <summary>
    /// Returns every CELL, optionally filtered by status. Requires an authenticated user;
    /// the list supports paging, filtering, and sorting.
    /// </summary>
    /// <param name="cellService">Provides CELL records.</param>
    /// <param name="status">Optional CELL status name, matched case-insensitively.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="status"/> is not a supported CELL status.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    [UseFiltering]
    [UseSorting]
    public async Task<IEnumerable<Cell>> GetCells(
        ICellService cellService,
        string? status = null,
        CancellationToken ct = default)
    {
        return await cellService.ListAsync(status, ct);
    }

    /// <summary>Returns one CELL by id, or <see langword="null"/> when the id is unknown. Requires an authenticated user.</summary>
    /// <param name="cellService">Provides CELL records.</param>
    /// <param name="cellId">CELL id to look up.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<Cell?> GetCellById(
        ICellService cellService,
        string cellId,
        CancellationToken ct = default)
    {
        return await cellService.GetByIdAsync(cellId, ct);
    }

    /// <summary>
    /// Returns the CELL's health score as it stands now. Nothing is recorded: the <c>assessCellHealth</c> mutation
    /// records an assessment. Requires an authenticated user.
    /// </summary>
    /// <param name="cellService">Computes CELL health.</param>
    /// <param name="cellId">CELL id to assess.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<CellHealthScore> GetCellHealth(
        ICellService cellService,
        string cellId,
        CancellationToken ct = default)
    {
        return await cellService.GetHealthAsync(cellId, ct);
    }

    /// <summary>
    /// Returns capacity for a region as JSON with <c>region</c>, <c>available</c>, <c>total</c>,
    /// <c>used</c>, and <c>utilizationPercent</c>. Requires an authenticated user.
    /// </summary>
    /// <param name="cellService">Provides CELL capacity data.</param>
    /// <param name="region">Azure region to assess, one of <see cref="CellRegions"/> (any case).</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The region isn't a known one.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> GetCellCapacity(
        ICellService cellService,
        string region,
        CancellationToken ct = default)
    {
        return await cellService.GetCapacityAsync(region, ct);
    }

    /// <summary>
    /// Returns CELL pairing status as JSON with <c>cellId</c>, <c>isPaired</c>, paired id,
    /// paired region, and sync status. Requires an authenticated user.
    /// </summary>
    /// <param name="cellService">Provides CELL pairing data.</param>
    /// <param name="cellId">CELL id to inspect.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> GetCellPairStatus(
        ICellService cellService,
        string cellId,
        CancellationToken ct = default)
    {
        return await cellService.GetPairStatusAsync(cellId, ct);
    }
}
