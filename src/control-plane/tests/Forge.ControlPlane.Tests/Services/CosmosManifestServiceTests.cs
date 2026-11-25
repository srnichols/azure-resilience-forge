using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Persistence and cross-host publication contract for manifests migrated by architecture policy.
/// </summary>
public sealed class CosmosManifestServiceTests
{
    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));
    private readonly Mock<ICustomerService> _customers = new(MockBehavior.Strict);
    private readonly Mock<IManifestSigner> _signer = new(MockBehavior.Strict);
    private readonly Mock<IManifestSealStore> _seals = new(MockBehavior.Strict);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task AManifestWrittenByOneHost_IsVisibleToAnotherHost()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();

        var manifest = await firstHost.CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", Ct);

        Assert.Equal(manifest, await secondHost.GetByIdAsync(manifest.Id, Ct));
        var validation = System.Text.Json.JsonSerializer.SerializeToElement(await secondHost.ValidateAsync(manifest.Id, Ct));
        Assert.True(validation.GetProperty("IsValid").GetBoolean());
        var persisted = Assert.IsType<CosmosManifestDocument>(
            _cosmos.Created.Single(item => item is CosmosManifestDocument document && document.Kind == CosmosManifestDocument.ManifestKind));
        Assert.Equal(manifest.CustomerId, persisted.CustomerId);
    }

    [Fact]
    public async Task ScanValidationAndResolution_MatchTheDemoContractInCosmosMode()
    {
        SetupCustomer("cust-1");
        var catalog = ScanCatalogService.FromDefaultDirectory();
        var service = NewService(catalog);
        var yaml = $$"""
            recovery:
              mode: full
            spec:
              modules:
                defender-storage-scan:
                  enabled: false
            """;

        var manifest = await service.CreateAsync("cust-1", "Scan plan", yaml, Ct);
        var profile = await service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct);
        var entry = profile.Entries.Single(item => item.Id == "defender-storage-scan");

        Assert.True(manifest.IsValid);
        Assert.Equal(ScanProfileSources.Overrides, profile.Source);
        Assert.False(entry.Enabled);
        Assert.Equal(ScanEntrySources.Override, entry.Source);
        Assert.False(entry.WillRun);

        var invalid = await service.CreateAsync(
            "cust-1",
            "Invalid scan plan",
            "recovery:\n  mode: full\nspec:\n  modules:\n    defender-storage-scn:\n      enabled: true\n      mode: gate",
            Ct);
        var validation = System.Text.Json.JsonSerializer.SerializeToElement(await service.ValidateAsync(invalid.Id, Ct));

        Assert.False(invalid.IsValid);
        Assert.False(validation.GetProperty("IsValid").GetBoolean());
        Assert.Contains("Unknown scan module", validation.GetProperty("Errors")[0].GetString());
    }

    [Fact]
    public async Task ResolveScanProfile_AnUnknownId_IsEchoedSafelyInCosmosMode()
    {
        var catalog = ScanCatalogService.FromDefaultDirectory();
        var hostile = new string('q', 100);

        var refusal = await Assert.ThrowsAsync<NotFoundException>(() =>
            NewService(catalog).ResolveScanProfileAsync(hostile, ScanCellTypes.Forensic, Ct));

        Assert.Equal($"Manifest '{new string('q', 64)}...' not found.", refusal.Message);
    }

    [Fact]
    public async Task TwoHostsCannotSealTheSameManifest()
    {
        SetupCustomer("cust-1");
        SetupSuccessfulPublication();
        var firstHost = NewService();
        var secondHost = NewService();
        var manifest = await firstHost.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);

        var outcomes = await Task.WhenAll(
            TryPublish(firstHost, manifest.Id),
            TryPublish(secondHost, manifest.Id));

        Assert.Single(outcomes, success => success);
        var stored = await firstHost.GetByIdAsync(manifest.Id, Ct);
        Assert.True(stored!.IsSealed);
        Assert.NotNull(stored.SealUri);
        _signer.Verify(signer => signer.SignAsync(It.IsAny<byte[]>(), It.IsAny<CancellationToken>()), Times.Once);
        _seals.Verify(seals => seals.SealAsync(
            manifest.Id,
            It.IsAny<byte[]>(),
            It.IsAny<SignResult>(),
            It.IsAny<CancellationToken>()), Times.Once);
    }

    [Fact]
    public async Task CancellationAfterManifestCommit_PreservesTheManifestAndPartition()
    {
        SetupCustomer("cust-1");
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosManifestDocument { Kind: CosmosManifestDocument.ManifestKind }
            ? new OperationCanceledException("request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", token.Token));

        var manifest = Assert.IsType<CosmosManifestDocument>(
            _cosmos.Created.Single(item => item is CosmosManifestDocument document && document.Kind == CosmosManifestDocument.ManifestKind));
        Assert.NotNull(await service.GetByIdAsync(manifest.Id, CancellationToken.None));
    }

    [Fact]
    public async Task APartitionRegistryCommitWithLostResponse_IsReusedForTheManifestWrite()
    {
        SetupCustomer("cust-1");
        var registryPartition = new PartitionKey(CosmosCustomerPartitionRegistryDocument.ManifestRegistryPartition);
        _cosmos.FailureAfterCreate = item =>
        {
            if (item is not CosmosCustomerPartitionRegistryDocument document
                || document.Id != CosmosCustomerPartitionRegistryDocument.ManifestRegistryId)
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosCustomerPartitionRegistryDocument>(
                registryPartition,
                CosmosCustomerPartitionRegistryDocument.ManifestRegistryId)!;
            _cosmos.Put(
                registryPartition,
                CosmosCustomerPartitionRegistryDocument.ManifestRegistryId,
                current.WithItem("manifest-concurrent", "cust-concurrent"));
            return new IOException("registry response was lost after commit");
        };

        var manifest = await NewService().CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", Ct);

        Assert.Equal(manifest, await NewService().GetByIdAsync(manifest.Id, Ct));
        var registry = _cosmos.Peek<CosmosCustomerPartitionRegistryDocument>(
            registryPartition,
            CosmosCustomerPartitionRegistryDocument.ManifestRegistryId)!;
        Assert.Equal("cust-concurrent", registry.Partitions["manifest-concurrent"]);
    }

    [Fact]
    public async Task ACommitThenTimeout_ReadsBackTheManifestAndKeepsItsPartition()
    {
        SetupCustomer("cust-1");
        _cosmos.FailureAfterCreate = item => item is CosmosManifestDocument { Kind: CosmosManifestDocument.ManifestKind }
            ? new IOException("response was lost after commit")
            : null;

        var manifest = await NewService().CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", Ct);

        Assert.Equal(manifest, await NewService().GetByIdAsync(manifest.Id, Ct));
    }

    [Fact]
    public async Task AFinalSealWriteWithLostResponse_ReadsBackThePublishedManifest()
    {
        SetupCustomer("cust-1");
        SetupSuccessfulPublication();
        var service = NewService();
        var manifest = await service.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);
        _cosmos.FailureAfterReplace = item => item is CosmosManifestDocument { IsSealed: true }
            ? new IOException("seal-state response was lost after commit")
            : null;

        var sealedManifest = await service.PublishAsync(manifest.Id, Ct);

        Assert.True(sealedManifest.IsSealed);
        Assert.NotNull(sealedManifest.SealUri);
        Assert.Equal(sealedManifest, await service.GetByIdAsync(manifest.Id, Ct));
    }

    [Fact]
    public async Task AnInvalidManifestNeverReachesTheSignerOrSealStore()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var manifest = await service.CreateAsync("cust-1", "Broken", "junk: true", Ct);

        await Assert.ThrowsAsync<BusinessRuleException>(() => service.PublishAsync(manifest.Id, Ct));

        _signer.Verify(signer => signer.SignAsync(It.IsAny<byte[]>(), It.IsAny<CancellationToken>()), Times.Never);
        _seals.Verify(seals => seals.SealAsync(
            It.IsAny<string>(), It.IsAny<byte[]>(), It.IsAny<SignResult>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public async Task AManifestStoreOutage_IsUnavailable_AndDoesNotLeaveARegistryEntry()
    {
        SetupCustomer("cust-1");
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosManifestDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(new IOException("Cosmos endpoint is unavailable."));
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", Ct));

        Assert.Equal("The manifest store is unavailable. Try again later.", refusal.Message);
        var registry = _cosmos.Peek<CosmosCustomerPartitionRegistryDocument>(
            new PartitionKey(CosmosCustomerPartitionRegistryDocument.ManifestRegistryPartition),
            CosmosCustomerPartitionRegistryDocument.ManifestRegistryId);
        Assert.NotNull(registry);
        Assert.Empty(registry.Partitions);
    }

    private CosmosManifestService NewService(IScanCatalogService? scanCatalog = null) => new(
        new CosmosRepository(_ => _cosmos.Container.Object),
        _signer.Object,
        _seals.Object,
        _clock,
        _customers.Object,
        scanCatalog);

    private void SetupCustomer(string customerId) =>
        _customers
            .Setup(customers => customers.GetByIdAsync(customerId, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Customer
            {
                Id = customerId,
                Name = "Contoso",
                Tier = RecoveryTier.Gold,
                DataResidency = "us",
                DeploymentModel = "saas-managed",
                CreatedAt = _clock.GetUtcNow(),
            });

    private void SetupSuccessfulPublication()
    {
        _signer
            .Setup(signer => signer.SignAsync(It.IsAny<byte[]>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new SignResult("signature", "ES256", "https://kv/keys/signing"));
        _seals
            .Setup(seals => seals.SealAsync(
                It.IsAny<string>(),
                It.IsAny<byte[]>(),
                It.IsAny<SignResult>(),
                It.IsAny<CancellationToken>()))
            .ReturnsAsync((string id, byte[] _, SignResult _, CancellationToken _) =>
                new SealResult($"blob://manifests/{id}", _clock.GetUtcNow()));
    }

    private static async Task<bool> TryPublish(CosmosManifestService service, string manifestId)
    {
        try
        {
            await service.PublishAsync(manifestId, Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }
}
