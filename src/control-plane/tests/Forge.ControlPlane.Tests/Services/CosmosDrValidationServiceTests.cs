using System.Text.Json;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>Persistence contract for real DR operation records without enabling simulated non-demo drills.</summary>
public sealed class CosmosDrValidationServiceTests
{
    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ARealOperationWrittenByOneHost_IsVisibleToAnotherHost()
    {
        var firstHost = NewService();
        var secondHost = NewService();
        var operation = Operation("op-one", "cust-1", OperationStatus.Succeeded) with
        {
            ScanCoverage = Coverage("op-one"),
        };

        await firstHost.RecordAsync(operation, Ct);

        Assert.Equal(operation, await secondHost.GetStatusAsync(operation.Id, Ct));
        Assert.Equal(operation, Assert.Single(await secondHost.ListAllAsync(ct: Ct)));
        Assert.Equal(operation.ScanCoverage, await secondHost.GetScanCoverageAsync(operation.Id, Ct));
        var persisted = Assert.IsType<CosmosOperationDocument>(
            _cosmos.Created.Single(item => item is CosmosOperationDocument document && document.Kind == CosmosOperationDocument.OperationKind));
        Assert.Equal(operation.CustomerId, persisted.CustomerId);
        Assert.Equal(operation.ScanCoverage, persisted.ScanCoverage);
    }

    [Fact]
    public async Task UpdatingAnOperationAcrossHosts_UsesTheNewStateAndOnlyReturnsRecordedScores()
    {
        var firstHost = NewService();
        var secondHost = NewService();
        var pending = Operation("op-two", "cust-1", OperationStatus.InProgress);
        await firstHost.RecordAsync(pending, Ct);
        var completedAt = pending.StartedAt.AddMinutes(15);
        var measured = new DrConfidenceResult(
            pending.Id,
            97.5,
            14.0,
            8.0,
            20,
            19,
            completedAt,
            ["One application needs review"]);

        await secondHost.UpdateRecordedAsync(
            pending.Id,
            current => current with
            {
                Status = OperationStatus.Succeeded,
                CompletedAt = completedAt,
                DurationMs = (long)TimeSpan.FromMinutes(15).TotalMilliseconds,
                ConfidenceResult = measured,
            },
            Ct);

        var stored = await firstHost.GetStatusAsync(pending.Id, Ct);
        Assert.Equal(OperationStatus.Succeeded, stored!.Status);
        Assert.Equal(completedAt, stored.CompletedAt);
        Assert.Equal(measured, await firstHost.GetConfidenceAsync(pending.Id, Ct));

        var withoutScore = Operation("op-unscored", "cust-1", OperationStatus.Succeeded);
        await firstHost.RecordAsync(withoutScore, Ct);
        Assert.Null(await firstHost.GetConfidenceAsync(withoutScore.Id, Ct));
    }

    [Fact]
    public async Task ACoverageOnlyLostResponse_DoesNotTreatAStaleReadBackAsCommitted()
    {
        var service = NewService();
        var operation = Operation("op-coverage-ambiguous", "cust-1", OperationStatus.Succeeded);
        await service.RecordAsync(operation, Ct);
        var partition = new PartitionKey(operation.CustomerId);
        var stale = _cosmos.Peek<CosmosOperationDocument>(partition, operation.Id)!;
        var coverage = Coverage(operation.Id);
        _cosmos.FailureAfterReplace = item => item is CosmosOperationDocument { ScanCoverage: not null }
            ? PutStaleThenFail(partition, operation.Id, stale)
            : null;

        await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.UpdateRecordedAsync(
            operation.Id,
            current => current with { ScanCoverage = coverage },
            Ct));

