using System.Collections.Concurrent;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The in-memory services are singletons that the portal, GraphQL and MCP call at the same time. These tests
/// drive many real concurrent callers at each uniqueness or state rule
/// and assert the rule still holds exactly once — not "usually once depending on timing."
/// </summary>
public sealed class ConcurrencyRuleTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // -------------------------------------------------------------------
    // ConcurrentStore: the CAS helper every service above is built on.
    // -------------------------------------------------------------------

    [Fact]
    public void TryUpdateExisting_NeverReAddsAKeyRemovedWhileTheChangeRan()
    {
        var store = new ConcurrentDictionary<string, int>();
        store["k"] = 1;

        // The change function stands in for a concurrent delete landing between the read and the write.
        var succeeded = store.TryUpdateExisting("k", current =>
        {
            store.TryRemove("k", out _);
            return current + 1;
        }, out _);

        Assert.False(succeeded);
        Assert.False(store.ContainsKey("k"));
    }

    [Fact]
    public void Update_UnknownKey_ThrowsTheGivenMessageRatherThanAdding()
    {
        var store = new ConcurrentDictionary<string, int>();

        var ex = Assert.Throws<NotFoundException>(() => store.Update("missing", v => v + 1, "custom not-found message"));

        Assert.Equal("custom not-found message", ex.Message);
        Assert.False(store.ContainsKey("missing"));
    }

    [Fact]
    public async Task TryUpdateExisting_ConcurrentWriters_AllIncrementsAreKept()
    {
        var store = new ConcurrentDictionary<string, int>();
        store["counter"] = 0;

        await Task.WhenAll(Enumerable.Range(0, 100).Select(_ =>
            Task.Run(() => store.Update("counter", v => v + 1, "unreachable"), Ct)));

        Assert.Equal(100, store["counter"]);
    }

    // -------------------------------------------------------------------
    // CustomerService: one customer per name; one CELL per onboarding.
    // -------------------------------------------------------------------

    [Fact]
    public async Task CreateAsync_ConcurrentCreatesOfOneName_OnlyOneCustomerIsCreated()
    {
        var customers = new CustomerService(new CellService(TimeProvider.System), new PermissiveDirectoryValidator(), TimeProvider.System);

        var results = await Task.WhenAll(Enumerable.Range(0, 16).Select(_ => Task.Run(() => TryCreateCustomer(customers, "Fabrikam"), Ct)));

        Assert.Single(results, created => created);
        Assert.Single(await customers.ListAsync(Ct));
    }

    [Fact]
    public async Task OnboardAsync_ConcurrentOnboardingsOfOneCustomer_AssignsExactlyOneCell()
    {
        var cells = new CellService(TimeProvider.System);
        var customers = new CustomerService(cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        var customer = await customers.CreateAsync("Contoso", "Silver", "us", "saas-managed", "admin@contoso.com", Ct);

        var results = await Task.WhenAll(Enumerable.Range(0, 16).Select(_ => Task.Run(() => TryOnboard(customers, customer.Id), Ct)));

        Assert.Single(results, onboarded => onboarded);
        var allCells = await cells.ListAsync(ct: Ct);
        Assert.Single(allCells, c => c.CustomerId == customer.Id);
    }

    private static async Task<bool> TryCreateCustomer(CustomerService customers, string name)
    {
        try
        {
            await customers.CreateAsync(name, "Silver", "us", "saas-managed", "admin@fabrikam.com", Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }

    private static async Task<bool> TryOnboard(CustomerService customers, string customerId)
    {
        try
        {
            await customers.OnboardAsync(customerId, ct: Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }

    // -------------------------------------------------------------------
    // CellService: region capacity never overfilled; one secondary per pairing.
    // -------------------------------------------------------------------

    [Fact]
    public async Task CreateAsync_ConcurrentCreatesInOneRegion_NeverExceedsRegionCapacity()
    {
        var cells = new CellService(TimeProvider.System);
        const string region = "eastus2";
        const int regionCapacity = 50; // CellService.DefaultRegionCapacity

        var results = await Task.WhenAll(Enumerable.Range(0, regionCapacity + 30).Select(_ => Task.Run(() => TryCreateCell(cells, region), Ct)));

        Assert.Equal(regionCapacity, results.Count(created => created));
        var capacity = await cells.GetCapacityAsync(region, Ct);
        Assert.Equal(regionCapacity, capacity.Used);
        Assert.Equal(0, capacity.Available);
    }

    [Fact]
    public async Task PairAsync_ConcurrentPairingsOfOnePrimary_CreatesExactlyOneSecondary_AndReleasesTheRest()
    {
        var cells = new CellService(TimeProvider.System);
        var primary = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        var results = await Task.WhenAll(Enumerable.Range(0, 10).Select(_ => Task.Run(() => TryPair(cells, primary.Id, "westus3"), Ct)));

        Assert.Single(results, secondary => secondary is not null);
        var capacity = await cells.GetCapacityAsync("westus3", Ct);
        Assert.Equal(1, capacity.Used); // the 9 losing attempts released the slot they reserved before losing the claim.
        Assert.Equal(2, (await cells.ListAsync(ct: Ct)).Count()); // primary + exactly one secondary, no orphans.
    }

    private static async Task<bool> TryCreateCell(CellService cells, string region)
    {
        try
        {
            await cells.CreateAsync("cust-1", region, CellType.ValidationTwin, "standard", Ct);
            return true;
        }
        catch (BusinessRuleException)
        {
            return false;
        }
    }

    private static async Task<Cell?> TryPair(CellService cells, string primaryId, string secondaryRegion)
    {
        try
        {
            return await cells.PairAsync(primaryId, secondaryRegion, "warm-standby", Ct);
        }
        catch (ConflictException)
        {
            return null;
        }
    }

    // -------------------------------------------------------------------
    // PluginService: one registration per slot; no audit append is lost.
    // -------------------------------------------------------------------

    [Fact]
    public async Task RegisterAsync_ConcurrentRegistrationsOfOneSlot_OnlyOneSucceeds()
    {
        var plugins = new PluginService(TimeProvider.System);

        var results = await Task.WhenAll(Enumerable.Range(0, 16).Select(_ => Task.Run(() => TryRegisterPlugin(plugins), Ct)));

        Assert.Single(results, registered => registered);
        Assert.Single(await plugins.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task AuditAsync_ConcurrentAppends_LosesNoEntries()
    {
        var plugins = new PluginService(TimeProvider.System);
        var plugin = await plugins.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);

        await Task.WhenAll(Enumerable.Range(0, 32).Select(_ => Task.Run(() => plugins.TestConnectionAsync(plugin.Id, Ct), Ct)));

        var audit = await plugins.AuditAsync(plugin.Id, Ct);
        // 1 "registered" entry from RegisterAsync, plus one "connection-test-passed" per concurrent call.
        Assert.Equal(33, audit.Count());
    }

    private static async Task<bool> TryRegisterPlugin(PluginService plugins)
    {
        try
        {
            await plugins.RegisterAsync("cell-1", "litware", PluginStage.Scan, Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }

    // -------------------------------------------------------------------
    // RecoveryService: one active clean room session per CELL.
    // -------------------------------------------------------------------

    [Fact]
    public async Task ActivateCleanRoomAsync_ConcurrentActivationsOfOneCell_OnlyOneSessionIsActive()
    {
        var cells = new CellService(TimeProvider.System);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var recovery = new RecoveryService(cells, TimeProvider.System);

        var results = await Task.WhenAll(Enumerable.Range(0, 16).Select(_ => Task.Run(() => TryActivate(recovery, cell.Id), Ct)));

        Assert.Single(results, activated => activated);
        var sessions = await recovery.ListAllAsync(Ct);
        Assert.Single(sessions, s => s.CellId == cell.Id && s.Status is "active" or "activating");
    }

    private static async Task<bool> TryActivate(RecoveryService recovery, string cellId)
    {
        try
        {
            await recovery.ActivateCleanRoomAsync(cellId, "scheduled drill", Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }

    // -------------------------------------------------------------------
    // ManifestService: a manifest seals at most once; a concurrent validate can't erase a seal.
    // -------------------------------------------------------------------

    [Fact]
    public async Task PublishAsync_ConcurrentPublishesOfOneManifest_SealsExactlyOnce()
    {
        var sealCalls = 0;
        var firstSealStarted = new TaskCompletionSource();
        var releaseFirstSeal = new TaskCompletionSource();
        var svc = CreateManifestService(out _, TimeProvider.System, sealAsync: async (id, _, _, _) =>
        {
            if (Interlocked.Increment(ref sealCalls) == 1)
            {
                firstSealStarted.TrySetResult();
                await releaseFirstSeal.Task;
            }

            return new SealResult($"blob://manifests/{id}", DateTimeOffset.UtcNow);
        });
        var manifest = await svc.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);

        var first = svc.PublishAsync(manifest.Id, Ct);
        await firstSealStarted.Task; // the first publish has claimed the manifest and is mid-seal.
        var second = svc.PublishAsync(manifest.Id, Ct); // must be refused up front — it never reaches the seal store.

        await Assert.ThrowsAsync<ConflictException>(() => second);
        releaseFirstSeal.SetResult();
        var sealedManifest = await first;

        Assert.True(sealedManifest.IsSealed);
        Assert.Equal(1, sealCalls);
    }

    [Fact]
    public async Task PublishAsync_AManifestReplacedWhileSealing_IsNotSealedUnderTheOldSignature()
    {
        var sealStarted = new TaskCompletionSource();
        var releaseSeal = new TaskCompletionSource();
        var svc = CreateManifestService(out _, TimeProvider.System, sealAsync: async (id, _, _, _) =>
        {
            sealStarted.TrySetResult();
            await releaseSeal.Task;
            return new SealResult($"blob://manifests/{id}", DateTimeOffset.UtcNow);
        });
        var manifest = await svc.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);

        var publish = svc.PublishAsync(manifest.Id, Ct);
        await sealStarted.Task; // publish has read and signed the manifest and is awaiting the seal store.

        // A demo scenario switch replaces the manifest while the seal is in flight. The signature covers the content
        // that was signed, so it must not be stamped onto whatever replaced it.
        svc.SeedManifest(manifest with { Name = "Re-seeded by a scenario switch" });
        releaseSeal.SetResult();

        var refusal = await Assert.ThrowsAsync<ConflictException>(() => publish);
        Assert.Contains("changed while it was being sealed", refusal.Message);
        var stored = await svc.GetByIdAsync(manifest.Id, Ct);
        Assert.False(stored!.IsSealed);
        Assert.Equal("Re-seeded by a scenario switch", stored.Name);
    }

    [Fact]
    public async Task PublishAsync_AManifestRemovedWhileSealing_IsNotBroughtBack()
    {
        var sealStarted = new TaskCompletionSource();
        var releaseSeal = new TaskCompletionSource();
        var svc = CreateManifestService(out _, TimeProvider.System, sealAsync: async (id, _, _, _) =>
        {
            sealStarted.TrySetResult();
            await releaseSeal.Task;
            return new SealResult($"blob://manifests/{id}", DateTimeOffset.UtcNow);
        });
        var manifest = await svc.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);

        var publish = svc.PublishAsync(manifest.Id, Ct);
        await sealStarted.Task;
        svc.ClearSeed();
        releaseSeal.SetResult();

        await Assert.ThrowsAsync<ConflictException>(() => publish);
        Assert.Null(await svc.GetByIdAsync(manifest.Id, Ct));
    }

    private static ManifestService CreateManifestService(
        out Mock<IManifestSigner> signerMock,
        TimeProvider timeProvider,
        Func<string, byte[], SignResult, CancellationToken, Task<SealResult>> sealAsync)
    {
        signerMock = new Mock<IManifestSigner>();
        signerMock
            .Setup(s => s.SignAsync(It.IsAny<byte[]>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new SignResult("c2lnLWJ5dGVz", "ES256", "https://kv/keys/forge-manifest-signing/v1"));

        var sealMock = new Mock<IManifestSealStore>();
        sealMock
            .Setup(s => s.SealAsync(It.IsAny<string>(), It.IsAny<byte[]>(), It.IsAny<SignResult>(), It.IsAny<CancellationToken>()))
            .Returns(sealAsync);

        return new ManifestService(signerMock.Object, sealMock.Object, timeProvider);
    }

    // -------------------------------------------------------------------
    // AgentCatalogService: a confirmation is decided once; list snapshots are frozen at read time.
    // -------------------------------------------------------------------

    [Fact]
    public async Task ApproveConfirmationAsync_DecidedTwice_SecondCallThrows()
    {
        var svc = new AgentCatalogService(TimeProvider.System, seedSampleData: true);
        var id = (await svc.ListConfirmationsAsync(Ct)).First().Id;

        await svc.ApproveConfirmationAsync(id, Ct);

        await Assert.ThrowsAsync<ConflictException>(() => svc.ApproveConfirmationAsync(id, Ct));
    }

    [Fact]
    public async Task Decide_ConcurrentDecisionsOnOneConfirmation_OnlyOneSucceeds()
    {
        var svc = new AgentCatalogService(TimeProvider.System, seedSampleData: true);
        var id = (await svc.ListConfirmationsAsync(Ct)).First().Id;

        var results = await Task.WhenAll(Enumerable.Range(0, 16).Select(i => Task.Run(() => TryDecide(svc, id, approve: i % 2 == 0), Ct)));

        Assert.Single(results, decided => decided);
    }

    [Fact]
    public async Task ListAgentsAsync_ReturnsASnapshot_UnaffectedByALaterChange()
    {
        var svc = new AgentCatalogService(TimeProvider.System, seedSampleData: true);
        // Agents.razor binds the result through .AsQueryable() to a FluentDataGrid, which calls Queryable.Count()
        // on it — an ImmutableArray handed out directly (instead of a materialized array) fails that call at
        // runtime ("Expression of type 'ImmutableArray`1[...]' cannot be used for parameter of type
        // 'IEnumerable`1[...]'"). Exercise the exact same call shape so a snapshot regression can't slip back in.
        var beforeQueryable = (await svc.ListAgentsAsync(Ct)).AsQueryable();
        var before = beforeQueryable.ToArray();
        var slug = before[0].Slug;
        var statusAtSnapshotTime = before[0].Status;

        await svc.DisableAgentAsync(slug, Ct);

        Assert.Equal(before.Length, beforeQueryable.Count());
        // The array handed out before the change is never mutated in place — only replaced in the service.
        Assert.Equal(statusAtSnapshotTime, before[0].Status);
        var after = await svc.GetAgentAsync(slug, Ct);
        Assert.Equal(AgentStatus.KillSwitched, after!.Status);
    }

    private static async Task<bool> TryDecide(AgentCatalogService svc, string id, bool approve)
    {
        try
        {
            if (approve)
                await svc.ApproveConfirmationAsync(id, Ct);
            else
                await svc.RejectConfirmationAsync(id, Ct);
            return true;
        }
        catch (ConflictException)
        {
            return false;
        }
    }

    // -------------------------------------------------------------------
    // MemoryExplorerViewService: quarantine list snapshots are frozen at read time.
    // -------------------------------------------------------------------

    [Fact]
    public async Task ListQuarantineAsync_ReturnsASnapshot_UnaffectedByALaterRelease()
    {
        var svc = new MemoryExplorerViewService(TimeProvider.System, seedSampleData: true);
        // Quarantine.razor materializes with .ToList() before .AsQueryable(), so this isn't reachable from that
        // page today — but AsQueryable() is a reasonable thing for any future caller to do directly on the
        // service result, and the same ImmutableArray pitfall applies (see ListAgentsAsync's test). Prove the
        // service's own return value tolerates it rather than relying on every caller re-materializing first.
        var beforeQueryable = (await svc.ListQuarantineAsync(Ct)).AsQueryable();
        var before = beforeQueryable.ToArray();
        var id = before[0].Id;

        await svc.ReleaseQuarantinedAsync(id, ct: Ct);

        Assert.Equal(before.Length, beforeQueryable.Count());
        Assert.Contains(before, q => q.Id == id);
        var after = await svc.ListQuarantineAsync(Ct);
        Assert.DoesNotContain(after, q => q.Id == id);
    }
}
