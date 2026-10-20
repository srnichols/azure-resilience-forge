using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for customer lifecycle management and onboarding.</summary>
public interface ICustomerService
{
    /// <summary>Returns all customers known to the control plane.</summary>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<Customer>> ListAsync(CancellationToken ct = default);

    /// <summary>Returns a customer by id, or <see langword="null"/> when none exists.</summary>
    /// <param name="customerId">The customer id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<Customer?> GetByIdAsync(string customerId, CancellationToken ct = default);

    /// <summary>Creates a customer after validating owner identity, tier, data residency, deployment model, and name uniqueness.</summary>
    /// <param name="name">Customer display name, at most 200 characters; names are unique case-insensitively.</param>
    /// <param name="tier">Recovery tier: <c>Bronze</c>, <c>Silver</c>, or <c>Gold</c>.</param>
    /// <param name="dataResidency">Data residency code: <c>us</c>, <c>eu</c>, <c>uk</c>, <c>apac</c>, or <c>au</c>.</param>
    /// <param name="deploymentModel">Deployment model: <c>standalone-otc</c>, <c>standalone-ctc</c>, or <c>saas-managed</c>.</param>
    /// <param name="ownerUpn">Owner user principal name; implementations validate it against the directory policy.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required value is blank, has an unsupported value, or the owner cannot be validated.</exception>
    /// <exception cref="ConflictException">A customer with the same name already exists.</exception>
    Task<Customer> CreateAsync(string name, string tier, string dataResidency, string deploymentModel, string ownerUpn, CancellationToken ct = default);

    /// <summary>
    /// Onboards a customer: assigns its one CELL and records when it was onboarded. Every surface (the
    /// portal wizard, GraphQL, MCP and <c>workflow_full_onboarding</c>) onboards through this method.
    /// </summary>
    /// <param name="customerId">The customer to onboard.</param>
    /// <param name="region">The CELL's region, one of <see cref="CellRegions"/>; null places it in the region of the customer's data residency.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The region isn't a known one.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="ConflictException">The customer is already onboarded.</exception>
    /// <exception cref="BusinessRuleException">CELL assignment cannot find capacity.</exception>
    Task<OnboardingResult> OnboardAsync(string customerId, string? region = null, CancellationToken ct = default);

    /// <summary>Updates the customer name or recovery tier, leaving omitted values unchanged.</summary>
    /// <param name="customerId">The customer id to update.</param>
    /// <param name="name">Optional replacement customer name.</param>
    /// <param name="tier">Optional replacement recovery tier: <c>Bronze</c>, <c>Silver</c>, or <c>Gold</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="tier"/> is not a supported recovery tier.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="ConflictException">The replacement name is already used by another customer.</exception>
    Task<Customer> UpdateAsync(string customerId, string? name = null, string? tier = null, CancellationToken ct = default);

    /// <summary>Removes a customer that has no CELLs, for example when onboarding rolls back.</summary>
    /// <param name="customerId">The customer id to remove.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The customer still has CELLs.</exception>
    Task DeleteAsync(string customerId, CancellationToken ct = default);
}
