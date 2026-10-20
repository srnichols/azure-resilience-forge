using System.Collections.Concurrent;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Customer lifecycle management with domain uniqueness validation,
/// recovery tier mapping, and onboarding orchestration.
/// </summary>
public sealed class CustomerService : ICustomerService
{
    private readonly ConcurrentDictionary<string, Customer> _customers = new();
    // Customer names are unique, ignoring case. Claiming a name here (TryAdd) is atomic; checking the customers and
    // then adding one let two concurrent creates both take a name.
    private readonly ConcurrentDictionary<string, string> _idsByName = new(StringComparer.OrdinalIgnoreCase);
    // Onboarding, updating and deleting a customer each read it, change other state, then write it back.
    private readonly KeyedLock _customerLocks = new();
    private readonly ICellService _cellService;
    private readonly IDirectoryValidator _directoryValidator;
    private readonly TimeProvider _time;

    public CustomerService(ICellService cellService, IDirectoryValidator directoryValidator, TimeProvider timeProvider)
    {
        _cellService = cellService;
        _directoryValidator = directoryValidator;
        _time = timeProvider;
    }

    public Task<IEnumerable<Customer>> ListAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<Customer>>(_customers.Values);

    public Task<Customer?> GetByIdAsync(string customerId, CancellationToken ct = default)
        => Task.FromResult<Customer?>(_customers.GetValueOrDefault(customerId));

    public async Task<Customer> CreateAsync(string name, string tier, string dataResidency, string deploymentModel, string ownerUpn, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        CustomerValidation.ValidateName(name);
        ArgumentException.ThrowIfNullOrWhiteSpace(tier);
        ArgumentException.ThrowIfNullOrWhiteSpace(dataResidency);
        ArgumentException.ThrowIfNullOrWhiteSpace(deploymentModel);

        // Validate tier
        if (!EnumNames.TryParse<RecoveryTier>(tier, out var parsedTier))
            throw new ArgumentException($"Invalid recovery tier: '{tier}'. Valid values: Bronze, Silver, Gold.");

        // Validate data residency
        var validResidencies = new[] { "us", "eu", "uk", "apac", "au" };
        if (!validResidencies.Contains(dataResidency.ToLowerInvariant()))
            throw new ArgumentException($"Invalid data residency: '{dataResidency}'. Valid values: {string.Join(", ", validResidencies)}.");

        // Validate deployment model
        var validModels = new[] { "standalone-otc", "standalone-ctc", "saas-managed" };
        if (!validModels.Contains(deploymentModel.ToLowerInvariant()))
            throw new ArgumentException($"Invalid deployment model: '{deploymentModel}'. Valid values: {string.Join(", ", validModels)}.");

        // Validate owner — must be a valid Entra ID user principal name (login)
        var normalizedOwnerUpn = CustomerValidation.NormalizeOwnerUpn(ownerUpn);

        // Directory existence: the owner must resolve to a real Entra ID user,
        // mirroring Azure RBAC (a role is only assignable to a directory principal).
        if (!await _directoryValidator.UserExistsAsync(normalizedOwnerUpn, ct))
            throw new ArgumentException(
                $"Owner '{normalizedOwnerUpn}' was not found in the Entra ID directory. " +
                "The owner must be a valid, active user.");

        // Domain uniqueness: prevent duplicate customer names
        var customerId = $"cust-{Guid.NewGuid():N}"[..12];
        if (!_idsByName.TryAdd(name, customerId))
            throw new ConflictException($"Customer with name '{name}' already exists.");

        var customer = new Customer
        {
            Id = customerId,
            Name = name,
            Tier = parsedTier,
            DataResidency = dataResidency.ToLowerInvariant(),
            DeploymentModel = deploymentModel.ToLowerInvariant(),
            OwnerUpn = normalizedOwnerUpn,
            CreatedAt = _time.GetUtcNow(),
        };

        _customers[customer.Id] = customer;
        return customer;
    }

