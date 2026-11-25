using System.Net;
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
/// Contract tests for the architecture policy customer migration. Two service instances share one fake Cosmos container so a
/// passing test proves process-local dictionaries are not the source of truth.
/// </summary>
public sealed class CosmosCustomerServiceTests
{
    private static readonly PartitionKey RegistryPartition = new(CosmosCustomerDocument.NameRegistryPartition);
    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));
    private readonly Mock<ICellService> _cells = new(MockBehavior.Strict);

    public CosmosCustomerServiceTests()
    {
        _cells
            .Setup(service => service.ListAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync([]);
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ACustomerWrittenByOneHost_IsVisibleToAnotherHost()
    {
        var firstHost = NewService();
        var secondHost = NewService();

        var created = await firstHost.CreateAsync(
            "Contoso",
            "Gold",
            "us",
            "saas-managed",
            "admin@contoso.example",
            Ct);

        var found = await secondHost.GetByIdAsync(created.Id, Ct);
        var listed = Assert.Single(await secondHost.ListAsync(Ct));

        Assert.Equal(created, found);
        Assert.Equal(created, listed);
        Assert.Equal(
            created.Id,
            Assert.IsType<CosmosCustomerDocument>(
                _cosmos.Created.Single(item => item is CosmosCustomerDocument document && document.Kind == CosmosCustomerDocument.CustomerKind)).CustomerId);
    }

    [Fact]
    public async Task TwoHosts_RefuseTheSameNameIgnoringCase()
    {
        var firstHost = NewService();
        var secondHost = NewService();

        await firstHost.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);

        var refusal = await Assert.ThrowsAsync<ConflictException>(() =>
            secondHost.CreateAsync("contoso", "Silver", "eu", "standalone-otc", "other@contoso.example", Ct));

        Assert.Equal("Customer with name 'contoso' already exists.", refusal.Message);
        Assert.Single(await secondHost.ListAsync(Ct));
    }

    [Fact]
    public async Task Update_UsesTheETagReadAndIsVisibleToASecondHost()
    {
        var firstHost = NewService();
        var secondHost = NewService();
        var customer = await firstHost.CreateAsync("Contoso", "Silver", "us", "saas-managed", "admin@contoso.example", Ct);
        var partition = new PartitionKey(customer.Id);
        var readEtag = _cosmos.ETagOf(partition, customer.Id);

        var updated = await firstHost.UpdateAsync(customer.Id, name: null, tier: "Gold", ct: Ct);

        Assert.Equal(("Contoso", RecoveryTier.Gold), (updated.Name, updated.Tier));
        Assert.Equal(updated, await secondHost.GetByIdAsync(customer.Id, Ct));
        Assert.Equal(readEtag, _cosmos.ReplaceETags.Single());
    }

    [Fact]
    public async Task AnETagRace_IsReappliedFromTheOtherWritersCustomer()
    {
        var firstHost = NewService();
        var secondHost = NewService();
        var customer = await firstHost.CreateAsync("Contoso", "Silver", "us", "saas-managed", "admin@contoso.example", Ct);
        var partition = new PartitionKey(customer.Id);
        var otherWriterRuns = true;
        _cosmos.BeforeReplace = (replacePartition, id) =>
        {
            if (otherWriterRuns && replacePartition.Equals(partition) && id == customer.Id)
            {
                otherWriterRuns = false;
                var stored = _cosmos.Peek<CosmosCustomerDocument>(partition, customer.Id)!;
                _cosmos.Put(partition, customer.Id, stored with { ContactEmail = "security@contoso.example" });
            }
        };

        var updated = await secondHost.UpdateAsync(customer.Id, tier: "Gold", ct: Ct);

        Assert.Equal("security@contoso.example", updated.ContactEmail);
        Assert.Equal(RecoveryTier.Gold, updated.Tier);
        Assert.Equal(2, _cosmos.ReplaceETags.Count(etag => etag is not null));
    }

    [Fact]
    public async Task CancellationDuringRenameReservation_ReleasesTheNewName()
    {
        var service = NewService();
        var customer = await service.CreateAsync(
            "Contoso",
            "Gold",
            "us",
            "saas-managed",
            "admin@contoso.example",
            Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterReplace = item => item is CosmosCustomerDocument registry
            && registry.NameOwners.ContainsKey("RENAMED")
                ? new OperationCanceledException("rename reservation response cancelled after commit", null, cancellation.Token)
                : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.UpdateAsync(customer.Id, name: "Renamed", ct: cancellation.Token));

        Assert.Equal("Contoso", (await service.GetByIdAsync(customer.Id, CancellationToken.None))!.Name);
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal(customer.Id, registry.NameOwners["CONTOSO"]);
        Assert.False(registry.NameOwners.ContainsKey("RENAMED"));
    }

    [Fact]
    public async Task APostCommitRenameReadBackOutage_RetainsTheDurableNameReservation()
    {
        var service = NewService();
        var customer = await service.CreateAsync(
            "Contoso",
            "Gold",
            "us",
            "saas-managed",
            "admin@contoso.example",
            Ct);
        var partition = new PartitionKey(customer.Id);
        var committed = false;
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is CosmosCustomerDocument { Kind: CosmosCustomerDocument.CustomerKind, Name: "Renamed" })
            {
                committed = true;
                return new IOException("rename response was lost after commit");
            }

            return null;
        };
        _cosmos.BeforeRead = (readPartition, id) =>
        {
            if (committed && readPartition.Equals(partition) && id == customer.Id)
            {
                throw new IOException("rename read-back unavailable");
            }
        };

        await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.UpdateAsync(customer.Id, name: "Renamed", ct: Ct));

        var persisted = _cosmos.Peek<CosmosCustomerDocument>(partition, customer.Id)!;
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal("Renamed", persisted.Name);
        Assert.Equal(customer.Id, registry.NameOwners["RENAMED"]);
        Assert.Equal(customer.Id, registry.NameOwners["CONTOSO"]);
    }

    [Fact]
    public async Task ALostRenameResponse_AcceptsAnUnrelatedConcurrentCustomerUpdate()
    {
        var service = NewService();
        var customer = await service.CreateAsync(
            "Contoso",
            "Gold",
            "us",
            "saas-managed",
            "admin@contoso.example",
            Ct);
        var partition = new PartitionKey(customer.Id);
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is not CosmosCustomerDocument { Kind: CosmosCustomerDocument.CustomerKind, Name: "Renamed" })
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosCustomerDocument>(partition, customer.Id)!;
            _cosmos.Put(partition, customer.Id, current with { ContactEmail = "concurrent@contoso.example" });
            return new IOException("rename response was lost after commit");
        };

        var updated = await service.UpdateAsync(customer.Id, name: "Renamed", ct: Ct);

        Assert.Equal("Renamed", updated.Name);
        Assert.Equal("concurrent@contoso.example", updated.ContactEmail);
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal(customer.Id, registry.NameOwners["RENAMED"]);
        Assert.False(registry.NameOwners.ContainsKey("CONTOSO"));
    }

    [Fact]
    public async Task Onboard_StoresTheTimestampAndIsVisibleToAnotherHost()
    {
        var firstHost = NewService();
        var secondHost = NewService();
        var customer = await firstHost.CreateAsync("Contoso", "Gold", "eu", "saas-managed", "admin@contoso.example", Ct);
        var cell = new Cell
        {
            Id = "cell-1",
            CustomerId = customer.Id,
            Region = "westeurope",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Provisioning,
            Size = CellSizes.Large,
            CreatedAt = _clock.GetUtcNow(),
        };
        _cells
            .Setup(service => service.AssignAsync(customer.Id, "westeurope", "gold", It.IsAny<CancellationToken>()))
            .ReturnsAsync(cell);

        var onboarded = await firstHost.OnboardAsync(customer.Id, ct: Ct);

        Assert.Equal(cell, onboarded.Cell);
        Assert.Equal(_clock.GetUtcNow(), onboarded.Customer.OnboardedAt);
        Assert.Equal(onboarded.Customer, await secondHost.GetByIdAsync(customer.Id, Ct));
    }

    [Fact]
    public async Task AnOnboardingUpdateWithLostResponse_DoesNotDeleteTheCommittedCell()
    {
        var service = NewService();
        var customer = await service.CreateAsync("Contoso", "Gold", "eu", "saas-managed", "admin@contoso.example", Ct);
        var cell = new Cell
        {
            Id = "cell-onboarded",
            CustomerId = customer.Id,
            Region = "westeurope",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Provisioning,
            Size = CellSizes.Large,
            CreatedAt = _clock.GetUtcNow(),
        };
        _cells
            .Setup(candidate => candidate.AssignAsync(customer.Id, "westeurope", "gold", It.IsAny<CancellationToken>()))
            .ReturnsAsync(cell);
        _cosmos.FailureAfterReplace = item => item is CosmosCustomerDocument { OnboardedAt: not null }
            ? new IOException("onboarding response was lost after commit")
            : null;

        var onboarded = await service.OnboardAsync(customer.Id, ct: Ct);

        Assert.True(onboarded.Customer.IsOnboarded);
        _cells.Verify(candidate => candidate.DeleteAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public async Task APostCommitOnboardingReadBackOutage_RetainsTheAssignedCell()
    {
        var service = NewService();
        var customer = await service.CreateAsync("Contoso", "Gold", "eu", "saas-managed", "admin@contoso.example", Ct);
        var cell = new Cell
        {
            Id = "cell-ambiguous-onboard",
            CustomerId = customer.Id,
            Region = "westeurope",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Provisioning,
            Size = CellSizes.Large,
            CreatedAt = _clock.GetUtcNow(),
        };
        var partition = new PartitionKey(customer.Id);
        var committed = false;
        _cells
            .Setup(candidate => candidate.AssignAsync(customer.Id, "westeurope", "gold", It.IsAny<CancellationToken>()))
            .ReturnsAsync(cell);
        _cells
            .Setup(candidate => candidate.DeleteAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns(Task.CompletedTask);
        _cosmos.FailureAfterReplace = item =>
        {
            if (item is CosmosCustomerDocument { OnboardedAt: not null })
            {
                committed = true;
                return new IOException("onboarding response was lost after commit");
            }

            return null;
        };
        _cosmos.BeforeRead = (readPartition, id) =>
        {
            if (committed && readPartition.Equals(partition) && id == customer.Id)
            {
                throw new IOException("onboarding read-back unavailable");
            }
        };

        await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.OnboardAsync(customer.Id, ct: Ct));

        Assert.NotNull(_cosmos.Peek<CosmosCustomerDocument>(partition, customer.Id)!.OnboardedAt);
        _cells.Verify(candidate => candidate.DeleteAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public async Task CancellationDuringAssignment_RemovesTheCommittedNewCell()
    {
        var service = NewService();
        var customer = await service.CreateAsync("Contoso", "Gold", "eu", "saas-managed", "admin@contoso.example", Ct);
        var cell = new Cell
        {
            Id = "cell-cancelled-assignment",
            CustomerId = customer.Id,
            Region = "westeurope",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Provisioning,
            Size = CellSizes.Large,
            CreatedAt = _clock.GetUtcNow(),
        };
        var listCalls = 0;
        _cells
            .Setup(candidate => candidate.ListAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(() => ++listCalls == 1 ? [] : [cell]);
        _cells
            .Setup(candidate => candidate.AssignAsync(customer.Id, "westeurope", "gold", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new OperationCanceledException("assignment response cancelled after commit"));
        _cells
            .Setup(candidate => candidate.DeleteAsync(cell.Id, It.IsAny<CancellationToken>()))
            .Returns(Task.CompletedTask);

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.OnboardAsync(customer.Id, ct: Ct));

        _cells.Verify(candidate => candidate.DeleteAsync(cell.Id, It.IsAny<CancellationToken>()), Times.Once);
        Assert.False((await service.GetByIdAsync(customer.Id, CancellationToken.None))!.IsOnboarded);
    }

    [Fact]
    public async Task CancellationAfterOnboardingCommit_PreservesTheAssignedCell()
    {
        var service = NewService();
        var customer = await service.CreateAsync("Contoso", "Gold", "eu", "saas-managed", "admin@contoso.example", Ct);
        var cell = new Cell
        {
            Id = "cell-cancelled-onboard",
            CustomerId = customer.Id,
            Region = "westeurope",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Provisioning,
            Size = CellSizes.Large,
            CreatedAt = _clock.GetUtcNow(),
        };
        _cells
            .Setup(candidate => candidate.AssignAsync(customer.Id, "westeurope", "gold", It.IsAny<CancellationToken>()))
            .ReturnsAsync(cell);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterReplace = item => item is CosmosCustomerDocument { OnboardedAt: not null }
            ? new OperationCanceledException("onboarding response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.OnboardAsync(customer.Id, ct: cancellation.Token));

        Assert.True((await service.GetByIdAsync(customer.Id, CancellationToken.None))!.IsOnboarded);
        _cells.Verify(candidate => candidate.DeleteAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public async Task Delete_ChecksCellsBeforeRemovingTheCustomerAndNameReservation()
    {
        var firstHost = NewService();
        var secondHost = NewService();
        var customer = await firstHost.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        _cells
            .Setup(service => service.ListAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync([]);

        await firstHost.DeleteAsync(customer.Id, Ct);

        Assert.Null(await secondHost.GetByIdAsync(customer.Id, Ct));
        Assert.Empty(await secondHost.ListAsync(Ct));
        var replacement = await secondHost.CreateAsync("Contoso", "Bronze", "us", "standalone-otc", "owner@contoso.example", Ct);
        Assert.NotEqual(customer.Id, replacement.Id);
    }

    [Fact]
    public async Task CancellationAfterCustomerCommit_PreservesTheCommittedRecordAndReservation()
    {
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosCustomerDocument { Kind: CosmosCustomerDocument.CustomerKind }
            ? new OperationCanceledException("request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", token.Token));

        var customer = Assert.Single(await service.ListAsync(CancellationToken.None));
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal(customer.Id, registry.NameOwners["CONTOSO"]);
    }

    [Fact]
    public async Task CancellationDuringNameRegistryWrite_ReleasesTheUncommittedClaim()
    {
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosCustomerDocument { Kind: CosmosCustomerDocument.NameRegistryKind }
            ? new OperationCanceledException("registry request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", token.Token));

        Assert.Empty(await service.ListAsync(CancellationToken.None));
        _cosmos.FailureAfterCreate = null;
        await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", CancellationToken.None);
    }

    [Fact]
    public async Task ANameRegistryCommitWithLostResponse_IsReusedForTheCustomerWrite()
    {
        _cosmos.FailureAfterCreate = item =>
        {
            if (item is not CosmosCustomerDocument { Kind: CosmosCustomerDocument.NameRegistryKind })
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
            _cosmos.Put(
                RegistryPartition,
                CosmosCustomerDocument.NameRegistryId,
                current.WithNameOwner("CONCURRENT", "cust-concurrent"));
            return new IOException("registry response was lost after commit");
        };
        var service = NewService();

        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);

        Assert.Equal(customer, await service.GetByIdAsync(customer.Id, Ct));
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal("cust-concurrent", registry.NameOwners["CONCURRENT"]);
    }

    [Fact]
    public async Task CancellationAfterDelete_ReleasesTheNameReservation()
    {
        var service = NewService();
        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterDelete = item => item is CosmosCustomerDocument { Kind: CosmosCustomerDocument.CustomerKind }
            ? new OperationCanceledException("delete response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => service.DeleteAsync(customer.Id, cancellation.Token));

        Assert.Null(await service.GetByIdAsync(customer.Id, CancellationToken.None));
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Empty(registry.NameOwners);
    }

    [Fact]
    public async Task AStaleDelete_IsRefusedInsteadOfDeletingAConcurrentCustomerUpdate()
    {
        var service = NewService();
        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        var partition = new PartitionKey(customer.Id);
        var updates = 0;
        _cosmos.BeforeDelete = (deletePartition, id) =>
        {
            if (!deletePartition.Equals(partition) || id != customer.Id)
            {
                return;
            }

            updates++;
            var current = _cosmos.Peek<CosmosCustomerDocument>(partition, customer.Id)!;
            _cosmos.Put(partition, customer.Id, current with { ContactEmail = $"writer-{updates}@example.test" });
        };

        await Assert.ThrowsAsync<ConflictException>(() => service.DeleteAsync(customer.Id, Ct));

        Assert.NotNull(await service.GetByIdAsync(customer.Id, Ct));
        Assert.Equal(3, _cosmos.DeleteETags.Count);
        Assert.All(_cosmos.DeleteETags, etag => Assert.NotNull(etag));
    }

    [Fact]
    public async Task ACommitThenTimeout_ReadsBackTheCustomerAndKeepsItsNameReservation()
    {
        _cosmos.FailureAfterCreate = item => item is CosmosCustomerDocument { Kind: CosmosCustomerDocument.CustomerKind }
            ? new IOException("response was lost after commit")
            : null;
        var service = NewService();

        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);

        Assert.Equal(customer, await service.GetByIdAsync(customer.Id, Ct));
        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal(customer.Id, registry.NameOwners["CONTOSO"]);
    }

    [Fact]
    public async Task ACustomerStoreOutage_IsUnavailable_AndDoesNotFallBackToMemory()
    {
        var failure = new IOException("Cosmos endpoint is unavailable.");
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosCustomerDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct));

        Assert.Equal("The customer store is unavailable. Try again later.", refusal.Message);
        Assert.Same(failure, refusal.InnerException);
        Assert.Empty(await service.ListAsync(Ct));
    }

    [Fact]
    public async Task ARegistryThatKeepsLosingTheRace_EndsAsConflict()
    {
        var service = NewService();
        var original = CosmosCustomerDocument.NewNameRegistry();
        _cosmos.Put(RegistryPartition, CosmosCustomerDocument.NameRegistryId, original);
        _cosmos.BeforeReplace = (partition, id) =>
        {
            if (partition.Equals(RegistryPartition) && id == CosmosCustomerDocument.NameRegistryId)
            {
                var current = _cosmos.Peek<CosmosCustomerDocument>(partition, id)!;
                _cosmos.Put(partition, id, current with { Version = current.Version + 1 });
            }
        };

        var refusal = await Assert.ThrowsAsync<ConflictException>(() =>
            service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct));

        Assert.Contains("changed by someone else", refusal.Message, StringComparison.Ordinal);
        Assert.Equal(3, _cosmos.ReplaceETags.Count);
    }

    [Fact]
    public async Task ANameRegistryVersion_IsKeptInOnePartition()
    {
        var service = NewService();

        await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);

        var registry = _cosmos.Peek<CosmosCustomerDocument>(RegistryPartition, CosmosCustomerDocument.NameRegistryId);
        Assert.NotNull(registry);
        Assert.Equal(CosmosCustomerDocument.NameRegistryKind, registry.Kind);
        Assert.Equal(CosmosCustomerDocument.NameRegistryPartition, registry.CustomerId);
    }

    private CosmosCustomerService NewService() => new(
        new CosmosRepository(_ => _cosmos.Container.Object),
        _cells.Object,
        new PermissiveDirectoryValidator(),
        _clock);
}
