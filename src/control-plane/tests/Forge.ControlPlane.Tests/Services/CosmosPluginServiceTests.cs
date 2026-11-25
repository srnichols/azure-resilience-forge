using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>Cross-host persistence and ETag concurrency contract for plugin registrations and audit entries.</summary>
public sealed class CosmosPluginServiceTests
{
    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));
    private readonly Mock<ICellService> _cells = new(MockBehavior.Strict);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task APluginWrittenByOneHost_IsVisibleToAnotherHost()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();

        var plugin = await firstHost.RegisterAsync("cell-1", "Litware", PluginStage.Scan, Ct);

        Assert.Equal(plugin, Assert.Single(await secondHost.ListAsync("cell-1", Ct)));
        Assert.Equal(PluginStatus.Degraded, plugin.Status);
        Assert.Null(plugin.LastHeartbeat);
        Assert.Equal(plugin, await secondHost.GetHealthAsync(plugin.Id, Ct));
        var persisted = Assert.IsType<CosmosPluginDocument>(
            _cosmos.Created.Single(item => item is CosmosPluginDocument document && document.Kind == CosmosPluginDocument.PluginKind));
        Assert.Equal(plugin.CellId, persisted.CellId);
        Assert.Null(persisted.LastHeartbeat);
    }

    [Fact]
    public async Task TwoHostsRefuseTheSameRegistration()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();
        await firstHost.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        var refusal = await Assert.ThrowsAsync<ConflictException>(() =>
            secondHost.RegisterAsync("cell-1", "LITWARE", PluginStage.Scan, Ct));

        Assert.Contains("already registered", refusal.Message, StringComparison.Ordinal);
        Assert.Single(await secondHost.ListAsync("cell-1", Ct));
    }

    [Fact]
    public async Task ConnectionTests_FailClosedUntilAProviderCanMeasureThePlugin()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var plugin = await firstHost.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        await Assert.ThrowsAsync<BusinessRuleException>(() => secondHost.TestConnectionAsync(plugin.Id, Ct));

        Assert.Single(await firstHost.AuditAsync(plugin.Id, Ct));
        Assert.Null((await firstHost.GetHealthAsync(plugin.Id, Ct))!.LastHeartbeat);
    }

    [Fact]
    public async Task Restart_IsDurableAndKeepsTheComputedHealthContract()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var plugin = await firstHost.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);
        _clock.Advance(TimeSpan.FromMinutes(11));

        var degraded = await firstHost.GetHealthAsync(plugin.Id, Ct);
        Assert.Equal(PluginStatus.Degraded, degraded!.Status);
        Assert.Equal(PluginStatus.Degraded, (await firstHost.ListAsync("cell-1", Ct)).Single().Status);

        await secondHost.RestartAsync(plugin.Id, Ct);

        var restarted = (await firstHost.GetHealthAsync(plugin.Id, Ct))!;
        Assert.Equal(PluginStatus.Restarting, restarted.Status);
        Assert.Null(restarted.LastHeartbeat);
        Assert.Equal(2, (await firstHost.AuditAsync(plugin.Id, Ct)).Count());
    }

    [Fact]
    public async Task Unregister_ReleasesTheRegistrationForASecondHost()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var plugin = await firstHost.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        await firstHost.UnregisterAsync(plugin.Id, Ct);
        var replacement = await secondHost.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        Assert.NotEqual(plugin.Id, replacement.Id);
    }

    [Fact]
    public async Task CancellationAfterPluginCommit_PreservesThePluginAndRegistration()
    {
        SetupCell("cell-1");
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosPluginDocument { Kind: CosmosPluginDocument.PluginKind }
            ? new OperationCanceledException("request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.RegisterAsync("cell-1", "litware", PluginStage.Scan, token.Token));

        var plugin = Assert.Single(await service.ListAsync("cell-1", CancellationToken.None));
        Assert.Equal(plugin.Id, (await service.GetHealthAsync(plugin.Id, CancellationToken.None))!.Id);
        await Assert.ThrowsAsync<ConflictException>(() =>
            service.RegisterAsync("cell-1", "litware", PluginStage.Scan, CancellationToken.None));
    }

    [Fact]
    public async Task APluginRegistryCommitWithLostResponse_IsReusedForThePluginWrite()
    {
        SetupCell("cell-1");
        var registryPartition = new PartitionKey(CosmosPluginRegistryDocument.RegistryPartition);
        _cosmos.FailureAfterCreate = item =>
        {
            if (item is not CosmosPluginRegistryDocument)
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosPluginRegistryDocument>(
                registryPartition,
                CosmosPluginRegistryDocument.RegistryId)!;
            _cosmos.Put(
                registryPartition,
                CosmosPluginRegistryDocument.RegistryId,
                current.WithRegistration("plugin-concurrent", "cell-concurrent", "concurrent-registration"));
            return new IOException("registry response was lost after commit");
        };

        var plugin = await NewService().RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        Assert.Equal(plugin, await NewService().GetHealthAsync(plugin.Id, Ct));
        var registry = _cosmos.Peek<CosmosPluginRegistryDocument>(
            registryPartition,
            CosmosPluginRegistryDocument.RegistryId)!;
        Assert.Equal("cell-concurrent", registry.Partitions["plugin-concurrent"]);
    }

    [Fact]
    public async Task ACommitThenTimeout_ReadsBackThePluginAndKeepsItsRegistration()
    {
        SetupCell("cell-1");
        _cosmos.FailureAfterCreate = item => item is CosmosPluginDocument { Kind: CosmosPluginDocument.PluginKind }
            ? new IOException("response was lost after commit")
            : null;
        var service = NewService();

        var plugin = await service.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        Assert.Equal(plugin, await service.GetHealthAsync(plugin.Id, Ct));
        await Assert.ThrowsAsync<ConflictException>(() =>
            service.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct));
    }

    [Fact]
    public async Task CancellationAfterDelete_ReleasesTheRegistration()
    {
        SetupCell("cell-1");
        var service = NewService();
        var plugin = await service.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);
        var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        _cosmos.FailureAfterDelete = item => item is CosmosPluginDocument { Kind: CosmosPluginDocument.PluginKind }
            ? new OperationCanceledException("delete response cancelled after commit", null, cancellation.Token)
            : null;

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => service.UnregisterAsync(plugin.Id, cancellation.Token));

        Assert.Null(await service.GetHealthAsync(plugin.Id, CancellationToken.None));
        Assert.NotNull(await service.RegisterAsync("cell-1", "litware", PluginStage.Scan, CancellationToken.None));
    }

    [Fact]
    public async Task AStaleUnregister_IsRefusedInsteadOfDeletingAConcurrentPluginUpdate()
    {
        SetupCell("cell-1");
        var service = NewService();
        var plugin = await service.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);
        var partition = new PartitionKey(plugin.CellId);
        var updates = 0;
        _cosmos.BeforeDelete = (deletePartition, id) =>
        {
            if (!deletePartition.Equals(partition) || id != plugin.Id)
            {
                return;
            }

            updates++;
            var current = _cosmos.Peek<CosmosPluginDocument>(partition, plugin.Id)!;
            _cosmos.Put(partition, plugin.Id, current with { Status = $"concurrent-{updates}" });
        };

        await Assert.ThrowsAsync<ConflictException>(() => service.UnregisterAsync(plugin.Id, Ct));

        Assert.NotNull(await service.GetHealthAsync(plugin.Id, Ct));
        Assert.Equal(3, _cosmos.DeleteETags.Count);
        Assert.All(_cosmos.DeleteETags, etag => Assert.NotNull(etag));
    }

    [Fact]
    public async Task APluginStoreOutage_IsUnavailable()
    {
        SetupCell("cell-1");
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosPluginDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(new IOException("Cosmos endpoint is unavailable."));
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct));

        Assert.Equal("The plugin store is unavailable. Try again later.", refusal.Message);
        Assert.Empty(await service.ListAsync("cell-1", Ct));
    }

    private CosmosPluginService NewService() => new(
        new CosmosRepository(_ => _cosmos.Container.Object),
        _clock,
        _cells.Object);

    private void SetupCell(string cellId) =>
        _cells
            .Setup(cells => cells.GetByIdAsync(cellId, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Cell
            {
                Id = cellId,
                CustomerId = "cust-1",
                Region = "eastus2",
                Type = CellType.ValidationTwin,
                Status = CellStatus.Active,
                Size = CellSizes.Standard,
                CreatedAt = _clock.GetUtcNow(),
            });
}
