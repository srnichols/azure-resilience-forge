using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.CostAnalysis.Types;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>Read-only manifest fields for authenticated GraphQL callers.</summary>
[ExtendObjectType("Query")]
public class ManifestQueries
{
    /// <summary>Returns one manifest by id, or <see langword="null"/> when the id is unknown. Requires an authenticated user.</summary>
    /// <param name="manifestService">Provides manifest records.</param>
    /// <param name="manifestId">Manifest id to look up.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<Manifest?> GetManifestById(
        IManifestService manifestService,
        string manifestId,
        CancellationToken ct = default)
    {
        return await manifestService.GetByIdAsync(manifestId, ct);
    }

    /// <summary>
    /// Validates a manifest and returns JSON with <c>manifestId</c>, <c>isValid</c>,
    /// <c>errors</c>, and <c>validatedAt</c>. Requires an authenticated user.
    /// </summary>
    /// <param name="manifestService">Validates manifests.</param>
    /// <param name="manifestId">Manifest id to validate.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [Cost(ManifestResolutionCost.Weight)]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> GetManifestValidation(
        IManifestService manifestService,
        string manifestId,
        CancellationToken ct = default)
    {
        return await manifestService.ValidateAsync(manifestId, ct);
    }

    /// <summary>
    /// Compares two manifests and returns JSON with each manifest identity, textual differences,
    /// whether changes exist, and the diff timestamp. Requires an authenticated user.
    /// </summary>
    /// <param name="manifestService">Compares manifests.</param>
    /// <param name="manifestIdA">First manifest id.</param>
    /// <param name="manifestIdB">Second manifest id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">Either manifest id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> GetManifestDiff(
        IManifestService manifestService,
        string manifestIdA,
        string manifestIdB,
        CancellationToken ct = default)
    {
        return await manifestService.DiffAsync(manifestIdA, manifestIdB, ct);
    }

    /// <summary>
    /// Returns built-in manifest templates. Requires an authenticated user; the list supports paging.
    /// </summary>
    /// <param name="manifestService">Provides manifest templates.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    public async Task<IEnumerable<ManifestTemplate>> GetManifestTemplates(
        IManifestService manifestService,
        CancellationToken ct = default)
    {
        return await manifestService.ListTemplatesAsync(ct);
    }
}
