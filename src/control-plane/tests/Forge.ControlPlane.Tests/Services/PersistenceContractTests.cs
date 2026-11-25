using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Shared observable contracts for the demo and Cosmos service implementations. These tests pin behavior rather
/// than storage implementation details so a future backend change cannot silently drift the public services.
/// </summary>
public sealed class PersistenceContractParityTests
{
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task CustomerLifecycle_HasTheSameObservableShapeInMemoryAndInCosmos()
    {
        var memoryCells = new CellService(_clock);
        var memory = new CustomerService(memoryCells, new PermissiveDirectoryValidator(), _clock);
        var cosmosStore = new FakeCosmosContainer();
        var cosmosCells = new CellService(_clock);
        var cosmos = new CosmosCustomerService(
            new CosmosRepository(_ => cosmosStore.Container.Object),
            cosmosCells,
            new PermissiveDirectoryValidator(),
            _clock);

        var fromMemory = await memory.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);
        var fromCosmos = await cosmos.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.example", Ct);

        Assert.Equal(
            (fromMemory.Name, fromMemory.Tier, fromMemory.DataResidency, fromMemory.DeploymentModel, fromMemory.OwnerUpn, fromMemory.CreatedAt),
            (fromCosmos.Name, fromCosmos.Tier, fromCosmos.DataResidency, fromCosmos.DeploymentModel, fromCosmos.OwnerUpn, fromCosmos.CreatedAt));
        Assert.Equal(
            fromMemory with { Id = fromCosmos.Id },
            fromCosmos);
    }

    [Fact]
    public async Task CellCreationAndCapacity_HaveTheSameObservableShapeInMemoryAndInCosmos()
    {
        var memory = new CellService(_clock);
        var cosmosStore = new FakeCosmosContainer();
        var cosmos = new CosmosCellService(new CosmosRepository(_ => cosmosStore.Container.Object), _clock);

        var fromMemory = await memory.CreateAsync("cust-1", "EastUS2", CellType.ValidationTwin, "XLarge", Ct);
        var fromCosmos = await cosmos.CreateAsync("cust-1", "EastUS2", CellType.ValidationTwin, "XLarge", Ct);
        var memoryCapacity = await memory.GetCapacityAsync("eastus2", Ct);
        var cosmosCapacity = await cosmos.GetCapacityAsync("eastus2", Ct);

        Assert.Equal(
            (fromMemory.CustomerId, fromMemory.Region, fromMemory.Type, fromMemory.Status, fromMemory.Size),
            (fromCosmos.CustomerId, fromCosmos.Region, fromCosmos.Type, fromCosmos.Status, fromCosmos.Size));
        Assert.Equal(memoryCapacity, cosmosCapacity);
    }

    [Fact]
    public async Task ManifestCreationAndValidation_HaveTheSameObservableShapeInMemoryAndInCosmos()
    {
        using var memorySigner = new InMemoryManifestSigner();
        var memorySealStore = new InMemoryManifestSealStore(_clock);
        using var cosmosSigner = new InMemoryManifestSigner();
        var cosmosSealStore = new InMemoryManifestSealStore(_clock);
        var memory = new ManifestService(memorySigner, memorySealStore, _clock);
        var cosmosStore = new FakeCosmosContainer();
        var cosmos = new CosmosManifestService(
            new CosmosRepository(_ => cosmosStore.Container.Object),
            cosmosSigner,
            cosmosSealStore,
            _clock);

        var fromMemory = await memory.CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", Ct);
        var fromCosmos = await cosmos.CreateAsync("cust-1", "Plan", "recovery:\n  mode: full", Ct);
        var memoryValidation = System.Text.Json.JsonSerializer.Serialize(await memory.ValidateAsync(fromMemory.Id, Ct));
        var cosmosValidation = System.Text.Json.JsonSerializer.Serialize(await cosmos.ValidateAsync(fromCosmos.Id, Ct));

        Assert.Equal(
            (fromMemory.CustomerId, fromMemory.Name, fromMemory.Version, fromMemory.TemplateType, fromMemory.YamlContent, fromMemory.IsValid),
            (fromCosmos.CustomerId, fromCosmos.Name, fromCosmos.Version, fromCosmos.TemplateType, fromCosmos.YamlContent, fromCosmos.IsValid));
        Assert.True(memoryValidation.Contains("true", StringComparison.OrdinalIgnoreCase));
        Assert.True(cosmosValidation.Contains("true", StringComparison.OrdinalIgnoreCase));
    }

    [Fact]
    public async Task PluginRegistrationAndHealth_HaveTheSameObservableShapeInMemoryAndInCosmos()
    {
        var memory = new PluginService(_clock);
        var cosmosStore = new FakeCosmosContainer();
        var cosmos = new CosmosPluginService(new CosmosRepository(_ => cosmosStore.Container.Object), _clock);

        var fromMemory = await memory.RegisterAsync("cell-1", "Litware", PluginStage.Scan, Ct);
        var fromCosmos = await cosmos.RegisterAsync("cell-1", "Litware", PluginStage.Scan, Ct);
        var memoryHealth = await memory.GetHealthAsync(fromMemory.Id, Ct);
        var cosmosHealth = await cosmos.GetHealthAsync(fromCosmos.Id, Ct);

        Assert.Equal(
            (fromMemory.CellId, fromMemory.PartnerName, fromMemory.Stage),
            (fromCosmos.CellId, fromCosmos.PartnerName, fromCosmos.Stage));
        Assert.Equal(PluginStatus.Healthy, fromMemory.Status);
        Assert.Equal(PluginStatus.Degraded, fromCosmos.Status);
        Assert.NotNull(memoryHealth!.LastHeartbeat);
        Assert.Null(cosmosHealth!.LastHeartbeat);
        Assert.Equal("registered", (await memory.AuditAsync(fromMemory.Id, Ct)).Single().Action);
        Assert.Equal("registered", (await cosmos.AuditAsync(fromCosmos.Id, Ct)).Single().Action);
    }

    [Fact]
    public async Task RecoveryActivation_DistinguishesSimulatedDemoStateFromAPersistedProviderRequest()
    {
        var cells = new Mock<ICellService>(MockBehavior.Strict);
        var cell = new Cell
        {
            Id = "cell-1",
            CustomerId = "cust-1",
            Region = "eastus2",
            Type = CellType.RecoveryTwinEphemeral,
            Status = CellStatus.Active,
            Size = CellSizes.Standard,
            CreatedAt = _clock.GetUtcNow(),
        };
        cells.Setup(service => service.GetByIdAsync(cell.Id, It.IsAny<CancellationToken>())).ReturnsAsync(cell);
        var memory = new RecoveryService(cells.Object, _clock);
        var cosmosStore = new FakeCosmosContainer();
        var cosmos = new CosmosRecoveryService(
            new CosmosRepository(_ => cosmosStore.Container.Object),
            cells.Object,
            _clock);

        var fromMemory = await memory.ActivateCleanRoomAsync(cell.Id, "drill", Ct);
        var fromCosmos = await cosmos.ActivateCleanRoomAsync(cell.Id, "drill", Ct);

        Assert.Equal((fromMemory.CellId, fromMemory.CustomerId, fromMemory.ActivationReason),
            (fromCosmos.CellId, fromCosmos.CustomerId, fromCosmos.ActivationReason));
        Assert.Equal(CleanRoomStatus.Active, fromMemory.Status);
        Assert.True(fromMemory.ShadowIdentityProvisioned);
        Assert.Equal(CleanRoomStatus.Activating, fromCosmos.Status);
        Assert.False(fromCosmos.ShadowIdentityProvisioned);
    }

    [Fact]
    public async Task RecordedOperation_UsesTheSamePublicShapeAndConfidenceInMemoryAndInCosmos()
    {
        var recorded = new DrConfidenceResult("op-shared", 98.0, 12.0, 6.0, 20, 20, _clock.GetUtcNow(), ["Recorded"]);
        var operation = new Operation
        {
            Id = recorded.OperationId,
            CellId = "cell-1",
            CustomerId = "cust-1",
            OperationType = "dr-validation-smoke",
            Status = OperationStatus.Succeeded,
            StartedAt = _clock.GetUtcNow().AddMinutes(-15),
            CompletedAt = _clock.GetUtcNow(),
            DurationMs = 900_000,
            ConfidenceResult = recorded,
        };
        var memory = new DrValidationService(new CellService(_clock), _clock);
        memory.SeedOperation(operation);
        var cosmosStore = new FakeCosmosContainer();
        var cosmos = new CosmosDrValidationService(new CosmosRepository(_ => cosmosStore.Container.Object));
        await cosmos.RecordAsync(operation, Ct);

        Assert.Equal(operation, await memory.GetStatusAsync(operation.Id, Ct));
        Assert.Equal(operation, await cosmos.GetStatusAsync(operation.Id, Ct));
        Assert.Equal(recorded, await memory.GetConfidenceAsync(operation.Id, Ct));
        Assert.Equal(recorded, await cosmos.GetConfidenceAsync(operation.Id, Ct));
    }
}
