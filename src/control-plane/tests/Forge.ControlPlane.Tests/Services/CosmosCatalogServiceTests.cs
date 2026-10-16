using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The catalog's rules and its optimistic concurrency as the Cosmos-backed service applies them (Batch 10c-1 /
/// arch-review finding A-15), against an in-memory container that behaves as Cosmos does: every write is a new
/// ETag, and a replace with <c>If-Match</c> is refused with 412 when the item changed since it was read.
/// </summary>
public sealed class CosmosCatalogServiceTests
{
    private static readonly PartitionKey Partners = new("partner");
    private static readonly PartitionKey Modules = new("module");

    private readonly FakeCosmosContainer _cosmos = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 10, 1, 9, 0, 0, TimeSpan.Zero));
    private readonly CosmosCatalogService _catalog;

    public CosmosCatalogServiceTests()
    {
        _catalog = new CosmosCatalogService(new CosmosRepository(_ => _cosmos.Container.Object), _clock);
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── partners ────────────────────────────────────────────────────────────

    [Fact]
    public async Task Suspending_SendsTheETagThatWasRead_AndStoresTheChange()
    {
        var partner = SeedPartner();
        var read = _cosmos.ETagOf(Partners, partner.Id);

        var suspended = await _catalog.SuspendPartnerAsync(partner.Id, Ct);

        Assert.Equal(PartnerStatus.Suspended, suspended.Status);
        Assert.Equal([read], _cosmos.ReplaceETags);
        Assert.Equal(PartnerStatus.Suspended, _cosmos.Peek<CapabilityPartner>(Partners, partner.Id)!.Status);
    }

    [Fact]
    public async Task AChangeThatLosesTheRace_IsMadeAgainFromWhatTheOtherWriterStored_SoTheirEditIsNotLost()
    {
        var partner = SeedPartner();
        var first = _cosmos.ETagOf(Partners, partner.Id);
        var otherWriterEdits = true;
        _cosmos.BeforeReplace = (partition, id) =>
        {
            if (otherWriterEdits)
            {
                otherWriterEdits = false;
                _cosmos.Put(partition, id, partner with { Notes = "edited by someone else" });
            }
        };

        var suspended = await _catalog.SuspendPartnerAsync(partner.Id, Ct);

        Assert.Equal(PartnerStatus.Suspended, suspended.Status);
        Assert.Equal("edited by someone else", suspended.Notes);
        var stored = _cosmos.Peek<CapabilityPartner>(Partners, partner.Id)!;
        Assert.Equal(PartnerStatus.Suspended, stored.Status);
        Assert.Equal("edited by someone else", stored.Notes);

        // The first try carried the ETag that was read; it failed, so the second carried the other writer's.
        Assert.Equal(2, _cosmos.ReplaceETags.Count);
        Assert.Equal(first, _cosmos.ReplaceETags[0]);
        Assert.NotEqual(first, _cosmos.ReplaceETags[1]);
    }

    [Fact]
    public async Task AChangeThatKeepsLosingTheRace_IsAConflict_AfterThreeTries()
    {
        var partner = SeedPartner();
        _cosmos.BeforeReplace = (partition, id) => _cosmos.Put(partition, id, partner with { Notes = $"edit {_cosmos.ReplaceETags.Count}" });

        var refusal = await Assert.ThrowsAsync<ConflictException>(() => _catalog.SuspendPartnerAsync(partner.Id, Ct));

        Assert.Equal($"Partner '{partner.Id}' was changed by someone else at the same time. Reload it and try again.", refusal.Message);
        var cosmos = Assert.IsType<CosmosException>(refusal.InnerException);
        Assert.Equal(System.Net.HttpStatusCode.PreconditionFailed, cosmos.StatusCode);
        Assert.Equal(3, _cosmos.ReplaceETags.Count);
        Assert.Equal(PartnerStatus.Active, _cosmos.Peek<CapabilityPartner>(Partners, partner.Id)!.Status);
    }

    [Fact]
    public async Task ChangingAPartnerToTheStatusItAlreadyHas_WritesNothing()
    {
        var suspended = SeedPartner(PartnerStatus.Suspended);
        var active = SeedPartner(PartnerStatus.Active, id: "ptnr-test02");

        var stillSuspended = await _catalog.SuspendPartnerAsync(suspended.Id, Ct);
        var stillActive = await _catalog.ReactivatePartnerAsync(active.Id, Ct);

        Assert.Equal(suspended, stillSuspended);
        Assert.Equal(active, stillActive);
        Assert.Empty(_cosmos.ReplaceETags);
    }

    [Fact]
    public async Task APartnerThatDoesntExist_IsNotFound_ForEveryChange()
    {
        var suspend = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.SuspendPartnerAsync("ptnr-nobody", Ct));
        var reactivate = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.ReactivatePartnerAsync("ptnr-nobody", Ct));

        Assert.Equal("Partner 'ptnr-nobody' not found.", suspend.Message);
        Assert.Equal("Partner 'ptnr-nobody' not found.", reactivate.Message);
        Assert.Empty(_cosmos.ReplaceETags);
    }

    [Fact]
    public async Task RegisteringAPartner_StoresAnActiveOne_AndRefusesBlankText()
    {
        var registered = await _catalog.RegisterPartnerAsync("Acme Backup", "standard", "partners@acme.example", "first contact", Ct);

        Assert.Equal(PartnerStatus.Active, registered.Status);
        Assert.Equal(_clock.GetUtcNow(), registered.RegisteredAt);
        Assert.Equal(registered, Assert.Single(_cosmos.Created));

        var blankName = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync(" ", "standard", "a@b.example", null, Ct));
        var blankTier = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync("Acme", "", "a@b.example", null, Ct));
        var blankContact = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync("Acme", "standard", " ", null, Ct));
        Assert.Equal("name", blankName.ParamName);
        Assert.Equal("tier", blankTier.ParamName);
        Assert.Equal("contactEmail", blankContact.ParamName);
        Assert.Single(_cosmos.Created);
    }

    // ── submitting ──────────────────────────────────────────────────────────

    [Fact]
    public async Task ASuspendedPartner_CantSubmit_AndNothingIsCreated()
    {
        var partner = SeedPartner(PartnerStatus.Suspended);

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => Submit(partner.Id));

        Assert.Equal($"Partner '{partner.Id}' is suspended and can't submit modules.", refusal.Message);
        Assert.Empty(_cosmos.Created);
    }

    [Fact]
    public async Task AnActivePartner_SubmitsAModuleThatWaitsForReview()
    {
        var partner = SeedPartner();

        var module = await Submit(partner.Id);

        Assert.Equal(ModuleReviewStatus.Submitted, module.ReviewStatus);
        Assert.Equal(partner.Id, module.PartnerId);
        Assert.StartsWith("mod-", module.Id, StringComparison.Ordinal);
        Assert.Equal(_clock.GetUtcNow(), module.SubmittedAt);
        Assert.Equal(module, Assert.Single(_cosmos.Created));
    }

    [Fact]
    public async Task SubmittingForAPartnerThatDoesntExist_IsNotFound()
    {
        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => Submit("ptnr-nobody"));

        Assert.Equal("Partner 'ptnr-nobody' not found.", refusal.Message);
        Assert.Empty(_cosmos.Created);
    }

    [Fact]
    public async Task ABlankArgument_IsRefusedBeforeAnythingIsRead()
    {
        var partnerId = await Assert.ThrowsAsync<ArgumentException>(() => Submit(" "));
        var name = await Assert.ThrowsAsync<ArgumentException>(() => Submit("ptnr-nobody", name: ""));
        var version = await Assert.ThrowsAsync<ArgumentException>(() => Submit("ptnr-nobody", version: " "));
        var kind = await Assert.ThrowsAsync<ArgumentException>(() => Submit("ptnr-nobody", kind: ""));
        var points = await Assert.ThrowsAsync<ArgumentNullException>(() => _catalog.SubmitModuleAsync("ptnr-nobody", "n", "1.0.0", "scan", null!, null, Ct));

        Assert.Equal("partnerId", partnerId.ParamName);
        Assert.Equal("name", name.ParamName);
        Assert.Equal("version", version.ParamName);
        Assert.Equal("kind", kind.ParamName);
        Assert.Equal("attachmentPoints", points.ParamName);
        Assert.Equal(0, _cosmos.Reads);
    }

    // ── review decisions ────────────────────────────────────────────────────

    [Fact]
    public async Task ADecision_SendsTheETagThatWasRead_AndRecordsTheTimeAndNotes()
    {
        var module = SeedModule();
        var read = _cosmos.ETagOf(Modules, module.Id);
        _clock.Advance(TimeSpan.FromHours(3));

        var approved = await _catalog.ApproveModuleAsync(module.Id, "Looks good", Ct);

        Assert.Equal(ModuleReviewStatus.Approved, approved.ReviewStatus);
        Assert.Equal(_clock.GetUtcNow(), approved.ReviewedAt);
        Assert.Equal("Looks good", approved.ReviewNotes);
        Assert.Equal([read], _cosmos.ReplaceETags);
        Assert.Equal(approved, _cosmos.Peek<CapabilityModule>(Modules, module.Id));
    }

    [Fact]
    public async Task AModuleInReview_CanBeDecided()
    {
        var module = SeedModule(ModuleReviewStatus.InReview);

        var rejected = await _catalog.RejectModuleAsync(module.Id, "Not ready", Ct);

        Assert.Equal(ModuleReviewStatus.Rejected, rejected.ReviewStatus);
    }

    [Fact]
    public async Task DecidingTheSameWayAgain_WritesNothing_AndKeepsTheFirstReviewersNotes()
    {
        var approved = SeedModule(ModuleReviewStatus.Approved, "first reviewer");
        var rejected = SeedModule(ModuleReviewStatus.Rejected, "first reviewer", id: "mod-test02");

        var approveAgain = await _catalog.ApproveModuleAsync(approved.Id, "second reviewer", Ct);
        var rejectAgain = await _catalog.RejectModuleAsync(rejected.Id, "second reviewer", Ct);

        Assert.Equal(approved, approveAgain);
        Assert.Equal(rejected, rejectAgain);
        Assert.Empty(_cosmos.ReplaceETags);
    }

    [Fact]
    public async Task DecidingTheOtherWay_IsAConflict_AndTheFirstDecisionStands()
    {
        var approved = SeedModule(ModuleReviewStatus.Approved, "first reviewer");
        var rejected = SeedModule(ModuleReviewStatus.Rejected, "first reviewer", id: "mod-test02");

        var rejectApproved = await Assert.ThrowsAsync<ConflictException>(() => _catalog.RejectModuleAsync(approved.Id, "second reviewer", Ct));
        var approveRejected = await Assert.ThrowsAsync<ConflictException>(() => _catalog.ApproveModuleAsync(rejected.Id, "second reviewer", Ct));

        Assert.Equal($"Module '{approved.Id}' was already approved.", rejectApproved.Message);
        Assert.Equal($"Module '{rejected.Id}' was already rejected.", approveRejected.Message);
        Assert.Empty(_cosmos.ReplaceETags);
        Assert.Equal(approved, _cosmos.Peek<CapabilityModule>(Modules, approved.Id));
        Assert.Equal(rejected, _cosmos.Peek<CapabilityModule>(Modules, rejected.Id));
    }

    [Fact]
    public async Task ADecisionAnotherReviewerMadeFirst_IsSeenOnTheSecondTry_NotOverwritten()
    {
        var module = SeedModule();
        var first = _cosmos.ETagOf(Modules, module.Id);
        var decided = module with { ReviewStatus = ModuleReviewStatus.Approved, ReviewedAt = _clock.GetUtcNow(), ReviewNotes = "first reviewer" };
        _cosmos.BeforeReplace = (partition, id) => _cosmos.Put(partition, id, decided);

        // Both reviewers approve: ours lost the race, finds the module already approved, and returns it as it is.
        var secondApproval = await _catalog.ApproveModuleAsync(module.Id, "second reviewer", Ct);

        Assert.Equal(decided, secondApproval);
        Assert.Equal([first], _cosmos.ReplaceETags);
        Assert.Equal(decided, _cosmos.Peek<CapabilityModule>(Modules, module.Id));
    }

    [Fact]
    public async Task AnOppositeDecisionAnotherReviewerMadeFirst_IsAConflict_OnTheSecondTry()
    {
        var module = SeedModule();
        var rejected = module with { ReviewStatus = ModuleReviewStatus.Rejected, ReviewedAt = _clock.GetUtcNow(), ReviewNotes = "first reviewer" };
        _cosmos.BeforeReplace = (partition, id) => _cosmos.Put(partition, id, rejected);

        var refusal = await Assert.ThrowsAsync<ConflictException>(() => _catalog.ApproveModuleAsync(module.Id, "second reviewer", Ct));

        Assert.Equal($"Module '{module.Id}' was already rejected.", refusal.Message);
        Assert.Single(_cosmos.ReplaceETags);
        Assert.Equal(rejected, _cosmos.Peek<CapabilityModule>(Modules, module.Id));
    }

    [Fact]
    public async Task ARejectionWithoutNotes_IsRefusedBeforeAnythingIsRead()
    {
        var module = SeedModule();
        var reads = _cosmos.Reads;

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RejectModuleAsync(module.Id, " ", Ct));

        Assert.Equal("reviewNotes", refusal.ParamName);
        Assert.Equal(reads, _cosmos.Reads);
        Assert.Empty(_cosmos.ReplaceETags);
    }

    [Fact]
    public async Task AModuleThatDoesntExist_IsNotFound_ForBothDecisions()
    {
        var approve = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.ApproveModuleAsync("mod-nobody", null, Ct));
        var reject = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.RejectModuleAsync("mod-nobody", "no such module", Ct));

        Assert.Equal("Module 'mod-nobody' not found.", approve.Message);
        Assert.Equal("Module 'mod-nobody' not found.", reject.Message);
        Assert.Empty(_cosmos.ReplaceETags);
    }

    // ── helpers ─────────────────────────────────────────────────────────────

    private Task<CapabilityModule> Submit(string partnerId, string name = "acme-scan", string version = "1.0.0", string kind = "scan")
        => _catalog.SubmitModuleAsync(partnerId, name, version, kind, ["onScan"], null, Ct);

    private CapabilityPartner SeedPartner(string status = PartnerStatus.Active, string id = "ptnr-test01")
    {
        var partner = new CapabilityPartner
        {
            Id = id,
            Name = "Acme Backup",
            Tier = "standard",
            ContactEmail = "partners@acme.example",
            Status = status,
            RegisteredAt = _clock.GetUtcNow(),
        };
        _cosmos.Put(Partners, partner.Id, partner);
        return partner;
    }

    private CapabilityModule SeedModule(string status = ModuleReviewStatus.Submitted, string? notes = null, string id = "mod-test01")
    {
        var decided = ModuleReviewStatus.IsDecided(status);
        var module = new CapabilityModule
        {
            Id = id,
            PartnerId = "ptnr-test01",
            Name = "acme-scan",
            Version = "1.0.0",
            Kind = "scan",
            AttachmentPoints = ["onScan"],
            ReviewStatus = status,
            SubmittedAt = _clock.GetUtcNow(),
            ReviewedAt = decided ? _clock.GetUtcNow() : null,
            ReviewNotes = notes,
        };
        _cosmos.Put(Modules, module.Id, module);
        return module;
    }
}