        Assert.Null((await service.GetStatusAsync(operation.Id, Ct))!.ScanCoverage);
    }

    [Fact]
    public void TransitionEquality_RecognizesScanCoverageAfterSerializationRoundTrip()
    {
        var operation = Operation("op-coverage-roundtrip", "cust-1", OperationStatus.Succeeded);
        var before = CosmosOperationDocument.FromOperation(operation);
        var expected = CosmosOperationDocument.FromOperation(operation with
        {
            ScanCoverage = Coverage(operation.Id),
        });
        var committed = JsonSerializer.Deserialize<CosmosOperationDocument>(JsonSerializer.Serialize(expected));

        Assert.NotNull(committed);
        Assert.NotSame(expected.ScanCoverage, committed.ScanCoverage);
        Assert.True(CosmosDocumentEquality.ContainsTransition(
            before,
            expected,
            committed,
            document => document.ScanCoverage));
    }

    [Fact]
    public async Task TriggerAndSchedule_StillRefuseOutsideDemoModeAndWriteNothing()
    {
        var service = NewService();

        var trigger = await Assert.ThrowsAsync<BusinessRuleException>(() =>
            service.TriggerAsync("cell-1", DrTestProfiles.Smoke, Ct));
        var schedule = await Assert.ThrowsAsync<BusinessRuleException>(() =>
            service.ScheduleAsync("cell-1", "0 2 * * 0", DrTestProfiles.Smoke, Ct));

        Assert.Equal(DrValidationService.SimulationRefusal, trigger.Message);
        Assert.Equal(DrValidationService.SimulationRefusal, schedule.Message);
        Assert.Empty(await service.ListAllAsync(ct: Ct));
    }

    [Fact]
    public async Task History_IsCellScopedSortedAndBounded()
    {
        var service = NewService();
        await service.RecordAsync(Operation("op-old", "cust-1", OperationStatus.Succeeded, startedAt: _clock.GetUtcNow().AddMinutes(-10)), Ct);
        await service.RecordAsync(Operation("op-new", "cust-1", OperationStatus.Succeeded, startedAt: _clock.GetUtcNow()), Ct);
        await service.RecordAsync(Operation("op-other", "cust-2", OperationStatus.Succeeded, cellId: "cell-2"), Ct);

        var history = await service.GetHistoryAsync("cell-1", 1, Ct);

        Assert.Equal("op-new", Assert.Single(history).Id);
    }

    [Fact]
    public async Task AConcurrentCompletion_PreservesTheOtherWritersFields()
    {
        var service = NewService();
        var operation = Operation("op-race", "cust-1", OperationStatus.InProgress);
        await service.RecordAsync(operation, Ct);
        var partition = new PartitionKey(operation.CustomerId);
        var otherWriterRuns = true;
        _cosmos.BeforeReplace = (replacePartition, id) =>
        {
            if (otherWriterRuns && replacePartition.Equals(partition) && id == operation.Id)
            {
                otherWriterRuns = false;
                var stored = _cosmos.Peek<CosmosOperationDocument>(partition, operation.Id)!;
                _cosmos.Put(partition, operation.Id, stored with { ErrorMessage = "preserve me" });
            }
        };

        var updated = await service.UpdateRecordedAsync(
            operation.Id,
            current => current with { Status = OperationStatus.Succeeded, CompletedAt = _clock.GetUtcNow() },
            Ct);

        Assert.Equal("preserve me", updated.ErrorMessage);
        Assert.Equal(OperationStatus.Succeeded, updated.Status);
    }

    [Fact]
    public async Task CancellationAfterOperationCommit_PreservesTheOperationAndPartition()
    {
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosOperationDocument { Kind: CosmosOperationDocument.OperationKind }
            ? new OperationCanceledException("request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();
        var operation = Operation("op-cancelled", "cust-1", OperationStatus.Succeeded);

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => service.RecordAsync(operation, token.Token));

        Assert.Equal(operation, await service.GetStatusAsync(operation.Id, CancellationToken.None));
    }

    [Fact]
    public async Task ARepeatedOperationId_RefusesDuplicateWithoutDeletingItsPartitionEntry()
    {
        var service = NewService();
        var operation = Operation("op-duplicate", "cust-1", OperationStatus.Succeeded);
        await service.RecordAsync(operation, Ct);

        await Assert.ThrowsAsync<ConflictException>(() => service.RecordAsync(operation, Ct));

        Assert.Equal(operation, await service.GetStatusAsync(operation.Id, Ct));
    }

    [Fact]
    public async Task APartitionRegistryCommitWithLostResponse_IsReusedForTheOperationWrite()
    {
        var registryPartition = new PartitionKey(CosmosCustomerPartitionRegistryDocument.OperationRegistryPartition);
        _cosmos.FailureAfterCreate = item =>
        {
            if (item is not CosmosCustomerPartitionRegistryDocument document
                || document.Id != CosmosCustomerPartitionRegistryDocument.OperationRegistryId)
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosCustomerPartitionRegistryDocument>(
                registryPartition,
                CosmosCustomerPartitionRegistryDocument.OperationRegistryId)!;
            _cosmos.Put(
                registryPartition,
                CosmosCustomerPartitionRegistryDocument.OperationRegistryId,
                current.WithItem("op-concurrent", "cust-concurrent"));
            return new IOException("registry response was lost after commit");
        };
        var service = NewService();
        var operation = Operation("op-registry", "cust-1", OperationStatus.Succeeded);

        var recorded = await service.RecordAsync(operation, Ct);

        Assert.Equal(recorded, await service.GetStatusAsync(operation.Id, Ct));
        var registry = _cosmos.Peek<CosmosCustomerPartitionRegistryDocument>(
            registryPartition,
            CosmosCustomerPartitionRegistryDocument.OperationRegistryId)!;
        Assert.Equal("cust-concurrent", registry.Partitions["op-concurrent"]);
    }

    [Fact]
    public async Task ACommitThenTimeout_ReadsBackTheOperationAndKeepsItsPartition()
    {
        _cosmos.FailureAfterCreate = item => item is CosmosOperationDocument { Kind: CosmosOperationDocument.OperationKind }
            ? new IOException("response was lost after commit")
            : null;
        var service = NewService();
        var operation = Operation("op-commit", "cust-1", OperationStatus.Succeeded);

        var recorded = await service.RecordAsync(operation, Ct);

        Assert.Equal(recorded, await service.GetStatusAsync(operation.Id, Ct));
    }

    [Fact]
    public async Task AOperationStoreOutage_IsUnavailableAndDoesNotLeaveAPartitionEntry()
    {
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosOperationDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(new IOException("Cosmos endpoint is unavailable."));
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.RecordAsync(Operation("op-one", "cust-1", OperationStatus.Succeeded), Ct));

        Assert.Equal("The operation store is unavailable. Try again later.", refusal.Message);
        Assert.Empty(await service.ListAllAsync(ct: Ct));
    }

    private CosmosDrValidationService NewService() => new(
        new CosmosRepository(_ => _cosmos.Container.Object));

    private IOException PutStaleThenFail(PartitionKey partition, string id, CosmosOperationDocument stale)
    {
        _cosmos.Put(partition, id, stale);
        return new IOException("operation response was lost and the read-back is stale");
    }

    private static DrScanCoverage Coverage(string operationId) => new()
    {
        OperationId = operationId,
        CellType = ScanCellTypes.Forensic,
        Overall = ScanOverallResults.Pass,
        SecurityHealth = 1,
        Modules = [],
        RecommendedNotRun = [],
    };

    private Operation Operation(
        string id,
        string customerId,
        OperationStatus status,
        string cellId = "cell-1",
        DateTimeOffset? startedAt = null) => new()
        {
            Id = id,
            CellId = cellId,
            CustomerId = customerId,
            OperationType = "dr-validation-smoke",
            Status = status,
            StartedAt = startedAt ?? _clock.GetUtcNow(),
            CompletedAt = status == OperationStatus.Succeeded ? _clock.GetUtcNow() : null,
            DurationMs = status == OperationStatus.Succeeded ? 90_000 : null,
        };
}
