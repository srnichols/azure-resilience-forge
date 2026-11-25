using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>Cross-host persistence and state-transition contract for clean-room recovery sessions.</summary>
public sealed class CosmosRecoveryServiceTests
{
    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 11, 22, 8, 0, 0, TimeSpan.Zero));
    private readonly Mock<ICellService> _cells = new(MockBehavior.Strict);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ASessionCreatedByOneHost_IsVisibleToAnotherHost()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();

        var session = await firstHost.ActivateCleanRoomAsync("cell-1", "incident response", Ct);

        Assert.Equal(session, await secondHost.GetStatusAsync(session.Id, Ct));
        Assert.Equal(session, Assert.Single(await secondHost.ListAllAsync(Ct)));
        Assert.Equal(CleanRoomStatus.Activating, session.Status);
        Assert.False(session.ShadowIdentityProvisioned);
        var persisted = Assert.IsType<CosmosRecoverySessionDocument>(
            _cosmos.Created.Single(item => item is CosmosRecoverySessionDocument document && document.Kind == CosmosRecoverySessionDocument.SessionKind));
        Assert.Equal(session.CustomerId, persisted.CustomerId);
        Assert.False(persisted.ShadowIdentityProvisioned);
    }

    [Fact]
    public async Task TwoHostsCannotActivateTwoSessionsForOneCell()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();

        var outcomes = await Task.WhenAll(
            TryActivate(firstHost, "cell-1"),
            TryActivate(secondHost, "cell-1"));

        Assert.Single(outcomes, result => result);
        Assert.Single(await firstHost.ListAllAsync(Ct));
    }

    [Fact]
    public async Task AttestationAndCompletion_FailClosedUntilARecoveryProviderSuppliesEvidence()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var session = await firstHost.ActivateCleanRoomAsync("cell-1", "drill", Ct);

        var attestation = await Assert.ThrowsAsync<BusinessRuleException>(() => secondHost.AttestAsync(session.Id, Ct));
        var completion = await Assert.ThrowsAsync<BusinessRuleException>(() => firstHost.PostRecoveryAttestationAsync(session.Id, Ct));
        var stored = await secondHost.GetStatusAsync(session.Id, Ct);

        Assert.Contains("provider", attestation.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("provider", completion.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(CleanRoomStatus.Activating, stored!.Status);
        Assert.Null(stored.AttestationToken);
        Assert.Null(stored.CompletedAt);
    }

    [Fact]
    public async Task RestorePointSelection_RefusesToInventProviderResults()
    {
        SetupCell("cell-1");
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() =>
            service.SelectRestorePointAsync("cell-1", _clock.GetUtcNow(), Ct));

        Assert.Contains("provider", refusal.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Empty(await service.ListAllAsync(Ct));
    }

    [Fact]
    public async Task Abort_IsIdempotentAndReleasesTheActiveClaim()
    {
        SetupCell("cell-1");
        var firstHost = NewService();
        var secondHost = NewService();
        var session = await firstHost.ActivateCleanRoomAsync("cell-1", "drill", Ct);

        var aborted = await firstHost.AbortAsync(session.Id, Ct);
        var again = await secondHost.AbortAsync(session.Id, Ct);
        var replacement = await secondHost.ActivateCleanRoomAsync("cell-1", "retry", Ct);

        Assert.Equal(aborted, again);
        Assert.Equal(CleanRoomStatus.Failed, again.Status);
        Assert.NotEqual(session.Id, replacement.Id);
    }

    [Fact]
    public async Task CancellationAfterSessionCommit_PreservesTheSessionAndActiveClaim()
    {
        SetupCell("cell-1");
        var token = new CancellationTokenSource();
        token.Cancel();
        _cosmos.FailureAfterCreate = item => item is CosmosRecoverySessionDocument { Kind: CosmosRecoverySessionDocument.SessionKind }
            ? new OperationCanceledException("request cancelled after commit", null, token.Token)
            : null;
        var service = NewService();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            service.ActivateCleanRoomAsync("cell-1", "drill", token.Token));

        Assert.Single(await service.ListAllAsync(CancellationToken.None));
        await Assert.ThrowsAsync<ConflictException>(() =>
            service.ActivateCleanRoomAsync("cell-1", "duplicate", CancellationToken.None));
    }

    [Fact]
    public async Task ARecoveryRegistryCommitWithLostResponse_IsReusedForTheSessionWrite()
    {
        SetupCell("cell-1");
        var registryPartition = new PartitionKey(CosmosRecoveryRegistryDocument.RegistryPartition);
        _cosmos.FailureAfterCreate = item =>
        {
            if (item is not CosmosRecoveryRegistryDocument)
            {
                return null;
            }

            var current = _cosmos.Peek<CosmosRecoveryRegistryDocument>(
                registryPartition,
                CosmosRecoveryRegistryDocument.RegistryId)!;
            _cosmos.Put(
                registryPartition,
                CosmosRecoveryRegistryDocument.RegistryId,
                current.WithSession("session-concurrent", "cust-concurrent", "cell-concurrent"));
            return new IOException("registry response was lost after commit");
        };

        var session = await NewService().ActivateCleanRoomAsync("cell-1", "drill", Ct);

        Assert.Equal(session, await NewService().GetStatusAsync(session.Id, Ct));
        var registry = _cosmos.Peek<CosmosRecoveryRegistryDocument>(
            registryPartition,
            CosmosRecoveryRegistryDocument.RegistryId)!;
        Assert.Equal("session-concurrent", registry.ActiveByCell["cell-concurrent"]);
    }

    [Fact]
    public async Task ACommitThenTimeout_ReadsBackTheSessionAndKeepsTheActiveClaim()
    {
        SetupCell("cell-1");
        _cosmos.FailureAfterCreate = item => item is CosmosRecoverySessionDocument { Kind: CosmosRecoverySessionDocument.SessionKind }
            ? new IOException("response was lost after commit")
            : null;
        var service = NewService();

        var session = await service.ActivateCleanRoomAsync("cell-1", "drill", Ct);

        Assert.Equal(session, await service.GetStatusAsync(session.Id, Ct));
        await Assert.ThrowsAsync<ConflictException>(() =>
            service.ActivateCleanRoomAsync("cell-1", "duplicate", Ct));
    }

    [Fact]
    public async Task PostRecoveryEvidenceFailure_DoesNotChangeThePersistedActivationRequest()
    {
        SetupCell("cell-1");
        var service = NewService();
        var session = await service.ActivateCleanRoomAsync("cell-1", "drill", Ct);

        await Assert.ThrowsAsync<BusinessRuleException>(() => service.PostRecoveryAttestationAsync(session.Id, Ct));

        var stored = await service.GetStatusAsync(session.Id, Ct);
        Assert.Equal(CleanRoomStatus.Activating, stored!.Status);
        Assert.Null(stored.CompletedAt);
    }

    [Fact]
    public async Task ARecoveryStoreOutage_IsUnavailableAndDoesNotLeaveAnActiveSession()
    {
        SetupCell("cell-1");
        _cosmos.Container
            .Setup(container => container.CreateItemAsync(
                It.IsAny<CosmosRecoverySessionDocument>(),
                It.IsAny<PartitionKey?>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .ThrowsAsync(new IOException("Cosmos endpoint is unavailable."));
        var service = NewService();

        var refusal = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            service.ActivateCleanRoomAsync("cell-1", "drill", Ct));

        Assert.Equal("The recovery store is unavailable. Try again later.", refusal.Message);
        Assert.Empty(await service.ListAllAsync(Ct));
    }

    private CosmosRecoveryService NewService() => new(
        new CosmosRepository(_ => _cosmos.Container.Object),
        _cells.Object,
        _clock);

    private void SetupCell(string cellId) =>
        _cells
            .Setup(cells => cells.GetByIdAsync(cellId, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Cell
            {
                Id = cellId,
                CustomerId = "cust-1",
                Region = "eastus2",
                Type = CellType.RecoveryTwinEphemeral,
                Status = CellStatus.Active,
                Size = CellSizes.Standard,
                CreatedAt = _clock.GetUtcNow(),
            });

    private static async Task<bool> TryActivate(CosmosRecoveryService service, string cellId)
    {
        try
        {
            await service.ActivateCleanRoomAsync(cellId, "drill", Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }
}