    public async Task<OnboardingResult> OnboardAsync(string customerId, string? region = null, CancellationToken ct = default)
    {
        using var customerLock = await _customerLocks.AcquireAsync(customerId, ct);

        if (!_customers.TryGetValue(customerId, out var existing))
            throw new NotFoundException($"Customer '{customerId}' not found.");

        if (existing.IsOnboarded)
            throw new ConflictException($"Customer '{customerId}' is already onboarded.");

        var cellRegion = string.IsNullOrWhiteSpace(region) ? MapDataResidencyToRegion(existing.DataResidency) : region;
        var tier = existing.Tier.ToString().ToLowerInvariant();

        var cell = await _cellService.AssignAsync(customerId, cellRegion, tier, ct);

        var updated = existing with { OnboardedAt = _time.GetUtcNow() };
        if (!_customers.TryUpdate(customerId, updated, existing))
        {
            // The customer went away while its CELL was assigned (a demo scenario switch clears every store).
            await _cellService.DeleteAsync(cell.Id, CancellationToken.None);
            throw new ConflictException($"Customer '{customerId}' changed while it was being onboarded. Try again.");
        }

        return new OnboardingResult(updated, cell);
    }

    public async Task<Customer> UpdateAsync(string customerId, string? name = null, string? tier = null, CancellationToken ct = default)
    {
        if (name is not null)
            CustomerValidation.ValidateName(name);

        RecoveryTier? parsedTier = null;
        if (tier is not null)
        {
            parsedTier = EnumNames.TryParse<RecoveryTier>(tier, out var t)
                ? t
                : throw new ArgumentException($"Invalid recovery tier: '{tier}'. Valid values: Bronze, Silver, Gold.");
        }

        using var customerLock = await _customerLocks.AcquireAsync(customerId, ct);

        if (!_customers.TryGetValue(customerId, out var existing))
            throw new NotFoundException($"Customer '{customerId}' not found.");

        // Validate name uniqueness if changing: claim the new name before giving up the old one.
        var renaming = name is not null && !name.Equals(existing.Name, StringComparison.OrdinalIgnoreCase);
        if (renaming && !_idsByName.TryAdd(name!, customerId))
            throw new ConflictException($"Customer with name '{name}' already exists.");

        var updated = existing with
        {
            Name = name ?? existing.Name,
            Tier = parsedTier ?? existing.Tier,
        };
        if (!_customers.TryUpdate(customerId, updated, existing))
        {
            if (renaming)
                _idsByName.TryRemove(KeyValuePair.Create(name!, customerId));
            throw new NotFoundException($"Customer '{customerId}' not found.");
        }

        if (renaming)
            _idsByName.TryRemove(KeyValuePair.Create(existing.Name, customerId));
        return updated;
    }

    public async Task DeleteAsync(string customerId, CancellationToken ct = default)
    {
        using var customerLock = await _customerLocks.AcquireAsync(customerId, ct);

        if (!_customers.TryGetValue(customerId, out var existing))
            throw new NotFoundException($"Customer '{customerId}' not found.");

        var cells = await _cellService.ListAsync(ct: ct);
        if (cells.Any(c => c.CustomerId == customerId))
            throw new BusinessRuleException($"Customer '{customerId}' still has CELLs; delete them first.");

        if (_customers.TryRemove(customerId, out _))
            _idsByName.TryRemove(KeyValuePair.Create(existing.Name, customerId));
    }

    /// <summary>Seed a customer from external data.</summary>
    internal void SeedCustomer(Customer customer)
    {
        _customers[customer.Id] = customer;
        _idsByName[customer.Name] = customer.Id;
    }

    /// <summary>Clear all seeded customers (used by scenario switching).</summary>
    internal void ClearSeed()
    {
        _customers.Clear();
        _idsByName.Clear();
    }

    private static string MapDataResidencyToRegion(string dataResidency) => dataResidency.ToLowerInvariant() switch
    {
        "us" => "eastus2",
        "eu" => "westeurope",
        "uk" => "uksouth",
        "apac" => "southeastasia",
        "au" => "australiaeast",
        _ => "eastus2",
    };
}
