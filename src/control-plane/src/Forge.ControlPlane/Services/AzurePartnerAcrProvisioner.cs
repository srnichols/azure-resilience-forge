using Azure;
using Azure.ResourceManager;
using Azure.ResourceManager.ContainerRegistry;
using Azure.ResourceManager.ContainerRegistry.Models;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Options that bind the Azure provisioner to a specific Premium Container
/// Registry. Sourced from environment variables / configuration in
/// <c>Program.cs</c>; the values originate from the
/// <c>control-plane.bicep</c> outputs.
/// </summary>
public sealed class PartnerAcrOptions
{
    public string SubscriptionId { get; set; } = string.Empty;
    public string ResourceGroupName { get; set; } = string.Empty;
    public string RegistryName { get; set; } = string.Empty;
}

/// <summary>
/// Azure SDK implementation of <see cref="IPartnerAcrProvisioner"/>. Creates
/// or deletes per-partner scope maps on a Premium Container Registry via
/// <c>Azure.ResourceManager.ContainerRegistry</c>. The scope-map shape
/// (name, actions, description) mirrors
/// <c>src/control-plane/infra/partner-acr-scope.bicep</c> verbatim — see
/// <see cref="PartnerId.BuildActions"/>.
///
/// Pre-requisite: the parent registry must be Premium (scope maps are
/// unavailable on Basic / Standard). <see cref="EnsureScopeMapAsync"/> reads the registry first and refuses with a
/// <see cref="BusinessRuleException"/> naming the SKU when it is not Premium, so a mis-set
/// <c>PartnerAcr:RegistryName</c> is reported as that rather than as an opaque ARM failure.
///
/// Layer: data-access. The only rule here is that precondition on the registry it is bound to; the call sites
/// (the catalog's partner registration) own the rest of the orchestration, and this class otherwise translates a
/// <see cref="PartnerId"/> into an ARM call.
/// </summary>
public sealed partial class AzurePartnerAcrProvisioner : IPartnerAcrProvisioner
{
    private readonly ArmClient _arm;
    private readonly PartnerAcrOptions _options;
    private readonly ILogger<AzurePartnerAcrProvisioner> _log;

    public AzurePartnerAcrProvisioner(
        ArmClient arm,
        IOptions<PartnerAcrOptions> options,
        ILogger<AzurePartnerAcrProvisioner> log)
    {
        _arm = arm ?? throw new ArgumentNullException(nameof(arm));
        _options = options?.Value ?? throw new ArgumentNullException(nameof(options));
        _log = log;

        if (string.IsNullOrWhiteSpace(_options.SubscriptionId)
            || string.IsNullOrWhiteSpace(_options.ResourceGroupName)
            || string.IsNullOrWhiteSpace(_options.RegistryName))
        {
            throw new InvalidOperationException(
                "PartnerAcrOptions requires SubscriptionId, ResourceGroupName, and RegistryName.");
        }
    }

    public async Task<ScopeMapResult> EnsureScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        PartnerId.Validate(partnerId);

        var name = PartnerId.ScopeMapName(partnerId);
        var actions = PartnerId.BuildActions(partnerId);
        var prefix = PartnerId.RepositoryPrefix(partnerId);

        var registry = GetRegistry();
        var registryData = (await registry.GetAsync(ct).ConfigureAwait(false)).Value.Data;
        RequirePremium(registryData.Sku?.Name, _options.RegistryName);

        var scopeMaps = registry.GetScopeMaps();
        var data = new ScopeMapData
        {
            Description = $"Forge partner scope map — restricts pull/push to {prefix}/*",
        };
        foreach (var action in actions)
        {
            data.Actions.Add(action);
        }

        LogEnsuringScopeMap(name, _options.RegistryName, partnerId);

        // CreateOrUpdate is idempotent; replays the same actions on subsequent
        // calls and is a no-op when the scope map already matches.
        var op = await scopeMaps
            .CreateOrUpdateAsync(WaitUntil.Completed, name, data, ct)
            .ConfigureAwait(false);

        var resource = op.Value;
        return new ScopeMapResult(
            ScopeMapId: resource.Id.ToString(),
            ScopeMapName: name,
            RepositoryPrefix: prefix,
            Actions: actions);
    }

    public async Task<bool> DeleteScopeMapAsync(string partnerId, CancellationToken ct = default)
    {
        PartnerId.Validate(partnerId);

        var name = PartnerId.ScopeMapName(partnerId);
        var scopeMaps = GetRegistry().GetScopeMaps();

        try
        {
            var existing = await scopeMaps.GetAsync(name, ct).ConfigureAwait(false);
            await existing.Value
                .DeleteAsync(WaitUntil.Completed, cancellationToken: ct)
                .ConfigureAwait(false);

            LogScopeMapDeleted(name, _options.RegistryName);

            return true;
        }
        catch (RequestFailedException ex) when (ex.Status == 404)
        {
            return false;
        }
    }

    /// <summary>
    /// Scope maps exist only on a Premium registry. Refusing here, with the SKU in the message, tells an administrator
    /// what is wrong when <c>PartnerAcr:RegistryName</c> points at a Basic or Standard registry.
    /// </summary>
    /// <exception cref="BusinessRuleException">The registry is not Premium.</exception>
    internal static void RequirePremium(ContainerRegistrySkuName? sku, string registryName)
    {
        if (sku != ContainerRegistrySkuName.Premium)
        {
            var actual = sku?.ToString() ?? "of an unknown SKU";
            throw new BusinessRuleException(
                $"Registry '{registryName}' is {actual}; per-partner scope maps need a Premium registry.");
        }
    }

    private ContainerRegistryResource GetRegistry()
    {
        var registryId = ContainerRegistryResource.CreateResourceIdentifier(
            _options.SubscriptionId,
            _options.ResourceGroupName,
            _options.RegistryName);
        return _arm.GetContainerRegistryResource(registryId);
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Ensuring ACR scope map {ScopeMap} on registry {Registry} for partner {PartnerId}.")]
    private partial void LogEnsuringScopeMap(string scopeMap, string registry, string partnerId);

    [LoggerMessage(Level = LogLevel.Information, Message = "Deleted ACR scope map {ScopeMap} on registry {Registry}.")]
    private partial void LogScopeMapDeleted(string scopeMap, string registry);
}
