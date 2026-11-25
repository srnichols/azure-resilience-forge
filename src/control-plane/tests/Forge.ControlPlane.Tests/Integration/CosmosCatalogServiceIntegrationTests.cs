using System.Net;
using System.Runtime.CompilerServices;
using Azure.Identity;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Azure.Cosmos;
using Xunit;

namespace Forge.ControlPlane.Tests.Integration;

/// <summary>
/// Custom <see cref="FactAttribute"/> that skips the test when the
/// <c>COSMOS_ENDPOINT</c> environment variable is missing — i.e. the test only
/// runs when a real Cosmos account is available and the caller has set up
/// <see cref="DefaultAzureCredential"/> (e.g. <c>az login</c>).
/// </summary>
public sealed class CosmosIntegrationFactAttribute : FactAttribute
{
    public CosmosIntegrationFactAttribute(
        [CallerFilePath] string? sourceFilePath = null,
        [CallerLineNumber] int sourceLineNumber = -1)
        : base(sourceFilePath, sourceLineNumber)
    {
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("COSMOS_ENDPOINT")))
        {
            Skip = "Set COSMOS_ENDPOINT (e.g. https://cosmos-forge-dev-kerw7n.documents.azure.com:443/) and run 'az login' to enable this integration test.";
        }
    }
}

/// <summary>
/// Live-Cosmos integration test for <see cref="CosmosCatalogService"/>.
/// Exercises the partner + module lifecycle against a real Azure Cosmos account
/// using <see cref="DefaultAzureCredential"/> (no connection strings, no shared keys).
/// </summary>
/// <remarks>
/// To run locally:
/// <code>
/// az login
/// $env:COSMOS_ENDPOINT      = "https://cosmos-forge-dev-kerw7n.documents.azure.com:443/"
/// $env:COSMOS_DATABASE_NAME = "forge-control-plane"   # optional
/// dotnet test src/control-plane/tests/Forge.ControlPlane.Tests --filter "FullyQualifiedName~Integration"
/// </code>
/// </remarks>
[Trait("Category", "Integration")]
public sealed class CosmosCatalogServiceIntegrationTests : IAsyncLifetime
{
    private static readonly string TestRunId = $"itest-{Guid.NewGuid():N}"[..16];

    private CosmosContainerFactory _factory = null!;
    private CosmosRepository _repo = null!;
    private CosmosCatalogService _service = null!;

    private string? _createdPartnerId;
    private string? _createdModuleId;

    public async ValueTask InitializeAsync()
    {
        var endpoint = Environment.GetEnvironmentVariable("COSMOS_ENDPOINT");
        if (string.IsNullOrWhiteSpace(endpoint))
        {
            // Test will be skipped via CosmosIntegrationFactAttribute — leave fields null.
            return;
        }

        var databaseName = Environment.GetEnvironmentVariable("COSMOS_DATABASE_NAME") ?? "forge-control-plane";
        var tenantId = Environment.GetEnvironmentVariable("AZURE_TENANT_ID");

        var credentialOptions = new DefaultAzureCredentialOptions();
        if (!string.IsNullOrWhiteSpace(tenantId))
        {
            credentialOptions.TenantId = tenantId;
        }

        var client = new CosmosClient(
            endpoint,
            new DefaultAzureCredential(credentialOptions),
            new CosmosClientOptions
            {
                SerializerOptions = new CosmosSerializationOptions
                {
                    PropertyNamingPolicy = CosmosPropertyNamingPolicy.CamelCase,
                },
            });

        // Provision only the 'catalogs' container — bypass full CosmosContainerFactory.InitializeAsync
        // to avoid touching unrelated containers whose partition keys may have drifted.
        var dbResponse = await client.CreateDatabaseIfNotExistsAsync(databaseName);
        await dbResponse.Database.CreateContainerIfNotExistsAsync(
            new ContainerProperties("catalogs", "/type"));

        // The factory owns the client from here on; DisposeAsync disposes it.
        _factory = new CosmosContainerFactory(client, databaseName);
        // Manually mark factory initialized via reflection on the private _database field — the
        // public InitializeAsync would attempt to (re)create all 7 containers and trip on drift.
        var dbField = typeof(CosmosContainerFactory).GetField(
            "_database",
            System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)
            ?? throw new InvalidOperationException("CosmosContainerFactory._database field not found");
        dbField.SetValue(_factory, dbResponse.Database);

        _repo = new CosmosRepository(_factory);
        _service = new CosmosCatalogService(_repo, TimeProvider.System, new InMemoryPartnerAcrProvisioner());
    }

    public async ValueTask DisposeAsync()
    {
        if (_factory is null) return;

        // Best-effort cleanup of test artifacts.
        try
        {
            var container = _factory.GetContainer("catalogs");
            if (_createdModuleId is not null)
            {
                await container.DeleteItemAsync<object>(_createdModuleId, new PartitionKey("module"));
            }
            if (_createdPartnerId is not null)
            {
                await container.DeleteItemAsync<object>(_createdPartnerId, new PartitionKey("partner"));
            }
        }
        catch (CosmosException)
        {
            // Cleanup is best-effort — a failed test may have prevented creation.
        }

        await _factory.DisposeAsync();
    }

