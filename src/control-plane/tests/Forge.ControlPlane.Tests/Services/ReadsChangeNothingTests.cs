using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// A read changes nothing. MCP tools marked read-only and GraphQL queries
/// run for operators without confirmation, and several of them used to write what they computed back into the
/// stores: a health read stamped the CELL, a validation overwrote the manifest, a confidence read stored a score.
/// Reads now only compute, and the one stored value that is worth keeping, a CELL's health assessment, has its own
/// command.
/// </summary>
public sealed class ReadsChangeNothingTests
{
    private static readonly DateTimeOffset Start = new(2026, 10, 6, 9, 0, 0, TimeSpan.Zero);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task CellHealth_AReadRecordsNothingOnTheCell()
    {
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        clock.Advance(TimeSpan.FromHours(30));
        var health = await cells.GetHealthAsync(cell.Id, Ct);

        Assert.True(health.Overall > 0);
        var stored = await cells.GetByIdAsync(cell.Id, Ct);
        Assert.Equal(cell, stored);
        Assert.Null(stored!.HealthScore);
        Assert.Null(stored.LastHealthCheck);
    }

    [Fact]
    public async Task CellHealth_AnAssessmentRecordsTheScoreAndTheTimeOfTheCheck()
    {
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var read = await cells.GetHealthAsync(cell.Id, Ct);

        clock.Advance(TimeSpan.FromHours(1));
        var assessed = await cells.AssessHealthAsync(cell.Id, Ct);

        var stored = await cells.GetByIdAsync(cell.Id, Ct);
        Assert.Equal(assessed, stored!.HealthScore);
        Assert.Equal(clock.GetUtcNow(), stored.LastHealthCheck);
        Assert.Equal(read.Overall, assessed.Overall);
    }

    [Fact]
    public async Task CellHealth_AnAssessmentOfAnUnknownCell_IsRefusedAndAddsNothing()
    {
        var cells = new CellService(TimeProvider.System);

        await Assert.ThrowsAsync<NotFoundException>(() => cells.AssessHealthAsync("cell-nobody", Ct));

        Assert.Empty(await cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task ManifestValidation_ChecksTheContentAndLeavesTheManifestAsItWas()
    {
        var clock = new FakeTimeProvider(Start);
        var manifests = new ManifestService(Mock.Of<IManifestSigner>(), Mock.Of<IManifestSealStore>(), clock);
        var valid = await manifests.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);
        var invalid = await manifests.CreateAsync("cust-1", "Broken", "junk: true", Ct);

        clock.Advance(TimeSpan.FromDays(1));
        var validResult = JsonSerializer.SerializeToElement(await manifests.ValidateAsync(valid.Id, Ct));
        var invalidResult = JsonSerializer.SerializeToElement(await manifests.ValidateAsync(invalid.Id, Ct));

        Assert.True(validResult.GetProperty("IsValid").GetBoolean());
        Assert.False(invalidResult.GetProperty("IsValid").GetBoolean());
        Assert.Equal(valid, await manifests.GetByIdAsync(valid.Id, Ct));
        Assert.Equal(invalid, await manifests.GetByIdAsync(invalid.Id, Ct));
    }

    [Fact]
    public async Task PluginHealth_ReportsTheStatusNow_WithoutStoringIt()
    {
        var clock = new FakeTimeProvider(Start);
        var plugins = new PluginService(clock);
        var plugin = await plugins.RegisterAsync("cell-1", "litware", PluginStage.Ingest, Ct);

        clock.Advance(TimeSpan.FromMinutes(11));
        var health = await plugins.GetHealthAsync(plugin.Id, Ct);

        Assert.Equal("degraded", health!.Status);
        Assert.Equal("healthy", Assert.Single(await plugins.ListAsync(ct: Ct)).Status);
    }

    [Fact]
    public async Task DrConfidence_OfAnUnscoredOperation_IsTheSameOnEveryRead_AndIsNotStored()
    {
        var clock = new FakeTimeProvider(Start);
        var dr = new DrValidationService(new CellService(clock), clock, simulateDrills: true);
        var unscored = SucceededOperation("op-unscored");
        dr.SeedOperation(unscored);

        var first = await dr.GetConfidenceAsync(unscored.Id, Ct);
        clock.Advance(TimeSpan.FromHours(3));
        var second = await dr.GetConfidenceAsync(unscored.Id, Ct);

        Assert.NotNull(first);
        Assert.Equal(Json(first), Json(second));
        Assert.Equal(unscored.CompletedAt, first.AssessedAt);
        Assert.Equal(unscored, await dr.GetStatusAsync(unscored.Id, Ct));
    }

    [Fact]
    public async Task DrConfidence_DiffersBetweenOperations_ButNotBetweenReadsOfOne()
    {
        var clock = new FakeTimeProvider(Start);
        var dr = new DrValidationService(new CellService(clock), clock, simulateDrills: true);
        var ids = Enumerable.Range(0, 12).Select(i => $"op-{i:D2}").ToList();
        ids.ForEach(id => dr.SeedOperation(SucceededOperation(id)));

        var scores = new List<double>();
        foreach (var id in ids)
        {
            scores.Add((await dr.GetConfidenceAsync(id, Ct))!.ConfidenceScore);
        }

        Assert.True(scores.Distinct().Count() > 1, "Every operation scored the same: the seed isn't taken from the id.");
    }

    [Fact]
    public async Task DrConfidence_AStoredScoreIsWhatAReadWouldReproduce()
    {
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var dr = new DrValidationService(cells, clock, simulateDrills: true);

        var drill = await dr.TriggerAsync(cell.Id, "smoke", Ct);
        Assert.NotNull(drill.ConfidenceResult);

        // The same operation as if it had been restored without its score.
        dr.SeedOperation(drill with { ConfidenceResult = null });
        var recomputed = await dr.GetConfidenceAsync(drill.Id, Ct);

        Assert.Equal(Json(drill.ConfidenceResult), Json(recomputed));
    }

    [Fact]
    public async Task DrConfidence_OfAnOperationThatHasNotSucceeded_IsNull()
    {
        var dr = new DrValidationService(new CellService(TimeProvider.System), TimeProvider.System, simulateDrills: true);
        dr.SeedOperation(SucceededOperation("op-running") with { Status = OperationStatus.InProgress, CompletedAt = null });

        Assert.Null(await dr.GetConfidenceAsync("op-running", Ct));
        Assert.Null(await dr.GetConfidenceAsync("op-nobody", Ct));
    }

    private static Operation SucceededOperation(string id) => new()
    {
        Id = id,
        CellId = "cell-1",
        CustomerId = "cust-1",
        OperationType = "dr-validation-smoke",
        Status = OperationStatus.Succeeded,
        StartedAt = Start.AddDays(-2),
        CompletedAt = Start.AddDays(-2).AddMinutes(15),
    };

    private static string Json<T>(T value) => JsonSerializer.Serialize(value);
}
