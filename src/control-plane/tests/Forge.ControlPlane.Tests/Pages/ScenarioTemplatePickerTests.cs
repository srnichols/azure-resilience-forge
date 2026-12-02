using System.Text.Json;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>The Manifest Designer's read-only scenario catalog and the blade it opens.</summary>
public sealed class ScenarioTemplatePickerTests : BladeTestBase
{
    private static readonly ScenarioSummary First = Summary("compliance-audit-drill", "Compliance audit drill", "A bounded audit rehearsal.");
    private static readonly ScenarioSummary Second = Summary("ransomware-response", "Ransomware response", "Recover after ransomware.");

    [Fact]
    public void ItLoadsTheScenarioCatalogFromTheServiceAndShowsEachTitleAndPurpose()
    {
        ScenarioServiceMock
            .Setup(service => service.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[] { Second, First });

        var cut = Render<ScenarioTemplatePicker>();

        cut.WaitForAssertion(() => Assert.Contains("Compliance audit drill - A bounded audit rehearsal.", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Contains("Ransomware response - Recover after ransomware.", cut.Markup, StringComparison.Ordinal);
        ScenarioServiceMock.Verify(service => service.ListAsync(It.IsAny<CancellationToken>()), Times.Once);
    }

    [Fact]
    public void NoScenariosShowsTheExplicitEmptyStateFromTheScenarioContract()
    {
        var cut = Render<ScenarioTemplatePicker>();

        cut.WaitForAssertion(() => Assert.Contains(ScenarioMessages.NoScenarios, cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Contains("No scenario templates", cut.Markup, StringComparison.Ordinal);
        ScenarioServiceMock.Verify(service => service.ListAsync(It.IsAny<CancellationToken>()), Times.Once);
    }

    [Fact]
    public void AnUnavailableCatalogShowsAPortalErrorAndNeverEchoesTheDependencyText()
    {
        ScenarioServiceMock
            .Setup(service => service.ListAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new DependencyUnavailableException("The catalog endpoint internal.example is offline."));

        var cut = Render<ScenarioTemplatePicker>();

        cut.WaitForAssertion(() => Assert.Contains("Couldn't load scenario templates.", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("internal.example", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void ACellTypeTheDraftNamesIsUsedWithoutOfferingAnotherSelection()
    {
        ListScenarios(First);

        var cut = Render<ScenarioTemplatePicker>(parameters => parameters.Add(component => component.DraftYaml, "spec:\n  cellType: forensic\n"));

        cut.WaitForAssertion(() => Assert.Contains("Draft CELL type: forensic", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain(cut.FindComponents<FluentSelect<string, string>>(), select => select.Instance.Label == "CELL type");
    }

    [Fact]
    public void AGeneratedDraftWithoutACellTypeOffersExactlyTheFiveCanonicalTypes()
    {
        ListScenarios(First);

        var cut = Render<ScenarioTemplatePicker>();

        cut.WaitForAssertion(() => Assert.Equal(ScanCellTypes.All, OptionValues(cut, "CELL type")), DispatcherWait);
    }

    [Theory]
    [InlineData("viewer")]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.PlatformAdmin)]
    public void ReadingAndPreviewingStayAvailableToEverySignedInRole(string role)
    {
        SignInAs(role);
        ListScenarios(First);

        var cut = Render<ScenarioTemplatePicker>();

        cut.WaitForAssertion(() => Assert.NotEmpty(Button(cut, "Preview scenario").TextContent.Trim()), DispatcherWait);
        Assert.False(IsDisabled(Button(cut, "Preview scenario")));
        Assert.DoesNotContain("Apply", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Save", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void TheDesignerHostsThePickerAndPassesTheCurrentDraft()
    {
        var cut = Render<ManifestDesigner>();

        var picker = cut.FindComponent<ScenarioTemplatePicker>().Instance;
        Assert.Null(picker.ManifestId);
        Assert.Equal(ManifestDraft.StarterYaml, picker.DraftYaml);
    }

    [Fact]
    public void AnUnsavedDraftIsResolvedThroughTheExistingResolverSoExplicitEntriesWin()
    {
        var catalog = StageFixtures.Service();
        var profiles = new StageProfileResolver(catalog, new ScanCatalogService(StageFixtures.ScanEngines));
        Services.AddSingleton(new ScenarioResolver(catalog, profiles));
        var summary = Summary("draft-check", "Draft check", "A draft conflict check.");
        ListScenarios(summary);
        var entry = Json("""{"enabled":true,"mode":"advisory"}""");
        ScenarioServiceMock
            .Setup(service => service.GetAsync(summary.Id, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new ScenarioTemplate
            {
                Id = summary.Id,
                Title = summary.Title,
                Purpose = summary.Purpose,
                AppliesTo = [ScanCellTypes.ValidationTwin],
                Entries = [new ScenarioEntry(ScoreStages.Protect, "vault-cmk", entry)],
                Defaults = new ScenarioDefaults(null, null),
                Docs = [],
            });
        var host = Render<BladeHost>();
        var cut = Render<ScenarioTemplatePicker>(parameters => parameters.Add(component => component.DraftYaml, "spec:\n  modules:\n    vault-cmk:\n      enabled: false\n"));

        Button(cut, "Preview scenario").Click();

        host.WaitForAssertion(() => Assert.Single(Blades.Stack), DispatcherWait);
        var resolution = Assert.IsType<ScenarioResolution>(Assert.Single(Blades.Stack).Parameters[nameof(ScenarioPlanBlade.Resolution)]);
        var row = Assert.Single(resolution.Diff, diff => diff.Module == "vault-cmk");
        Assert.Equal(ScenarioChanges.Conflict, row.Change);
        Assert.False(row.After.Enabled);
        ScenarioServiceMock.Verify(service => service.GetAsync(summary.Id, It.IsAny<CancellationToken>()), Times.Once);
        ScenarioServiceMock.Verify(service => service.ResolveAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.VerifyNoOtherCalls();
    }

    [Fact]
    public void TheDesignerPassesTheStoredManifestIdAndYamlWhenOneIsOpen()
    {
        const string yaml = "spec:\n  cellType: forensic\n";
        ManifestServiceMock
            .Setup(service => service.GetByIdAsync("manifest-1", It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Manifest { Id = "manifest-1", CustomerId = "cust-1", Name = "A manifest", Version = "1.0.0", TemplateType = "custom", YamlContent = yaml });
        var navigation = Services.GetRequiredService<NavigationManager>();
        navigation.NavigateTo(navigation.GetUriWithQueryParameter("id", "manifest-1"));

        var cut = Render<ManifestDesigner>();

        cut.WaitForAssertion(() =>
        {
            var picker = cut.FindComponent<ScenarioTemplatePicker>().Instance;
            Assert.Equal("manifest-1", picker.ManifestId);
            Assert.Equal(yaml, picker.DraftYaml);
        }, DispatcherWait);
    }

    [Fact]
    public async Task ChoosingAScenarioAndCellTypeOpensThePlanBladeAndCallsOnlyTheReadService()
    {
        ListScenarios(First, Second);
        var resolution = Resolution(Second.Id, ScanCellTypes.Analytics);
        ScenarioServiceMock
            .Setup(service => service.ResolveAsync(Second.Id, ScanCellTypes.Analytics, "manifest-1", It.IsAny<CancellationToken>()))
            .ReturnsAsync(resolution);
        var host = Render<BladeHost>();
        var cut = Render<ScenarioTemplatePicker>(parameters => parameters
            .Add(component => component.ManifestId, "manifest-1"));

        await PickAsync(cut, "Scenario template", Second.Id);
        await PickAsync(cut, "CELL type", ScanCellTypes.Analytics);
        Button(cut, "Preview scenario").Click();

        host.WaitForAssertion(() => Assert.Single(Blades.Stack), DispatcherWait);
        var entry = Assert.Single(Blades.Stack);
        Assert.Equal(typeof(ScenarioPlanBlade), entry.BladeType);
        Assert.Same(resolution, entry.Parameters[nameof(ScenarioPlanBlade.Resolution)]);
        ScenarioServiceMock.Verify(service => service.ResolveAsync(Second.Id, ScanCellTypes.Analytics, "manifest-1", It.IsAny<CancellationToken>()), Times.Once);
        ManifestServiceMock.Verify(service => service.CreateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.Verify(service => service.CreateFromTemplateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.Verify(service => service.PublishAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    private void ListScenarios(params ScenarioSummary[] scenarios) =>
        ScenarioServiceMock
            .Setup(service => service.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(scenarios);

    private static ScenarioSummary Summary(string id, string title, string purpose) => new()
    {
        Id = id,
        Title = title,
        Purpose = purpose,
        AppliesTo = [ScanCellTypes.ValidationTwin, ScanCellTypes.Forensic, ScanCellTypes.Analytics],
        Stages = [ScoreStages.Protect, ScoreStages.Integrity],
        ModuleCount = 3,
    };

    private static ScenarioResolution Resolution(string id, string cellType) => new()
    {
        SchemaVersion = ScenarioResolution.CurrentSchemaVersion,
        Scenario = new ScenarioReference(id, id),
        CellType = cellType,
        Applicable = true,
        Diff = [],
        Plan = new ScenarioPlan([], new ScenarioPlanSummary(0, 0, 0, 0, new ScenarioBillingCounts(0, 0, 0))),
        Suggestions = [],
        Warnings = [],
    };

    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    private void SignInAs(string role)
    {
        var auth = this.AddAuthorization();
        auth.SetAuthorized($"{role}-user");
        auth.SetRoles(role);
    }
}
