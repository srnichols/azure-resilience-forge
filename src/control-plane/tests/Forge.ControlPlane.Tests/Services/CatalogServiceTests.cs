using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The catalog's rules as the demo (in-memory) catalog enforces them: a
/// suspended partner can't submit, a module is decided once, and reviewers deciding at the same moment end with one
/// decision. <see cref="CosmosCatalogServiceTests"/> holds the same rules against Cosmos; both run
/// <see cref="CatalogRules"/>, and these tests keep the two from drifting.
/// </summary>
public sealed class CatalogServiceTests
{
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 10, 1, 9, 0, 0, TimeSpan.Zero));
    private readonly FakePartnerAcrProvisioner _registry = new();
    private readonly CatalogService _catalog;

    public CatalogServiceTests()
    {
        _catalog = new CatalogService(_clock, _registry);
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── partners ────────────────────────────────────────────────────────────

    [Fact]
    public async Task RegisteringAPartner_CreatesItsRegistryScopeMap_ButTheSeededDemoPartnersDontNeedOne()
    {
        Assert.Empty(_registry.Ensured);

        var registered = await _catalog.RegisterPartnerAsync("Acme Backup", "standard", "partners@acme.example", null, Ct);

        Assert.Equal([registered.Id], _registry.Ensured);
        Assert.Empty(_registry.Deleted);
    }

    [Fact]
    public async Task ARegistryThatCantTakeThePartner_StopsTheRegistration_AndNothingIsStored()
    {
        _registry.EnsureFailure = new BusinessRuleException("No Premium registry is configured.");
        var before = (await _catalog.ListPartnersAsync(Ct)).Count();

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => _catalog.RegisterPartnerAsync("Acme Backup", "standard", "partners@acme.example", null, Ct));

        Assert.Equal("No Premium registry is configured.", refusal.Message);
        Assert.Equal(before, (await _catalog.ListPartnersAsync(Ct)).Count());
    }

    [Fact]
    public async Task ABlankRegistration_IsRefusedBeforeTheRegistryIsAsked()
    {
        await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync(" ", "standard", "a@b.example", null, Ct));

        Assert.Empty(_registry.Ensured);
    }

    [Fact]
    public async Task RegisteringAPartner_CreatesAnActiveOne_AndRefusesBlankText()
    {
        var registered = await _catalog.RegisterPartnerAsync("Acme Backup", "standard", "partners@acme.example", "first contact", Ct);

        Assert.Equal(PartnerStatus.Active, registered.Status);
        Assert.Equal(_clock.GetUtcNow(), registered.RegisteredAt);
        Assert.Equal(12, registered.Id.Length);
        Assert.StartsWith("ptnr-", registered.Id, StringComparison.Ordinal);
        Assert.Equal(registered, await _catalog.GetPartnerAsync(registered.Id, Ct));

        var blankName = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync(" ", "standard", "a@b.example", null, Ct));
        var blankTier = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync("Acme", "", "a@b.example", null, Ct));
        var blankContact = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RegisterPartnerAsync("Acme", "standard", " ", null, Ct));
        Assert.Equal("name", blankName.ParamName);
        Assert.Equal("tier", blankTier.ParamName);
        Assert.Equal("contactEmail", blankContact.ParamName);
    }

    [Fact]
    public async Task SuspendingAndReactivating_ChangeTheStatus_AndRepeatingThemChangesNothing()
    {
        var suspended = await _catalog.SuspendPartnerAsync("ptnr-tailspin", Ct);
        var suspendedAgain = await _catalog.SuspendPartnerAsync("ptnr-tailspin", Ct);
        var reactivated = await _catalog.ReactivatePartnerAsync("ptnr-tailspin", Ct);
        var reactivatedAgain = await _catalog.ReactivatePartnerAsync("ptnr-tailspin", Ct);

        Assert.Equal(PartnerStatus.Suspended, suspended.Status);
        Assert.Equal(suspended, suspendedAgain);
        Assert.Equal(PartnerStatus.Active, reactivated.Status);
        Assert.Equal(reactivated, reactivatedAgain);
        Assert.Equal(reactivated, await _catalog.GetPartnerAsync("ptnr-tailspin", Ct));
    }

    [Fact]
    public async Task APartnerThatDoesntExist_IsNotFound_ForEveryChange()
    {
        var suspend = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.SuspendPartnerAsync("ptnr-nobody", Ct));
        var reactivate = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.ReactivatePartnerAsync("ptnr-nobody", Ct));

        Assert.Equal("Partner 'ptnr-nobody' not found.", suspend.Message);
        Assert.Equal("Partner 'ptnr-nobody' not found.", reactivate.Message);
    }

    // ── submitting ──────────────────────────────────────────────────────────

    [Fact]
    public async Task ASuspendedPartner_CantSubmit_AndNothingIsStored()
    {
        await _catalog.SuspendPartnerAsync("ptnr-tailspin", Ct);
        var before = (await _catalog.ListModulesAsync("ptnr-tailspin", Ct)).Count();

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => Submit("ptnr-tailspin"));

        Assert.Equal("Partner 'ptnr-tailspin' is suspended and can't submit modules.", refusal.Message);
        Assert.Equal(before, (await _catalog.ListModulesAsync("ptnr-tailspin", Ct)).Count());
    }

    [Fact]
    public async Task AReactivatedPartner_CanSubmitAgain()
    {
        await _catalog.SuspendPartnerAsync("ptnr-tailspin", Ct);
        await _catalog.ReactivatePartnerAsync("ptnr-tailspin", Ct);

        var module = await Submit("ptnr-tailspin");

        Assert.Equal(ModuleReviewStatus.Submitted, module.ReviewStatus);
        Assert.Equal("ptnr-tailspin", module.PartnerId);
        Assert.Equal(_clock.GetUtcNow(), module.SubmittedAt);
        Assert.Equal(module, await _catalog.GetModuleAsync(module.Id, Ct));
    }

    [Fact]
    public async Task ASuspendedPartnersModulesCanStillBeReviewed()
    {
        // mod-tai-runbook is Tailspin's module that is in review.
        await _catalog.SuspendPartnerAsync("ptnr-tailspin", Ct);

        var approved = await _catalog.ApproveModuleAsync("mod-tai-runbook", "Reviewed after the suspension", Ct);

        Assert.Equal(ModuleReviewStatus.Approved, approved.ReviewStatus);
    }

    [Fact]
    public async Task SubmittingForAPartnerThatDoesntExist_IsNotFound()
    {
        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => Submit("ptnr-nobody"));

        Assert.Equal("Partner 'ptnr-nobody' not found.", refusal.Message);
    }

    [Fact]
    public async Task ABlankArgument_IsRefused_BeforeThePartnerIsLookedUp()
    {
        // The partner doesn't exist, so a NotFound here would mean the lookup ran first.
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
    }

    // ── review decisions ────────────────────────────────────────────────────

    [Fact]
    public async Task ADecision_IsRecordedWithTheTimeAndTheNotes()
    {
        var module = await Submit("ptnr-litware");
        _clock.Advance(TimeSpan.FromHours(3));

        var approved = await _catalog.ApproveModuleAsync(module.Id, "Looks good", Ct);

        Assert.Equal(ModuleReviewStatus.Approved, approved.ReviewStatus);
        Assert.Equal(_clock.GetUtcNow(), approved.ReviewedAt);
        Assert.Equal("Looks good", approved.ReviewNotes);
        Assert.Equal(approved, await _catalog.GetModuleAsync(module.Id, Ct));
    }

    [Fact]
    public async Task AModuleInReview_CanBeApprovedOrRejected()
    {
        // The seeded catalog has one module in review.
        var inReview = await _catalog.GetModuleAsync("mod-tai-runbook", Ct);
        Assert.Equal(ModuleReviewStatus.InReview, inReview!.ReviewStatus);

        var rejected = await _catalog.RejectModuleAsync("mod-tai-runbook", "Not ready", Ct);

        Assert.Equal(ModuleReviewStatus.Rejected, rejected.ReviewStatus);
    }

    [Fact]
    public async Task DecidingTheSameWayAgain_ReturnsTheModuleUnchanged_AndKeepsTheFirstReviewersNotes()
    {
        var approvedModule = await Submit("ptnr-litware");
        var rejectedModule = await Submit("ptnr-litware");
        var firstApproval = await _catalog.ApproveModuleAsync(approvedModule.Id, "first reviewer", Ct);
        var firstRejection = await _catalog.RejectModuleAsync(rejectedModule.Id, "first reviewer", Ct);
        _clock.Advance(TimeSpan.FromHours(1));

        var approveAgain = await _catalog.ApproveModuleAsync(approvedModule.Id, "second reviewer", Ct);
        var rejectAgain = await _catalog.RejectModuleAsync(rejectedModule.Id, "second reviewer", Ct);

        Assert.Equal(firstApproval, approveAgain);
        Assert.Equal(firstRejection, rejectAgain);
        Assert.Equal("first reviewer", (await _catalog.GetModuleAsync(approvedModule.Id, Ct))!.ReviewNotes);
        Assert.Equal("first reviewer", (await _catalog.GetModuleAsync(rejectedModule.Id, Ct))!.ReviewNotes);
    }

    [Fact]
    public async Task DecidingTheOtherWay_IsAConflict_AndTheFirstDecisionStands()
    {
        var approvedModule = await Submit("ptnr-litware");
        var rejectedModule = await Submit("ptnr-litware");
        var approved = await _catalog.ApproveModuleAsync(approvedModule.Id, "first reviewer", Ct);
        var rejected = await _catalog.RejectModuleAsync(rejectedModule.Id, "first reviewer", Ct);

        var rejectApproved = await Assert.ThrowsAsync<ConflictException>(() => _catalog.RejectModuleAsync(approvedModule.Id, "second reviewer", Ct));
        var approveRejected = await Assert.ThrowsAsync<ConflictException>(() => _catalog.ApproveModuleAsync(rejectedModule.Id, "second reviewer", Ct));

        Assert.Equal($"Module '{approvedModule.Id}' was already approved.", rejectApproved.Message);
        Assert.Equal($"Module '{rejectedModule.Id}' was already rejected.", approveRejected.Message);
        Assert.Equal(approved, await _catalog.GetModuleAsync(approvedModule.Id, Ct));
        Assert.Equal(rejected, await _catalog.GetModuleAsync(rejectedModule.Id, Ct));
    }

    [Fact]
    public async Task ARejectionWithoutNotes_IsRefused_AndTheModuleStaysSubmitted()
    {
        var module = await Submit("ptnr-litware");

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => _catalog.RejectModuleAsync(module.Id, " ", Ct));

        Assert.Equal("reviewNotes", refusal.ParamName);
        Assert.Equal(ModuleReviewStatus.Submitted, (await _catalog.GetModuleAsync(module.Id, Ct))!.ReviewStatus);
    }

    [Fact]
    public async Task AModuleThatDoesntExist_IsNotFound_ForBothDecisions()
    {
        var approve = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.ApproveModuleAsync("mod-nobody", null, Ct));
        var reject = await Assert.ThrowsAsync<NotFoundException>(() => _catalog.RejectModuleAsync("mod-nobody", "no such module", Ct));

        Assert.Equal("Module 'mod-nobody' not found.", approve.Message);
        Assert.Equal("Module 'mod-nobody' not found.", reject.Message);
    }

    [Fact]
    public async Task ReviewersDecidingOneModuleAtTheSameMoment_EndWithExactlyOneDecision()
    {
        const int contenders = 32;
        for (var round = 0; round < 25; round++)
        {
            var module = await Submit("ptnr-litware");
            using var start = new ManualResetEventSlim(false);
            var calls = Enumerable.Range(0, contenders)
                .Select(i => Task.Run(async () =>
                {
                    start.Wait(Ct);
                    try
                    {
                        return i % 2 == 0
                            ? await _catalog.ApproveModuleAsync(module.Id, $"approve {i}", Ct)
                            : await _catalog.RejectModuleAsync(module.Id, $"reject {i}", Ct);
                    }
                    catch (ConflictException)
                    {
                        return null;
                    }
                }, Ct))
                .ToArray();
            start.Set();
            var results = await Task.WhenAll(calls);

            var stored = await _catalog.GetModuleAsync(module.Id, Ct);

            // Everyone who was told it worked was told the same thing, so no reviewer's decision replaced another's...
            var told = results.Where(r => r is not null).ToList();
            Assert.All(told, r => Assert.Equal(stored, r));
            // ...and the contenders on the other side of the winning decision were all refused.
            Assert.Equal(contenders / 2, told.Count);
            Assert.Equal(contenders / 2, results.Count(r => r is null));
        }
    }

    // ── helpers ─────────────────────────────────────────────────────────────

    private Task<CapabilityModule> Submit(string partnerId, string name = "acme-scan", string version = "1.0.0", string kind = "scan")
        => _catalog.SubmitModuleAsync(partnerId, name, version, kind, ["onScan"], null, Ct);
}
