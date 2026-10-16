using Azure;
using Azure.ResourceManager;
using Azure.ResourceManager.ContainerRegistry;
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
/// unavailable on Basic / Standard). The control-plane's partner-registration
/// flow is responsible for fast-failing when the registry is not Premium.
///
/// Layer: data-access. No business rules — call sites (catalog / partner
/// registration service) own validation orchestration; this class only
/// translates a <see cref="PartnerId"/> into an ARM call.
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

        var scopeMaps = GetScopeMapCollection();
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
        var scopeMaps = GetScopeMapCollection();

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

    private ScopeMapCollection GetScopeMapCollection()
    {
        var registryId = ContainerRegistryResource.CreateResourceIdentifier(
            _options.SubscriptionId,
            _options.ResourceGroupName,
            _options.RegistryName);
        var registry = _arm.GetContainerRegistryResource(registryId);
        return registry.GetScopeMaps();
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Ensuring ACR scope map {ScopeMap} on registry {Registry} for partner {PartnerId}.")]
    private partial void LogEnsuringScopeMap(string scopeMap, string registry, string partnerId);

    [LoggerMessage(Level = LogLevel.Information, Message = "Deleted ACR scope map {ScopeMap} on registry {Registry}.")]
    private partial void LogScopeMapDeleted(string scopeMap, string registry);
}
