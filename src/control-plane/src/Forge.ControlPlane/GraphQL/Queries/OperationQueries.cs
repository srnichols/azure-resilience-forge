using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>Read-only DR operation fields for authenticated GraphQL callers.</summary>
[ExtendObjectType("Query")]
public class OperationQueries
{
    /// <summary>Returns one operation by id, or <see langword="null"/> when the id is unknown. Requires an authenticated user.</summary>
    /// <param name="drService">Provides DR operation records.</param>
    /// <param name="operationId">Operation id to look up.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<Operation?> GetOperationStatus(
        IDrValidationService drService,
        string operationId,
        CancellationToken ct = default)
    {
        return await drService.GetStatusAsync(operationId, ct);
    }

    /// <summary>
    /// Returns the DR confidence score for a succeeded operation, or <see langword="null"/> when
    /// the operation is unknown or not ready. Requires an authenticated user.
    /// </summary>
    /// <param name="drService">Provides DR confidence results.</param>
    /// <param name="operationId">Operation id to inspect.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<DrConfidenceResult?> GetDrConfidence(
        IDrValidationService drService,
        string operationId,
        CancellationToken ct = default)
    {
        return await drService.GetConfidenceAsync(operationId, ct);
    }

    /// <summary>
    /// Returns recent DR validation operations for a CELL, newest first. Requires an authenticated user;
    /// the list supports paging, filtering, and sorting.
    /// </summary>
    /// <param name="drService">Provides DR operation history.</param>
    /// <param name="cellId">CELL id whose DR history should be returned.</param>
    /// <param name="limit">Maximum number of operations to return, from 1 to <see cref="IDrValidationService.MaxHistoryLimit"/>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentOutOfRangeException"><paramref name="limit"/> is outside the allowed range.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    [UseFiltering]
    [UseSorting]
    public async Task<IEnumerable<Operation>> GetDrHistory(
        IDrValidationService drService,
        string cellId,
        int limit = 10,
        CancellationToken ct = default)
    {
        return await drService.GetHistoryAsync(cellId, limit, ct);
    }
}
