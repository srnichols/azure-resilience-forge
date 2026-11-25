using Forge.ControlPlane.Data;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Focused parity cases shared by the demo and Cosmos customer implementations. This protects the public lifecycle
/// contract while the storage backend changes behind <see cref="ICustomerService"/>.
/// </summary>
public sealed class CustomerPersistenceContractTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task DeleteOfMissingCustomer_CleansAStaleReservationButStillReturnsNotFound()
    {
        var cosmos = new FakeCosmosContainer();
        var cells = new Mock<ICellService>(MockBehavior.Strict);
        var repository = new CosmosRepository(_ => cosmos.Container.Object);
        var service = new CosmosCustomerService(
            repository,
            cells.Object,
            new PermissiveDirectoryValidator(),
            TimeProvider.System);
        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        await repository.DeleteAsync("customers", customer.Id, new PartitionKey(customer.Id), Ct);

        await Assert.ThrowsAsync<NotFoundException>(() => service.DeleteAsync(customer.Id, Ct));

        var registry = cosmos.Peek<CosmosCustomerDocument>(
            new PartitionKey(CosmosCustomerDocument.NameRegistryPartition),
            CosmosCustomerDocument.NameRegistryId)!;
        Assert.Empty(registry.NameOwners);
    }

    [Fact]
    public async Task CancellationAfterRename_ReconcilesTheNameReservations()
    {
        var cosmos = new FakeCosmosContainer();
        var cells = new Mock<ICellService>(MockBehavior.Strict);
        var service = new CosmosCustomerService(
            new CosmosRepository(_ => cosmos.Container.Object),
            cells.Object,
            new PermissiveDirectoryValidator(),
            TimeProvider.System);
        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        cosmos.FailureAfterReplace = item => item is CosmosCustomerDocument document && document.Name == "Fabrikam"
            ? new OperationCanceledException("rename response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.UpdateAsync(customer.Id, "Fabrikam", ct: cancellation.Token));

        var registry = cosmos.Peek<CosmosCustomerDocument>(
            new PartitionKey(CosmosCustomerDocument.NameRegistryPartition),
            CosmosCustomerDocument.NameRegistryId)!;
        Assert.DoesNotContain("CONTOSO", registry.NameOwners.Keys);
        Assert.Equal(customer.Id, registry.NameOwners["FABRIKAM"]);
    }

    [Fact]
    public async Task AFailedOldNameCleanup_KeepsThePersistedNewNameReserved()
    {
        var cosmos = new FakeCosmosContainer();
        var cells = new Mock<ICellService>(MockBehavior.Strict);
        var clock = new FakeTimeProvider(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));
        var service = new CosmosCustomerService(
            new CosmosRepository(_ => cosmos.Container.Object),
            cells.Object,
            new PermissiveDirectoryValidator(),
            clock);
        var customer = await service.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        var oldRegistryFailure = new IOException("old-name cleanup unavailable");
        var customerUpdated = false;
        cosmos.BeforeReplace = (_, id) =>
        {
            if (id == customer.Id)
            {
                customerUpdated = true;
            }
        };
        cosmos.BeforeRead = (partition, id) =>
        {
            if (customerUpdated
                && partition.Equals(new PartitionKey(CosmosCustomerDocument.NameRegistryPartition))
                && id == CosmosCustomerDocument.NameRegistryId)
            {
                throw oldRegistryFailure;
            }
        };

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.UpdateAsync(customer.Id, "Fabrikam", ct: Ct));

        Assert.Same(oldRegistryFailure, refusal.InnerException);
        var registry = cosmos.Peek<CosmosCustomerDocument>(
            new PartitionKey(CosmosCustomerDocument.NameRegistryPartition),
            CosmosCustomerDocument.NameRegistryId)!;
        Assert.Equal(customer.Id, registry.NameOwners["FABRIKAM"]);

        cosmos.BeforeRead = null;
        var retried = await service.UpdateAsync(customer.Id, "Fabrikam", ct: Ct);
        var reconciled = cosmos.Peek<CosmosCustomerDocument>(
            new PartitionKey(CosmosCustomerDocument.NameRegistryPartition),
            CosmosCustomerDocument.NameRegistryId)!;

        Assert.Equal("Fabrikam", retried.Name);
        Assert.DoesNotContain("CONTOSO", reconciled.NameOwners.Keys);
        Assert.Equal(customer.Id, reconciled.NameOwners["FABRIKAM"]);
    }
}