    [CosmosIntegrationFact]
    public async Task PartnerLifecycle_RegisterGetSuspendReactivate_RoundTripsThroughCosmos()
    {
        // Register
        var registered = await _service.RegisterPartnerAsync(
            name: $"Integration Test Partner {TestRunId}",
            tier: "preview",
            contactEmail: $"{TestRunId}@example.com",
            notes: "Created by CosmosCatalogServiceIntegrationTests");
        _createdPartnerId = registered.Id;

        Assert.NotNull(registered.Id);
        Assert.Equal("active", registered.Status);

        // Get
        var fetched = await _service.GetPartnerAsync(registered.Id);
        Assert.NotNull(fetched);
        Assert.Equal(registered.Name, fetched!.Name);
        Assert.Equal(registered.ContactEmail, fetched.ContactEmail);

        // List should include it
        var all = await _service.ListPartnersAsync();
        Assert.Contains(all, p => p.Id == registered.Id);

        // Suspend
        var suspended = await _service.SuspendPartnerAsync(registered.Id);
        Assert.Equal("suspended", suspended.Status);

        // Reactivate
        var reactivated = await _service.ReactivatePartnerAsync(registered.Id);
        Assert.Equal("active", reactivated.Status);
    }

    [CosmosIntegrationFact]
    public async Task ModuleLifecycle_SubmitGetApproveReject_RoundTripsThroughCosmos()
    {
        // Need a partner first
        var partner = await _service.RegisterPartnerAsync(
            name: $"Integration Test Partner-Module {TestRunId}",
            tier: "preview",
            contactEmail: $"{TestRunId}-mod@example.com",
            notes: null);
        _createdPartnerId = partner.Id;

        // Submit module
        var module = await _service.SubmitModuleAsync(
            partnerId: partner.Id,
            name: "integration-test-module",
            version: "0.0.1",
            kind: "scanner",
            attachmentPoints: ["scan", "validate"],
            avmRef: null);
        _createdModuleId = module.Id;

        Assert.NotNull(module.Id);
        Assert.Equal("submitted", module.ReviewStatus);
        Assert.Equal(partner.Id, module.PartnerId);

        // Get
        var fetched = await _service.GetModuleAsync(module.Id);
        Assert.NotNull(fetched);
        Assert.Equal(module.Name, fetched!.Name);

        // List filtered by partner
        var byPartner = await _service.ListModulesAsync(partner.Id);
        Assert.Contains(byPartner, m => m.Id == module.Id);

        // Approve
        var approved = await _service.ApproveModuleAsync(module.Id, reviewNotes: "Looks good");
        Assert.Equal("approved", approved.ReviewStatus);
        Assert.NotNull(approved.ReviewedAt);
        Assert.Equal("Looks good", approved.ReviewNotes);
    }

    [CosmosIntegrationFact]
    public async Task CatalogRules_AndETagConcurrency_HoldAgainstRealCosmos()
    {
        var partner = await _service.RegisterPartnerAsync(
            name: $"Integration Rules Partner {TestRunId}",
            tier: "preview",
            contactEmail: $"{TestRunId}-rules@example.com",
            notes: null);
        _createdPartnerId = partner.Id;

        // A suspended partner can't submit; once it is reactivated it can.
        await _service.SuspendPartnerAsync(partner.Id);
        await Assert.ThrowsAsync<BusinessRuleException>(() =>
            _service.SubmitModuleAsync(partner.Id, "rules-module", "0.0.1", "scanner", ["scan"], avmRef: null));
        await _service.ReactivatePartnerAsync(partner.Id);
        var module = await _service.SubmitModuleAsync(partner.Id, "rules-module", "0.0.1", "scanner", ["scan"], avmRef: null);
        _createdModuleId = module.Id;

        // A module is decided once: the same decision again keeps the first reviewer's notes, the opposite one is refused.
        await _service.ApproveModuleAsync(module.Id, "first reviewer");
        var again = await _service.ApproveModuleAsync(module.Id, "second reviewer");
        Assert.Equal("first reviewer", again.ReviewNotes);
        await Assert.ThrowsAsync<ConflictException>(() => _service.RejectModuleAsync(module.Id, "changed my mind"));

        // Cosmos itself refuses an update that carries an out-of-date ETag (412); one with the current ETag is accepted.
        var modulePartition = new PartitionKey("module");
        var read = await _repo.GetWithETagAsync<CapabilityModule>("catalogs", module.Id, modulePartition);
        Assert.NotNull(read);
        await _repo.UpdateAsync("catalogs", module.Id, read.Item with { ReviewNotes = "someone else's edit" }, modulePartition, read.ETag);
        var stale = await Assert.ThrowsAsync<CosmosException>(() =>
            _repo.UpdateAsync("catalogs", module.Id, read.Item with { ReviewNotes = "lost update" }, modulePartition, read.ETag));
        Assert.Equal(HttpStatusCode.PreconditionFailed, stale.StatusCode);
    }
}
