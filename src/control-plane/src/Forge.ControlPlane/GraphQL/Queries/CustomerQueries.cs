using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>Read-only customer fields for authenticated GraphQL callers.</summary>
[ExtendObjectType("Query")]
public class CustomerQueries
{
    /// <summary>
    /// Returns every customer. Requires an authenticated user; the list supports
    /// paging, filtering, and sorting.
    /// </summary>
    /// <param name="customerService">Provides customer records.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    [UseFiltering]
    [UseSorting]
    public async Task<IEnumerable<Customer>> GetCustomers(
        ICustomerService customerService,
        CancellationToken ct = default)
    {
        return await customerService.ListAsync(ct);
    }

    /// <summary>Returns one customer by id, or <see langword="null"/> when the id is unknown. Requires an authenticated user.</summary>
    /// <param name="customerService">Provides customer records.</param>
    /// <param name="customerId">Customer id to look up.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<Customer?> GetCustomerById(
        ICustomerService customerService,
        string customerId,
        CancellationToken ct = default)
    {
        return await customerService.GetByIdAsync(customerId, ct);
    }
}
