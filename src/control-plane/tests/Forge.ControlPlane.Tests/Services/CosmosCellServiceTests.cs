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
/// Contract tests for architecture policy CELL persistence. The registry document is durable, so a second service host can
/// resolve a cell's partition and regional capacity without process-local counters or indexes.
/// </summary>
public sealed class CosmosCellServiceTests
{
    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));
    private readonly Mock<ICustomerService> _customers = new(MockBehavior.Strict);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ACellWrittenByOneHost_IsVisibleToAnotherHost()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();

        var created = await firstHost.CreateAsync(
            "cust-1",
            "EastUS2",
            CellType.ValidationTwin,
            "XLarge",
            Ct);

        Assert.Equal(created, await secondHost.GetByIdAsync(created.Id, Ct));
        Assert.Equal(created, Assert.Single(await secondHost.ListAsync(ct: Ct)));
        var document = Assert.IsType<CosmosCellDocument>(
            _cosmos.Created.Single(item => item is CosmosCellDocument cell && cell.Kind == CosmosCellDocument.CellKind));
        Assert.Equal(created.CustomerId, document.CustomerId);
    }

    [Fact]
    public async Task Capacity_IsSharedAcrossHosts_AndAFullRegionUsesItsPair()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();
        for (var index = 0; index < 50; index++)
        {
            await (index % 2 == 0 ? firstHost : secondHost).CreateAsync(
                "cust-1",
                "eastus2",
                CellType.ValidationTwin,
                "standard",
                Ct);
        }

        var assigned = await secondHost.AssignAsync("cust-1", "eastus2", "silver", Ct);
        var primaryCapacity = await firstHost.GetCapacityAsync("eastus2", Ct);
        var fallbackCapacity = await firstHost.GetCapacityAsync(CellRegions.PairOf("eastus2"), Ct);

        Assert.Equal(CellRegions.PairOf("eastus2"), assigned.Region);
        Assert.Equal((50, 0), (primaryCapacity.Used, primaryCapacity.Available));
        Assert.Equal((1, 49), (fallbackCapacity.Used, fallbackCapacity.Available));
    }

    [Fact]
    public async Task Pairing_UpdatesBothCellsAndIsVisibleToAnotherHost()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var primary = await firstHost.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);

        var secondary = await firstHost.PairAsync(primary.Id, "westus3", "active-passive", Ct);
        var storedPrimary = await secondHost.GetByIdAsync(primary.Id, Ct);
        var storedSecondary = await secondHost.GetByIdAsync(secondary.Id, Ct);

        Assert.Equal((secondary.Id, "westus3", "active-passive"), (storedPrimary!.PairedCellId, storedPrimary.PairedRegion, storedPrimary.PairingMode));
        Assert.Equal((primary.Id, "eastus2", "active-passive"), (storedSecondary!.PairedCellId, storedSecondary.PairedRegion, storedSecondary.PairingMode));
    }

    [Fact]
    public async Task TwoHostsCannotPairOnePrimaryTwice()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var primary = await firstHost.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);

        var results = await Task.WhenAll(
            TryPair(firstHost, primary.Id, "westus3"),
            TryPair(secondHost, primary.Id, "westus3"));

        Assert.Single(results, result => result);
        Assert.Equal(2, (await firstHost.ListAsync(ct: Ct)).Count());
        Assert.Equal(1, (await firstHost.GetCapacityAsync("westus3", Ct)).Used);
    }

    [Fact]
    public async Task AssessHealthAndFailover_AreDurableAcrossHosts()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var primary = await firstHost.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var secondary = await firstHost.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct);

        var score = await firstHost.AssessHealthAsync(primary.Id, Ct);
        var failover = await firstHost.FailoverAsync(primary.Id, "test incident", Ct);

        var failed = await secondHost.GetByIdAsync(primary.Id, Ct);
        var activated = await secondHost.GetByIdAsync(secondary.Id, Ct);
        Assert.Equal(score, failed!.HealthScore);
        Assert.NotNull(failed.LastHealthCheck);
        Assert.Equal(CellStatus.Failed, failed.Status);
        Assert.Equal(CellStatus.Active, activated!.Status);
        Assert.Contains(secondary.Id, failover.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public async Task CancellationAfterPrimaryFailoverCommit_RollsBackThePrimaryStatus()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var secondary = await service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterReplace = item => item is CosmosCellDocument { Status: CellStatus.Failed }
            ? new OperationCanceledException("primary failover response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.FailoverAsync(primary.Id, "test incident", cancellation.Token));

        Assert.Equal(primary.Status, (await service.GetByIdAsync(primary.Id, CancellationToken.None))!.Status);
        Assert.Equal(secondary.Status, (await service.GetByIdAsync(secondary.Id, CancellationToken.None))!.Status);
    }

    [Fact]
    public async Task APostCommitSecondaryFailoverReadBackOutage_DoesNotRollBackThePrimary()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var secondary = await service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct);
        var partition = new PartitionKey(primary.CustomerId);
        var committed = false;
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is CosmosCellDocument cell && cell.Id == secondary.Id && cell.Status == CellStatus.Active)
            {
                committed = true;
                return new IOException("secondary failover response was lost after commit");
            }

            return null;
        };
        _cosmos.BeforeRead = (readPartition, id) =>
        {
            if (committed && readPartition.Equals(partition) && id == secondary.Id)
            {
                throw new IOException("secondary failover read-back unavailable");
            }
        };

        await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.FailoverAsync(primary.Id, "test incident", Ct));

        Assert.Equal(CellStatus.Failed, _cosmos.Peek<CosmosCellDocument>(partition, primary.Id)!.Status);
        Assert.Equal(CellStatus.Active, _cosmos.Peek<CosmosCellDocument>(partition, secondary.Id)!.Status);
    }

    [Fact]
    public async Task Delete_ReleasesThePersistedCapacitySlot()
    {
        SetupCustomer("cust-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var cell = await firstHost.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        await secondHost.DeleteAsync(cell.Id, Ct);

        Assert.Null(await firstHost.GetByIdAsync(cell.Id, Ct));
        Assert.Equal((50, 0), ((await firstHost.GetCapacityAsync("eastus2", Ct)).Available, (await firstHost.GetCapacityAsync("eastus2", Ct)).Used));
    }

    [Fact]
    public async Task CancellationAfterCellCommit_PreservesTheCellAndCapacity()
    {
        SetupCustomer("cust-1");
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosCellDocument { Kind: CosmosCellDocument.CellKind }
            ? new OperationCanceledException("request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", token.Token));

        Assert.Single(await service.ListAsync(ct: CancellationToken.None));
        Assert.Equal(1, (await service.GetCapacityAsync("eastus2", CancellationToken.None)).Used);
    }

    [Fact]
    public async Task ACapacityRegistryCommitWithLostResponse_IsReusedForTheCellWrite()
    {
        SetupCustomer("cust-1");
        _cosmos.FailureAfterCreate = item => item is CosmosCellDocument { Kind: CosmosCellDocument.RegistryKind }
            ? new IOException("registry response was lost after commit")
            : null;
        var service = NewService();

        var cell = await service.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        Assert.Equal(cell, await service.GetByIdAsync(cell.Id, Ct));
        Assert.Equal(1, (await service.GetCapacityAsync("eastus2", Ct)).Used);
    }

    [Fact]
    public async Task ACapacityRegistryLostResponse_PreservesAnUnrelatedConcurrentReservation()
    {
        SetupCustomer("cust-1");
        var registryPartition = new PartitionKey(CosmosCellDocument.RegistryPartition);
        _cosmos.Put(
            registryPartition,
            CosmosCellDocument.RegistryId,
            CosmosCellDocument.NewRegistry().WithReservation(
                new CosmosCellReservation("cell-existing", "cust-existing", "eastus2")));
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is not CosmosCellDocument { Kind: CosmosCellDocument.RegistryKind })
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosCellDocument>(registryPartition, CosmosCellDocument.RegistryId)!;
            _cosmos.Put(
                registryPartition,
                CosmosCellDocument.RegistryId,
                current.WithReservation(new CosmosCellReservation("cell-concurrent", "cust-concurrent", "westus3")));
            return new IOException("registry response was lost after commit");
        };

        var cell = await NewService().CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        var registry = _cosmos.Peek<CosmosCellDocument>(registryPartition, CosmosCellDocument.RegistryId)!;
        Assert.Equal("cust-1", registry.Cells[cell.Id].CustomerId);
        Assert.True(registry.Cells.ContainsKey("cell-concurrent"));
    }

    [Fact]
    public async Task ACommitThenTimeout_ReadsBackTheCellAndKeepsItsCapacityReservation()
    {
        SetupCustomer("cust-1");
        _cosmos.FailureAfterCreate = item => item is CosmosCellDocument { Kind: CosmosCellDocument.CellKind }
            ? new IOException("response was lost after commit")
            : null;

        var cell = await NewService().CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        Assert.Equal(cell, await NewService().GetByIdAsync(cell.Id, Ct));
        Assert.Equal(1, (await NewService().GetCapacityAsync("eastus2", Ct)).Used);
    }

    [Fact]
    public async Task CancellationAfterPrimaryPairCommit_RollsBackTheUncreatedSecondary()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterReplace = item => item is CosmosCellDocument { PairedCellId: not null }
            ? new OperationCanceledException("primary pairing response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, cancellation.Token));

        Assert.Null((await service.GetByIdAsync(primary.Id, CancellationToken.None))!.PairedCellId);
        Assert.Equal(0, (await service.GetCapacityAsync("westus3", CancellationToken.None)).Used);
        Assert.Single(await service.ListAsync(ct: CancellationToken.None));
    }

    [Fact]
    public async Task APostCommitPairingReadBackOutage_RetainsTheDurableCapacityClaim()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var partition = new PartitionKey(primary.CustomerId);
        var committed = false;
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is CosmosCellDocument { PairedCellId: not null })
            {
                committed = true;
                return new IOException("pairing response was lost after commit");
            }

            return null;
        };
        _cosmos.BeforeRead = (readPartition, id) =>
        {
            if (committed && readPartition.Equals(partition) && id == primary.Id)
            {
                throw new IOException("pairing read-back unavailable");
            }
        };

        await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct));

        var persisted = _cosmos.Peek<CosmosCellDocument>(partition, primary.Id)!;
        var registry = _cosmos.Peek<CosmosCellDocument>(
            new PartitionKey(CosmosCellDocument.RegistryPartition),
            CosmosCellDocument.RegistryId)!;
        Assert.NotNull(persisted.PairedCellId);
        Assert.True(registry.Cells.ContainsKey(persisted.PairedCellId));
    }

    [Fact]
    public async Task ALostPairingResponse_AcceptsAnUnrelatedConcurrentCellUpdate()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var partition = new PartitionKey(primary.CustomerId);
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is not CosmosCellDocument { Kind: CosmosCellDocument.CellKind, PairedCellId: not null })
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosCellDocument>(partition, primary.Id)!;
            _cosmos.Put(partition, primary.Id, current with { PartnerName = "concurrent-partner" });
            return new IOException("pairing response was lost after commit");
        };

        var secondary = await service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct);

        var persisted = await service.GetByIdAsync(primary.Id, Ct);
        Assert.Equal(secondary.Id, persisted!.PairedCellId);
        Assert.Equal("concurrent-partner", persisted.PartnerName);
        Assert.Equal(1, (await service.GetCapacityAsync("westus3", Ct)).Used);
    }

    [Fact]
    public async Task AVerificationOutageAfterBothPairingWrites_RetainsTheCommittedPair()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var partition = new PartitionKey(primary.CustomerId);
        var secondaryCreated = false;
        var verificationFailurePending = false;
        _cosmos.FailureAfterCreate = item =>
        {
            if (item is CosmosCellDocument { Kind: CosmosCellDocument.CellKind, PairedCellId: not null } secondary
                && secondary.PairedCellId == primary.Id)
            {
                secondaryCreated = true;
                verificationFailurePending = true;
            }

            return null;
        };
        _cosmos.BeforeRead = (readPartition, id) =>
        {
            if (secondaryCreated
                && verificationFailurePending
                && readPartition.Equals(partition)
                && id == primary.Id)
            {
                verificationFailurePending = false;
                throw new IOException("pair verification unavailable");
            }
        };

        await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct));

        var persistedPrimary = _cosmos.Peek<CosmosCellDocument>(partition, primary.Id)!;
        Assert.NotNull(persistedPrimary.PairedCellId);
        Assert.NotNull(_cosmos.Peek<CosmosCellDocument>(partition, persistedPrimary.PairedCellId));
        var registry = _cosmos.Peek<CosmosCellDocument>(
            new PartitionKey(CosmosCellDocument.RegistryPartition),
            CosmosCellDocument.RegistryId)!;
        Assert.True(registry.Cells.ContainsKey(persistedPrimary.PairedCellId));
    }

    [Fact]
    public async Task ACommittedSecondaryWithLostResponse_IsReturnedWithoutRollingBackPairing()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        _cosmos.FailureAfterCreate = item => item is CosmosCellDocument { Kind: CosmosCellDocument.CellKind }
            ? new IOException("secondary response was lost after commit")
            : null;

        var secondary = await service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct);

        Assert.Equal(secondary, await service.GetByIdAsync(secondary.Id, Ct));
        Assert.Equal(secondary.Id, (await service.GetByIdAsync(primary.Id, Ct))!.PairedCellId);
        Assert.Equal(1, (await service.GetCapacityAsync("westus3", Ct)).Used);
    }

    [Fact]
    public async Task CancellationAfterDelete_ReleasesCapacity()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var cell = await service.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterDelete = item => item is CosmosCellDocument { Kind: CosmosCellDocument.CellKind }
            ? new OperationCanceledException("delete response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => service.DeleteAsync(cell.Id, cancellation.Token));

        Assert.Null(await service.GetByIdAsync(cell.Id, CancellationToken.None));
        Assert.Equal(0, (await service.GetCapacityAsync("eastus2", CancellationToken.None)).Used);
    }

    [Fact]
    public async Task AStaleDelete_IsRefusedInsteadOfDeletingAConcurrentUpdate()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var cell = await service.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var partition = new PartitionKey(cell.CustomerId);
        var updates = 0;
        _cosmos.BeforeDelete = (deletePartition, id) =>
        {
            if (!deletePartition.Equals(partition) || id != cell.Id)
            {
                return;
            }

            updates++;
            var current = _cosmos.Peek<CosmosCellDocument>(partition, cell.Id)!;
            _cosmos.Put(partition, cell.Id, current with { PartnerName = $"writer-{updates}" });
        };

        await Assert.ThrowsAsync<ConflictException>(() => service.DeleteAsync(cell.Id, Ct));

        Assert.NotNull(await service.GetByIdAsync(cell.Id, Ct));
        Assert.Equal(3, _cosmos.DeleteETags.Count);
        Assert.All(_cosmos.DeleteETags, etag => Assert.NotNull(etag));
    }

    [Fact]
    public async Task ACellStoreOutage_IsUnavailable_AndDoesNotCreateCapacity()
    {
        SetupCustomer("cust-1");
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosCellDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(new IOException("Cosmos endpoint is unavailable."));
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct));

        Assert.Equal("The CELL store is unavailable. Try again later.", refusal.Message);
        Assert.Equal(0, (await service.GetCapacityAsync("eastus2", Ct)).Used);
    }

    [Fact]
    public async Task ASecondaryCreateOutage_RollsBackPairingAndCapacity()
    {
        SetupCustomer("cust-1");
        var service = NewService();
        var primary = await service.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);
        var failure = new IOException("secondary CELL create failed");
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosCellDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.PairAsync(primary.Id, "westus3", PairingModes.ActivePassive, Ct));

        Assert.Same(failure, refusal.InnerException);
        Assert.Null((await service.GetByIdAsync(primary.Id, Ct))!.PairedCellId);
        Assert.Equal(0, (await service.GetCapacityAsync("westus3", Ct)).Used);
    }

    private CosmosCellService NewService() => new(
        new CosmosRepository(_ => _cosmos.Container.Object),
        _clock,
        () => _customers.Object);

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

    private static async Task<bool> TryPair(CosmosCellService service, string cellId, string region)
    {
        try
        {
            await service.PairAsync(cellId, region, "active-passive", Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }
}
