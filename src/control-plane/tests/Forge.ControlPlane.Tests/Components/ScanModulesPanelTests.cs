using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Pages;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// What the Manifest Designer's scan panel and its blade show and do: the scan profile of the
/// selected CELL type with the source of every setting, controls that cannot make an invalid combination, a snippet that follows
/// every change, and a blade with the detail of a module. The panel never changes a manifest. The tests run it on the catalog
/// that ships with the app, so what a row shows is what the service resolves and not what a mock was told.
/// </summary>
public sealed class ScanModulesPanelTests : BladeTestBase
{
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();
    private static readonly string Profiles = Path.Combine(AppContext.BaseDirectory, "ScanFixtures", "profiles");
    private static readonly string[] ColumnHeaders = ["Module", "Tier", "Enabled", "Mode", "Required", "Source", "Will run"];
    private static readonly string[] Sources = ["default", "override"];
    private static readonly string[] ManifestOverrides = ["defender-posture", "defender-storage-scan", "defender-ti", "purview"];
    private static readonly string[] ClaimsOfBeingMet = ["satisfied", " is met", " are met", "passed"];

    public ScanModulesPanelTests() => Services.AddSingleton<IScanCatalogService>(Catalog);

    public static TheoryData<string> CellTypes => [.. ScanCellTypes.All];

    public static TheoryData<string> ModuleIds => [.. Catalog.Modules.Select(module => module.Id)];

    // ----- Finding things -----

    private IRenderedComponent<ScanModulesPanel> RenderPanel(string? manifestId = null)
    {
        var cut = Render<ScanModulesPanel>(parameters => parameters.Add(panel => panel.ManifestId, manifestId));
        cut.WaitForAssertion(() => Assert.Equal(Catalog.Modules.Count, cut.FindAll("tbody tr").Count), DispatcherWait);
        return cut;
    }

    private static string Words(string text) => PanelText.Words(text);

    /// <summary>The words a reader sees in the rendered component, with every run of white space made one space.</summary>
    private static string Text(IRenderedComponent<IComponent> cut) => Words(string.Concat(cut.Nodes.Select(node => node.TextContent)));

    /// <summary>The label and value of every detail row of the rendered component.</summary>
    private static Dictionary<string, string> Pairs(IRenderedComponent<IComponent> cut) =>
        cut.FindAll(".forge-detail-row").ToDictionary(
            row => Words(row.QuerySelector(".forge-detail-row__label")!.TextContent),
            row => Words(row.QuerySelector(".forge-detail-row__value")!.TextContent));

    /// <summary>The section of the blade under this heading.</summary>
    private static IElement SectionOf(IRenderedComponent<IComponent> cut, string heading) =>
        cut.FindAll("section").Single(section => Words(section.QuerySelector("h6")!.TextContent) == heading);

    private static List<string> ItemsOf(IRenderedComponent<IComponent> cut, string heading) =>
        SectionOf(cut, heading).QuerySelectorAll("li").Select(item => Words(item.TextContent)).ToList();

    private static string Named(IReadOnlyDictionary<string, object>? attributes, string name) =>
        attributes is not null && attributes.TryGetValue(name, out var value) ? value?.ToString() ?? string.Empty : string.Empty;

    private static IRenderedComponent<FluentSwitch> SwitchOf(IRenderedComponent<IComponent> cut, string name) =>
        cut.FindComponents<FluentSwitch>().Single(candidate => Named(candidate.Instance.AdditionalAttributes, "aria-label") == name);

    private static IRenderedComponent<FluentSelect<string, string>> SelectNamed(IRenderedComponent<IComponent> cut, string name) =>
        cut.FindComponents<FluentSelect<string, string>>().Single(candidate => Named(candidate.Instance.AdditionalAttributes, "aria-label") == name);

    private static Task SwitchAsync(IRenderedComponent<IComponent> cut, string name, bool on) =>
        cut.InvokeAsync(() => SwitchOf(cut, name).Instance.ValueChanged.InvokeAsync(on));

    private static Task ChooseAsync(IRenderedComponent<IComponent> cut, string name, string value) =>
        cut.InvokeAsync(() => SelectNamed(cut, name).Instance.ValueChanged.InvokeAsync(value));

    private static string Enabled(string id) => $"Enabled for {id}";

    private static string ModeOf(string id) => $"Mode for {id}";

    private static string Required(string id) => $"Required for {id}";

    private static IElement RowOf(IRenderedComponent<IComponent> cut, string id) =>
        cut.FindAll("tbody tr").Single(row => row.QuerySelector($"fluent-switch[aria-label='{Enabled(id)}']") is not null);

    private static string Cell(IRenderedComponent<IComponent> cut, string id, string header) =>
        Words(RowOf(cut, id).QuerySelectorAll("td")[Array.IndexOf(ColumnHeaders, header)].TextContent);

    /// <summary>
    /// What the Will run cell says of a module that is switched on or off as given, worked out from the descriptor file and not from the
    /// service that fills the row: off reads "No: Switched off" whatever else is true, on reads Yes when a script is named, else not implemented.
    /// </summary>
    private static string WillRunWords(string id, bool enabled) =>
        !enabled ? "No: Switched off" : ScanSourceCatalog.DeclaresScript(id) ? "Yes" : "No: Not implemented yet";

    private static string Snippet(IRenderedComponent<IComponent> cut) => cut.FindComponent<FluentTextArea>().Instance.Value ?? string.Empty;

    private static bool IsOn(IRenderedComponent<IComponent> cut, string name) => SwitchOf(cut, name).Instance.Value;

    private static bool IsOff(IRenderedComponent<IComponent> cut, string name) => !IsOn(cut, name);

    private static bool Disabled(IRenderedComponent<IComponent> cut, string name) =>
        cut.Find($"[aria-label='{name}']").HasAttribute("disabled");

    /// <summary>The words that a disabled control points at as its reason.</summary>
    private static string ReasonOf(IRenderedComponent<IComponent> cut, string name)
    {
        var describedBy = cut.Find($"[aria-label='{name}']").GetAttribute("aria-describedby");
        Assert.False(string.IsNullOrWhiteSpace(describedBy), $"{name} names no reason");
        return Words(cut.Find($"#{describedBy}").TextContent);
    }

    private static IReadOnlyDictionary<string, JsonElement> ModulesOf(string fixture)
    {
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(Profiles, fixture + ".json")));
        var section = ScanModuleYaml.Extract("spec:\n  modules: " + JsonSerializer.Serialize(document.RootElement) + "\n");
        Assert.Null(section.Error);
        return section.Modules!;
    }

    private void ManifestResolves(string manifestId, string cellType, IReadOnlyDictionary<string, JsonElement>? modules) =>
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync(manifestId, cellType, It.IsAny<CancellationToken>()))
            .ReturnsAsync(Catalog.ResolveProfile(cellType, modules));

    private static string Header(string cellType) =>
        $"# Scan module overrides, written against the defaults of CELL type '{cellType}'.\n# Only the settings that differ from those defaults are listed.\n";

    private static string Nothing(string cellType) =>
        $"# Nothing needs to be added: this profile matches the defaults of CELL type '{cellType}'.\n";

    private static ScanProfileEntry DefaultOf(string cellType, string id) => Catalog.ResolveProfile(cellType).Entries.Single(entry => entry.Id == id);

    // ----- The grid -----

    [Fact]
    public void ThePanel_ShowsACompactResourceGrid_WithOneRowForEachModuleOfTheCatalog_InIdOrder()
    {
        var cut = RenderPanel();

        var grid = cut.Find(".forge-resource-grid table.forge-grid");
        Assert.Equal("grid", grid.GetAttribute("role"));
        var names = cut.FindAll("tbody tr").Select(row => row.QuerySelector("fluent-button")!.TextContent.Trim()).ToList();
        Assert.Equal(Catalog.Modules.Select(module => module.DisplayName), names);
        Assert.Equal(Catalog.Modules.Select(module => module.Id).Order(StringComparer.Ordinal), Catalog.Modules.Select(module => module.Id));
        Assert.Equal(ScanSourceCatalog.Ids.Count, names.Count);
    }

    [Fact]
    public void TheColumns_AreModuleTierEnabledModeRequiredSourceAndWillRun()
    {
        var cut = RenderPanel();

        Assert.Equal(ColumnHeaders, cut.FindAll("thead th").Select(header => header.TextContent.Trim()));
    }

    [Fact]
    public void ThePanel_StartsAtTheValidationTwin_AndOffersTheFiveCellTypes()
    {
        var cut = RenderPanel();

        Assert.Equal(ScanCellTypes.ValidationTwin, SelectedOf(cut, "CELL type"));
        Assert.Equal(["validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics"], OptionValues(cut, "CELL type"));
        Assert.Equal(ScanCellTypes.All, OptionTexts(cut, "CELL type"));
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task EveryRow_ShowsTheCatalogsDefaultsOfTheSelectedCellType_WithSourceDefault(string cellType)
    {
        var cut = RenderPanel();

        await PickAsync(cut, "CELL type", cellType);

        cut.WaitForAssertion(() =>
        {
            Assert.Equal(cellType, SelectedOf(cut, "CELL type"));
            foreach (var module in Catalog.Modules)
            {
                var wanted = module.Defaults[cellType];
                Assert.Equal(wanted.Enabled, IsOn(cut, Enabled(module.Id)));
                Assert.Equal(wanted.Mode, SelectNamed(cut, ModeOf(module.Id)).Instance.Value);
                Assert.Equal(wanted.Required, IsOn(cut, Required(module.Id)));
                Assert.Equal("default", Cell(cut, module.Id, "Source"));
                Assert.Equal(WillRunWords(module.Id, ScanSourceCatalog.DefaultEnabled(module.Id, cellType)), Cell(cut, module.Id, "Will run"));
            }
        }, DispatcherWait);
        Assert.Equal(Nothing(cellType), Snippet(cut));
    }

    [Fact]
    public void TheTierColumn_IsThePriorityOfEachModule_AndTheModuleCellNamesItsIdAndCatalogStatus()
    {
        var cut = RenderPanel();

        foreach (var module in Catalog.Modules)
        {
            Assert.Equal(module.Priority, Cell(cut, module.Id, "Tier"));
            var cell = Cell(cut, module.Id, "Module");
            Assert.Contains(module.DisplayName, cell, StringComparison.Ordinal);
            Assert.Contains($"{module.Id} · {module.Status}", cell, StringComparison.Ordinal);
        }
    }

    [Fact]
    public void EveryRow_SaysInWordsWhetherItWillRun_AndTheStaticReasonItWillNot()
    {
        var cut = RenderPanel();

        foreach (var entry in Catalog.ResolveProfile(ScanCellTypes.ValidationTwin).Entries)
        {
            // The words come from the descriptor file (switched on, and a script named there), never from the entry that the row shows.
            Assert.Equal(WillRunWords(entry.Id, ScanSourceCatalog.DefaultEnabled(entry.Id, ScanCellTypes.ValidationTwin)), Cell(cut, entry.Id, "Will run"));
        }

        Assert.Equal(WillRunWords("defender-posture", enabled: true), Cell(cut, "defender-posture", "Will run"));
        Assert.Equal("No: Switched off", Cell(cut, "purview", "Will run"));
    }

    // ----- Will run when a descriptor names a script: these run over a catalog made here, in which the modules a test names have a script and no other one has -----

    // The real descriptors, changed so that exactly the modules given name a script, as the catalog that the panel reads. Whether the shipped
    // descriptors name a script never shows in these tests.
    private IRenderedComponent<ScanModulesPanel> RenderPanelWithScriptsFor(params string[] ids)
    {
        using var temp = TempCatalog.WithAllSource(ids);
        Services.AddSingleton<IScanCatalogService>(new ScanCatalogService(temp.Path));
        return RenderPanel();
    }

    [Fact]
    public void AModuleThatIsSwitchedOnAndNamesAScript_SaysYes_AndTheOthersSayInWordsWhyNot()
    {
        // The descriptors say which modules are on in the validation twin, so the subjects are picked from them: two that are on get a script,
        // one that is on gets none, and one that is off gets one too and is still switched off.
        var on = Catalog.Modules.Where(module => ScanSourceCatalog.DefaultEnabled(module.Id, ScanCellTypes.ValidationTwin)).Select(module => module.Id).ToList();
        var off = Catalog.Modules.Where(module => !ScanSourceCatalog.DefaultEnabled(module.Id, ScanCellTypes.ValidationTwin)).Select(module => module.Id).ToList();
        Assert.True(on.Count >= 3 && off.Count >= 1, "the validation twin needs three modules that are switched on and one that is not for this test");
        var cut = RenderPanelWithScriptsFor(on[0], on[1], off[0]);

        Assert.Equal("Yes", Cell(cut, on[0], "Will run"));
        Assert.Equal("Yes", Cell(cut, on[1], "Will run"));
        Assert.Equal("No: Not implemented yet", Cell(cut, on[2], "Will run"));
        Assert.Equal("No: Switched off", Cell(cut, off[0], "Will run"));
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task InEveryCellType_TheCellSaysYesOnlyForAModuleThatIsSwitchedOnThereAndNamesAScript(string cellType)
    {
        string[] scripted = ["defender-posture", "defender-storage-scan", "defender-ti", "purview"];
        var cut = RenderPanelWithScriptsFor(scripted);

        await PickAsync(cut, "CELL type", cellType);

        cut.WaitForAssertion(() =>
        {
            Assert.Equal(cellType, SelectedOf(cut, "CELL type"));
            foreach (var module in Catalog.Modules)
            {
                var on = ScanSourceCatalog.DefaultEnabled(module.Id, cellType);
                Assert.Equal(!on ? "No: Switched off" : scripted.Contains(module.Id) ? "Yes" : "No: Not implemented yet", Cell(cut, module.Id, "Will run"));
            }
        }, DispatcherWait);
    }

    [Fact]
    public async Task SwitchingAScriptedModuleOff_SaysSwitchedOff_AndBackOn_SaysYesAgain_WhileAModuleWithNoScriptSwitchedOnSaysNotImplemented()
    {
        var cut = RenderPanelWithScriptsFor("defender-posture");

        await SwitchAsync(cut, Enabled("defender-posture"), false);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-posture", "Source")), DispatcherWait);
        Assert.Equal("No: Switched off", Cell(cut, "defender-posture", "Will run"));

        await SwitchAsync(cut, Enabled("defender-posture"), true);
        cut.WaitForAssertion(() => Assert.Equal("default", Cell(cut, "defender-posture", "Source")), DispatcherWait);
        Assert.Equal("Yes", Cell(cut, "defender-posture", "Will run"));

        await SwitchAsync(cut, Enabled("purview"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        Assert.Equal("No: Not implemented yet", Cell(cut, "purview", "Will run"));
    }

    [Fact]
    public void TheWillRunCell_IsPlainWords_SoNoColourOrShapeCarriesTheAnswer()
    {
        var cut = RenderPanelWithScriptsFor("defender-posture");

        foreach (var module in Catalog.Modules)
        {
            var cell = RowOf(cut, module.Id).QuerySelectorAll("td")[Array.IndexOf(ColumnHeaders, "Will run")];

            // No badge, icon, picture or styled element: a colour or a shape has nothing to hang on, so the words are all there is to read.
            Assert.Empty(cell.QuerySelectorAll("fluent-badge, svg, img, [style], [color], [appearance], [class]"));
            Assert.Matches("^(Yes|No: (Switched off|Not implemented yet))$", Words(cell.TextContent));
        }
    }

    [Fact]
    public void ThePanel_SaysWhenAModuleWillRun_AndThatTheScriptFileIsCheckedWhenADrillRuns()
    {
        var cut = RenderPanel();

        var text = Text(cut);

        Assert.Contains("A module will run when it is switched on and its descriptor names an implementation script; the script file itself is checked when a drill runs. A module that is switched on without one reads No: Not implemented yet.", text, StringComparison.Ordinal);
        Assert.DoesNotContain("profile alone", text, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ThePanel_SaysThatPrerequisitesAreCheckedAtDrillTime_AndThatNothingHereChangesTheManifest()
    {
        var cut = RenderPanel();

        var text = Text(cut);

        Assert.Contains("Prerequisites are checked when a drill runs, not here, so a module that is switched on can still be skipped at drill time.", text, StringComparison.Ordinal);
        Assert.Contains("Nothing here changes the manifest.", text, StringComparison.Ordinal);
        Assert.Contains("Changing the CELL type discards the changes you made here.", text, StringComparison.Ordinal);
        Assert.Contains("No manifest is open, so this starts from the defaults of the CELL type.", text, StringComparison.Ordinal);
    }

    // ----- Changing a setting -----

    [Fact]
    public async Task SwitchingARecommendedModuleOff_MakesItAnOverride_ThatWillNotRun_AndTheSnippetSaysSo()
    {
        var cut = RenderPanel();

        await SwitchAsync(cut, Enabled("defender-storage-scan"), false);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source")), DispatcherWait);
        Assert.True(IsOff(cut, Enabled("defender-storage-scan")));
        Assert.Equal("No: Switched off", Cell(cut, "defender-storage-scan", "Will run"));
        Assert.Equal("default", Cell(cut, "defender-posture", "Source"));
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n", Snippet(cut));
    }

    [Fact]
    public async Task SwitchingItBackOn_ReturnsToTheDefault_AndTheSnippetBecomesTheNothingToAddBlock()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("defender-storage-scan"), false);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source")), DispatcherWait);

        await SwitchAsync(cut, Enabled("defender-storage-scan"), true);

        cut.WaitForAssertion(() => Assert.Equal("default", Cell(cut, "defender-storage-scan", "Source")), DispatcherWait);
        Assert.Equal(WillRunWords("defender-storage-scan", enabled: true), Cell(cut, "defender-storage-scan", "Will run"));
        Assert.Equal(Nothing("validation-twin"), Snippet(cut));
    }

    [Fact]
    public async Task SwitchingOnAModuleThatIsOffByDefault_MakesItAnOverride_WhoseWillRunFollowsItsDescriptor()
    {
        var cut = RenderPanel();

        await SwitchAsync(cut, Enabled("purview"), true);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        Assert.Equal(WillRunWords("purview", enabled: true), Cell(cut, "purview", "Will run"));
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    purview:\n      enabled: true\n", Snippet(cut));
    }

    [Fact]
    public async Task ChangingTheMode_MakesItAnOverride_AndTheSnippetNamesTheMode()
    {
        var cut = RenderPanel();

        await ChooseAsync(cut, ModeOf("defender-posture"), ScanModes.Gate);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-posture", "Source")), DispatcherWait);
        Assert.Equal(ScanModes.Gate, SelectNamed(cut, ModeOf("defender-posture")).Instance.Value);
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-posture:\n      enabled: true\n      mode: gate\n", Snippet(cut));
    }

    [Fact]
    public async Task MakingAGateModuleRequired_IsAnOverride_AndItsModeIsThenFixed()
    {
        var cut = RenderPanel();

        await SwitchAsync(cut, Required("defender-storage-scan"), true);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source")), DispatcherWait);
        Assert.True(IsOn(cut, Required("defender-storage-scan")));
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: true\n      required: true\n", Snippet(cut));
        Assert.True(Disabled(cut, ModeOf("defender-storage-scan")));
    }

    [Fact]
    public async Task SeveralChanges_AreListedTogether_InIdOrder_EachOnce()
    {
        var cut = RenderPanel();

        await SwitchAsync(cut, Enabled("purview"), true);
        await ChooseAsync(cut, ModeOf("defender-posture"), ScanModes.Gate);
        await SwitchAsync(cut, Enabled("defender-ti"), false);
        await SwitchAsync(cut, Enabled("purview"), false);
        await SwitchAsync(cut, Enabled("purview"), true);

        cut.WaitForAssertion(() => Assert.Equal(
            Header("validation-twin") + "spec:\n  modules:\n    defender-posture:\n      enabled: true\n      mode: gate\n    defender-ti:\n      enabled: false\n    purview:\n      enabled: true\n",
            Snippet(cut)), DispatcherWait);
    }

    [Fact]
    public async Task TheSnippet_IsWhatTheSnippetClassWritesForTheProfileOnTheScreen_AndReadsBackAsThatProfile()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("defender-storage-scan"), false);
        await SwitchAsync(cut, Enabled("backup-threat-verdict"), true);
        await ChooseAsync(cut, ModeOf("defender-ti"), ScanModes.Gate);
        cut.WaitForAssertion(() => Assert.Contains("backup-threat-verdict", Snippet(cut), StringComparison.Ordinal), DispatcherWait);

        var again = Catalog.ResolveProfile(ScanCellTypes.ValidationTwin, ScanModuleYaml.Extract(Snippet(cut)).Modules);

        foreach (var entry in again.Entries)
        {
            Assert.Equal(entry.Enabled, IsOn(cut, Enabled(entry.Id)));
            Assert.Equal(entry.Mode, SelectNamed(cut, ModeOf(entry.Id)).Instance.Value);
            Assert.Equal(entry.Required, IsOn(cut, Required(entry.Id)));
            Assert.Equal(entry.Source, Cell(cut, entry.Id, "Source"));
        }
    }

    [Fact]
    public async Task ChangingTheCellType_DiscardsTheChanges_AndStartsFromThatCellTypesDefaults()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("defender-storage-scan"), false);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source")), DispatcherWait);

        await PickAsync(cut, "CELL type", ScanCellTypes.Forensic);

        cut.WaitForAssertion(() => Assert.Equal(Nothing("forensic"), Snippet(cut)), DispatcherWait);
        Assert.True(IsOn(cut, Enabled("defender-storage-scan")));
        Assert.Equal("default", Cell(cut, "defender-storage-scan", "Source"));
        Assert.Equal(ScanCellTypes.Forensic, SelectedOf(cut, "CELL type"));
    }

    [Fact]
    public async Task ResetChanges_DiscardsThem_AndIsOffUntilThereIsSomethingToDiscard()
    {
        var cut = RenderPanel();
        Assert.True(IsDisabled(Button(cut, "Reset changes")));
        await SwitchAsync(cut, Enabled("purview"), true);
        cut.WaitForAssertion(() => Assert.False(IsDisabled(Button(cut, "Reset changes"))), DispatcherWait);

        Button(cut, "Reset changes").Click();

        cut.WaitForAssertion(() => Assert.Equal(Nothing("validation-twin"), Snippet(cut)), DispatcherWait);
        Assert.Equal("default", Cell(cut, "purview", "Source"));
        Assert.True(IsOff(cut, Enabled("purview")));
        Assert.True(IsDisabled(Button(cut, "Reset changes")));
    }

    [Fact]
    public async Task Refresh_ReloadsThePanel_AndKeepsTheChanges()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("purview"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);

        Button(cut, "Refresh").Click();

        cut.WaitForAssertion(() => Assert.Equal(Catalog.Modules.Count, cut.FindAll("tbody tr").Count), DispatcherWait);
        Assert.Equal("override", Cell(cut, "purview", "Source"));
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    purview:\n      enabled: true\n", Snippet(cut));
    }

    [Fact]
    public async Task AResultThatArrivesLate_IsNotShownUnderAnotherCellType()
    {
        // The manifest is read again for each CELL type. The answer for the forensic type is still on its way when the person has
        // moved on to the analytics type, and it must not replace what the analytics type shows when it arrives.
        var late = new TaskCompletionSource<ScanProfileResolution>();
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-disable-recommended"));
        ManifestResolves("mfst-demo", "analytics", ModulesOf("valid-disable-recommended"));
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync("mfst-demo", "forensic", It.IsAny<CancellationToken>()))
            .Returns(late.Task);
        var cut = RenderPanel("mfst-demo");

        var forensic = PickAsync(cut, "CELL type", ScanCellTypes.Forensic);
        await PickAsync(cut, "CELL type", ScanCellTypes.Analytics);
        cut.WaitForAssertion(() => Assert.Contains("analytics", Snippet(cut), StringComparison.Ordinal), DispatcherWait);
        late.SetResult(Catalog.ResolveProfile(ScanCellTypes.Forensic));
        await forensic;

        Assert.Equal(ScanCellTypes.Analytics, SelectedOf(cut, "CELL type"));
        cut.WaitForAssertion(() => Assert.Equal(Header("analytics") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n", Snippet(cut)), DispatcherWait);
        Assert.False(IsOn(cut, Required("defender-storage-scan")));
    }

    [Fact]
    public async Task WhileTheManifestIsReadForAnotherCellType_NoRowOfTheOldOneIsShownUnderTheNewOne()
    {
        // A row of the validation twin under the forensic type would be edited as if it were a forensic row, so until the answer
        // for the new type arrives the panel shows that it is loading, with no row and no snippet.
        var late = new TaskCompletionSource<ScanProfileResolution>();
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-disable-recommended"));
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync("mfst-demo", "forensic", It.IsAny<CancellationToken>()))
            .Returns(late.Task);
        var cut = RenderPanel("mfst-demo");

        var forensic = PickAsync(cut, "CELL type", ScanCellTypes.Forensic);

        cut.WaitForAssertion(() => Assert.Empty(cut.FindAll("tbody tr")), DispatcherWait);
        Assert.Empty(cut.FindComponents<FluentTextArea>());
        Assert.Equal(ScanCellTypes.Forensic, SelectedOf(cut, "CELL type"));
        late.SetResult(Catalog.ResolveProfile(ScanCellTypes.Forensic));
        await forensic;

        cut.WaitForAssertion(() => Assert.Equal(Catalog.Modules.Count, cut.FindAll("tbody tr").Count), DispatcherWait);
        Assert.Equal(Nothing("forensic"), Snippet(cut));
    }

    [Fact]
    public async Task ResetChanges_OnAnOpenManifest_ReturnsToWhatTheManifestSays_NotToTheDefaults()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-disable-recommended"));
        var cut = RenderPanel("mfst-demo");
        Assert.True(IsDisabled(Button(cut, "Reset changes")));
        await SwitchAsync(cut, Enabled("purview"), true);
        await SwitchAsync(cut, Enabled("defender-storage-scan"), true);
        cut.WaitForAssertion(() => Assert.False(IsDisabled(Button(cut, "Reset changes"))), DispatcherWait);

        Button(cut, "Reset changes").Click();

        cut.WaitForAssertion(() => Assert.True(IsDisabled(Button(cut, "Reset changes"))), DispatcherWait);
        Assert.True(IsOff(cut, Enabled("defender-storage-scan")));
        Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source"));
        Assert.Equal("default", Cell(cut, "purview", "Source"));
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n", Snippet(cut));
    }

    [Fact]
    public async Task WhenAnotherManifestIsOpened_ThePanelReadsItsProfile_AndDropsTheChangesMadeOnTheFirst()
    {
        ManifestResolves("mfst-one", "validation-twin", ModulesOf("valid-disable-recommended"));
        ManifestResolves("mfst-two", "validation-twin", ModulesOf("valid-override-all-fields"));
        var cut = RenderPanel("mfst-one");
        await SwitchAsync(cut, Enabled("defender-sql"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-sql", "Source")), DispatcherWait);

        cut.Render(parameters => parameters.Add(panel => panel.ManifestId, "mfst-two"));

        cut.WaitForAssertion(() => ManifestServiceMock.Verify(service => service.ResolveScanProfileAsync("mfst-two", "validation-twin", It.IsAny<CancellationToken>()), Times.Once), DispatcherWait);
        cut.WaitForAssertion(() => Assert.True(IsOff(cut, Enabled("defender-ti"))), DispatcherWait);
        Assert.Equal("default", Cell(cut, "defender-sql", "Source"));
        Assert.True(IsOn(cut, Enabled("defender-storage-scan")));
    }

    [Fact]
    public async Task TheSourcePill_AlsoLooksDifferentForAnOverride_ThanForADefault_OnTopOfItsWords()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("purview"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);

        var overridden = RowOf(cut, "purview").QuerySelector("fluent-badge")!;
        var plain = RowOf(cut, "defender-posture").QuerySelector("fluent-badge")!;

        Assert.NotEqual(overridden.GetAttribute("style"), plain.GetAttribute("style"));
    }

    // ----- Combinations that are not valid -----

    [Theory]
    [InlineData("purview", "classification")]
    [InlineData("security-copilot", "ai-triage")]
    public async Task AnAdvisoryOnlyModule_CannotBeGatedOrRequired_BothControlsAreDisabled_WithTheReason(string id, string moduleClass)
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled(id), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, id, "Source")), DispatcherWait);

        Assert.False(Disabled(cut, Enabled(id)));
        Assert.True(Disabled(cut, ModeOf(id)));
        Assert.True(Disabled(cut, Required(id)));
        Assert.Equal($"Advisory only: a {moduleClass} module never gates a drill.", ReasonOf(cut, ModeOf(id)));
        Assert.Equal($"Advisory only: a {moduleClass} module is never required.", ReasonOf(cut, Required(id)));
        Assert.Equal(ScanModes.Advisory, SelectNamed(cut, ModeOf(id)).Instance.Value);
        Assert.True(IsOff(cut, Required(id)));
    }

    [Fact]
    public async Task ARequiredModule_CannotLeaveTheGateMode_UntilRequiredIsCleared()
    {
        var cut = RenderPanel();
        await PickAsync(cut, "CELL type", ScanCellTypes.RecoveryTwinPersistent);
        cut.WaitForAssertion(() => Assert.True(IsOn(cut, Required("defender-storage-scan"))), DispatcherWait);

        Assert.True(Disabled(cut, ModeOf("defender-storage-scan")));
        Assert.Equal("Required: clear Required to change the mode.", ReasonOf(cut, ModeOf("defender-storage-scan")));
        Assert.False(Disabled(cut, Required("defender-storage-scan")));

        await SwitchAsync(cut, Required("defender-storage-scan"), false);

        cut.WaitForAssertion(() => Assert.False(Disabled(cut, ModeOf("defender-storage-scan"))), DispatcherWait);
        Assert.Equal(Header("recovery-twin-persistent") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: true\n      required: false\n", Snippet(cut));
    }

    [Fact]
    public async Task AModuleInAdvisoryMode_CannotBeRequired_UntilItIsGated()
    {
        var cut = RenderPanel();

        Assert.True(Disabled(cut, Required("defender-posture")));
        Assert.Equal("Needs the gate mode: set the mode to gate first.", ReasonOf(cut, Required("defender-posture")));

        await ChooseAsync(cut, ModeOf("defender-posture"), ScanModes.Gate);

        cut.WaitForAssertion(() => Assert.False(Disabled(cut, Required("defender-posture"))), DispatcherWait);
        Assert.False(cut.Find($"[aria-label='{Required("defender-posture")}']").HasAttribute("aria-describedby"));
    }

    [Fact]
    public void AModuleThatIsSwitchedOff_HasItsModeAndRequiredDisabled_WithTheReason()
    {
        var cut = RenderPanel();

        Assert.True(Disabled(cut, ModeOf("purview")));
        Assert.True(Disabled(cut, Required("purview")));
        Assert.Equal("Switched off: switch it on to change this.", ReasonOf(cut, ModeOf("purview")));
        Assert.Equal("Switched off: switch it on to change this.", ReasonOf(cut, Required("purview")));
        Assert.False(Disabled(cut, Enabled("purview")));
        Assert.False(Disabled(cut, ModeOf("defender-posture")));
    }

    [Fact]
    public async Task AnInvalidChangeThatReachesTheHandlerAnyway_IsRefusedInTheServicesWords_AndChangesNothing()
    {
        var cut = RenderPanel();
        await PickAsync(cut, "CELL type", ScanCellTypes.Forensic);
        cut.WaitForAssertion(() => Assert.True(Disabled(cut, ModeOf("defender-storage-scan"))), DispatcherWait);
        var before = Snippet(cut);

        // The select is disabled, so no user can do this; a call that gets through is still refused by the catalog's rules.
        await ChooseAsync(cut, ModeOf("defender-storage-scan"), ScanModes.Advisory);

        cut.WaitForAssertion(() => Assert.Contains("Module 'defender-storage-scan': required:true needs mode 'gate'", Text(cut), StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(before, Snippet(cut));
        Assert.Equal(ScanModes.Gate, SelectNamed(cut, ModeOf("defender-storage-scan")).Instance.Value);
        Assert.Equal("default", Cell(cut, "defender-storage-scan", "Source"));
    }

    [Fact]
    public async Task AnAdvisoryOnlyModule_ThatIsGatedThroughTheHandler_IsRefusedInTheServicesWords_AndChangesNothing()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("defender-sensitive-data"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "defender-sensitive-data", "Source")), DispatcherWait);
        var before = Snippet(cut);

        await ChooseAsync(cut, ModeOf("defender-sensitive-data"), ScanModes.Gate);

        cut.WaitForAssertion(() => Assert.Contains("Module 'defender-sensitive-data': class classification is advisory only: mode 'gate' is not allowed", Text(cut), StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(before, Snippet(cut));
        Assert.Equal(ScanModes.Advisory, SelectNamed(cut, ModeOf("defender-sensitive-data")).Instance.Value);
        Assert.Equal("override", Cell(cut, "defender-sensitive-data", "Source"));
    }

    [Fact]
    public async Task ARefusal_GoesAwayWithTheNextChangeThatIsAccepted()
    {
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("defender-sensitive-data"), true);
        await ChooseAsync(cut, ModeOf("defender-sensitive-data"), ScanModes.Gate);
        cut.WaitForAssertion(() => Assert.Contains("is advisory only", Text(cut), StringComparison.Ordinal), DispatcherWait);

        await SwitchAsync(cut, Enabled("purview"), true);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        Assert.DoesNotContain("is advisory only: mode", Text(cut), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ASettingOfAModuleThatIsSwitchedOff_ThatReachesTheHandlerAnyway_ChangesNothing()
    {
        var cut = RenderPanel();

        await ChooseAsync(cut, ModeOf("purview"), ScanModes.Gate);
        await SwitchAsync(cut, Required("purview"), true);

        Assert.Equal(Nothing("validation-twin"), Snippet(cut));
        Assert.Equal("default", Cell(cut, "purview", "Source"));
        Assert.Empty(cut.FindAll("fluent-message-bar"));
    }

    // ----- A manifest that is open -----

    [Fact]
    public void ForAnOpenManifest_ThePanelShowsItsResolvedProfile_AndWhereEachSettingComesFrom()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-override-all-fields"));

        var cut = RenderPanel("mfst-demo");

        ManifestServiceMock.Verify(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()), Times.Once);
        foreach (var id in ManifestOverrides)
        {
            Assert.Equal("override", Cell(cut, id, "Source"));
        }

        Assert.Equal("default", Cell(cut, "defender-sql", "Source"));
        Assert.True(IsOn(cut, Required("defender-posture")));
        Assert.Equal(ScanModes.Gate, SelectNamed(cut, ModeOf("defender-posture")).Instance.Value);
        Assert.True(IsOff(cut, Enabled("defender-ti")));
        Assert.True(IsOn(cut, Enabled("purview")));
        Assert.Contains("Showing the scan profile of the manifest you opened.", Text(cut), StringComparison.Ordinal);
        Assert.Equal(
            Header("validation-twin")
            + "spec:\n  modules:\n    defender-posture:\n      enabled: true\n      mode: gate\n      required: true\n"
            + "    defender-storage-scan:\n      enabled: true\n      options:\n        maxScanGb: 100\n        timeoutMinutes: 45\n"
            + "    defender-ti:\n      enabled: false\n    purview:\n      enabled: true\n",
            Snippet(cut));
    }

    [Fact]
    public async Task ASettingThatTheManifestSpellsOutAtItsDefault_StaysAnOverrideUntilItIsTouched()
    {
        // The manifest says what the default says. The profile the services give calls it an override, and so does the panel.
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-passthrough"));
        var cut = RenderPanel("mfst-demo");

        Assert.Equal("override", Cell(cut, "defender-ti", "Source"));
        Assert.Equal(Nothing("validation-twin"), Snippet(cut));

        await SwitchAsync(cut, Enabled("defender-ti"), false);
        await SwitchAsync(cut, Enabled("defender-ti"), true);

        cut.WaitForAssertion(() => Assert.Equal("default", Cell(cut, "defender-ti", "Source")), DispatcherWait);
    }

    [Fact]
    public async Task ChangesMadeOnAnOpenManifest_StartFromWhatTheManifestSays()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-disable-recommended"));
        var cut = RenderPanel("mfst-demo");
        Assert.True(IsOff(cut, Enabled("defender-storage-scan")));

        await SwitchAsync(cut, Enabled("purview"), true);

        cut.WaitForAssertion(() => Assert.Equal(
            Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n    purview:\n      enabled: true\n",
            Snippet(cut)), DispatcherWait);
    }

    [Fact]
    public async Task ChangingTheCellType_ResolvesTheManifestAgainForTheNewCellType()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-override-all-fields"));
        ManifestResolves("mfst-demo", "forensic", ModulesOf("valid-override-all-fields"));
        var cut = RenderPanel("mfst-demo");

        await PickAsync(cut, "CELL type", ScanCellTypes.Forensic);

        cut.WaitForAssertion(() => ManifestServiceMock.Verify(service => service.ResolveScanProfileAsync("mfst-demo", "forensic", It.IsAny<CancellationToken>()), Times.Once), DispatcherWait);
        cut.WaitForAssertion(() => Assert.Equal(ScanCellTypes.Forensic, SelectedOf(cut, "CELL type")), DispatcherWait);
        Assert.Contains("written against the defaults of CELL type 'forensic'", Snippet(cut), StringComparison.Ordinal);
    }

    [Fact]
    public async Task Refresh_ResolvesTheManifestAgain_AndKeepsTheChangesMadeOnIt()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-disable-recommended"));
        var cut = RenderPanel("mfst-demo");
        await SwitchAsync(cut, Enabled("purview"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);

        Button(cut, "Refresh").Click();

        cut.WaitForAssertion(() => ManifestServiceMock.Verify(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()), Times.Exactly(2)), DispatcherWait);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        Assert.True(IsOff(cut, Enabled("defender-storage-scan")));
    }

    [Fact]
    public void TheWarningsOfAManifestProfile_AreShown_OneEach_AndStayAfterAChange()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-typo-warning"));

        var cut = RenderPanel("mfst-demo");

        var bars = cut.FindAll("fluent-message-bar");
        var bar = Assert.Single(bars);
        Assert.Equal("warning", bar.GetAttribute("intent"));
        Assert.Contains("Module key 'defender-storage-scn' is not a scan module and passes through unchanged; did you mean 'defender-storage-scan'?", bar.TextContent, StringComparison.Ordinal);
        Assert.Null(bar.QuerySelector("[slot='dismiss']"));
    }

    [Fact]
    public async Task TheWarningsOfAManifestProfile_StayAfterAChange()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-typo-warning"));
        var cut = RenderPanel("mfst-demo");

        await SwitchAsync(cut, Enabled("purview"), true);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        Assert.Single(cut.FindAll("fluent-message-bar"));
        Assert.Contains("did you mean 'defender-storage-scan'?", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void AManifestThatBreaksARule_ShowsTheRefusalInTheServicesWords_AndTheDefaultsInstead()
    {
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new ArgumentException("Unknown scan module 'defender-storage-scn'. Known: a, b", "manifestId"));

        var cut = RenderPanel("mfst-demo");

        var bar = Assert.Single(cut.FindAll("fluent-message-bar"));
        Assert.Equal("warning", bar.GetAttribute("intent"));
        Assert.Contains("Unknown scan module 'defender-storage-scn'. Known: a, b. The defaults for this CELL type are shown instead.", Words(bar.TextContent), StringComparison.Ordinal);
        Assert.DoesNotContain("manifestId", bar.TextContent, StringComparison.Ordinal);
        Assert.Equal("default", Cell(cut, "purview", "Source"));
        Assert.Equal(Nothing("validation-twin"), Snippet(cut));
    }

    [Fact]
    public void AManifestThatIsNotFound_ShowsTheRefusal_AndTheDefaultsInstead()
    {
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync("mfst-gone", "validation-twin", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new NotFoundException("Manifest 'mfst-gone' not found."));

        var cut = RenderPanel("mfst-gone");

        Assert.Contains("Manifest 'mfst-gone' not found. The defaults for this CELL type are shown instead.", Words(Assert.Single(cut.FindAll("fluent-message-bar")).TextContent), StringComparison.Ordinal);
    }

    [Fact]
    public void AnUnexpectedFailure_ShowsAFixedMessage_NeverTheTextOfTheException()
    {
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("the cosmos account cosmos-forge-dev refused the connection"));

        var cut = RenderPanel("mfst-demo");

        var text = Words(Assert.Single(cut.FindAll("fluent-message-bar")).TextContent);
        Assert.Contains("Couldn't resolve the scan profile of the manifest. Try again, and tell your platform administrator if it keeps happening. The defaults for this CELL type are shown instead.", text, StringComparison.Ordinal);
        Assert.DoesNotContain("cosmos-forge-dev", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Refresh_AfterAFailedLoad_RecoversWhenTheManifestResolves()
    {
        ManifestServiceMock
            .SetupSequence(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new NotFoundException("Manifest 'mfst-demo' not found."))
            .ReturnsAsync(Catalog.ResolveProfile(ScanCellTypes.ValidationTwin, ModulesOf("valid-disable-recommended")));
        var cut = RenderPanel("mfst-demo");
        Assert.NotEmpty(cut.FindAll("fluent-message-bar"));

        Button(cut, "Refresh").Click();

        cut.WaitForAssertion(() => Assert.Empty(cut.FindAll("fluent-message-bar")), DispatcherWait);
        Assert.True(IsOff(cut, Enabled("defender-storage-scan")));
        Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source"));
    }

    [Fact]
    public void ADraft_NeverAsksTheManifestService()
    {
        var cut = RenderPanel();

        ManifestServiceMock.Verify(service => service.ResolveScanProfileAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        Assert.Contains("No manifest is open, so this starts from the defaults of the CELL type.", Text(cut), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ThroughTheRealManifestService_ARealManifestsOverridesAreShown()
    {
        // The deployed wiring: the real manifest service holds a real manifest and the real catalog, as the app builds them.
        var service = new ManifestService(new InMemoryManifestSigner(), new InMemoryManifestSealStore(TimeProvider.System), TimeProvider.System, customers: null, scanCatalog: Catalog);
        var manifest = await service.CreateAsync("cust-1", "Contoso", "recovery:\n  mode: basic\nspec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n    purview:\n      enabled: true\n", Xunit.TestContext.Current.CancellationToken);
        Services.AddSingleton<IManifestService>(service);

        var cut = RenderPanel(manifest.Id);

        Assert.Equal("override", Cell(cut, "defender-storage-scan", "Source"));
        Assert.True(IsOff(cut, Enabled("defender-storage-scan")));
        Assert.Equal("override", Cell(cut, "purview", "Source"));
        Assert.Equal("default", Cell(cut, "defender-posture", "Source"));
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n    purview:\n      enabled: true\n", Snippet(cut));
    }

    [Fact]
    public async Task ThroughTheRealManifestService_AManifestThatBreaksARuleIsRefusedInTheServicesWords()
    {
        var service = new ManifestService(new InMemoryManifestSigner(), new InMemoryManifestSealStore(TimeProvider.System), TimeProvider.System, customers: null, scanCatalog: Catalog);
        var manifest = await service.CreateAsync("cust-1", "Contoso", "recovery:\n  mode: basic\nspec:\n  modules:\n    purview:\n      enabled: true\n      mode: gate\n", Xunit.TestContext.Current.CancellationToken);
        Services.AddSingleton<IManifestService>(service);

        var cut = RenderPanel(manifest.Id);

        Assert.Contains("Module 'purview': class classification is advisory only: mode 'gate' is not allowed.", Text(cut), StringComparison.Ordinal);
        Assert.Contains("The defaults for this CELL type are shown instead.", Text(cut), StringComparison.Ordinal);
        Assert.Equal("default", Cell(cut, "purview", "Source"));
        Assert.Equal(Nothing("validation-twin"), Snippet(cut));
    }

    // ----- The details of a module, in a blade -----

    private static string OpenerOf(ScanModuleDetail module) => $"fluent-button[aria-label='Show details of {module.DisplayName}']";

    private static ScanModuleDetail ModuleOf(string id) => Catalog.Modules.Single(candidate => candidate.Id == id);

    /// <summary>Renders the blade host and the panel, and clicks the name of the module in the panel.</summary>
    private (IRenderedComponent<BladeHost> Host, IRenderedComponent<ScanModulesPanel> Panel) OpenBladeOf(string id)
    {
        var host = Render<BladeHost>();
        var panel = RenderPanel();

        panel.Find(OpenerOf(ModuleOf(id))).Click();

        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);
        return (host, panel);
    }

    private static string Display(JsonElement value) => value.ValueKind == JsonValueKind.String ? value.GetString()! : value.GetRawText();

    // A module that the test writes, with a value in every member of the descriptor that the blade shows and none that a shipped descriptor has,
    // so a row that showed another member is told at once, and what the test expects is what it wrote and never what the repository's
    // descriptors say today or after scan descriptor implementation edits some of them (their status, their options and their billing notes).
    private static JsonObject BladeFixture() => TempCatalog.Descriptor("blade-fixture", descriptor =>
    {
        descriptor["displayName"] = "Blade fixture scan";
        descriptor["priority"] = "P3";
        descriptor["status"] = "in-development";
        descriptor["class"] = "vulnerability";
        descriptor["appliesTo"] = new JsonArray("vm-disk", "database");
        descriptor["verdictSource"] = "source-side";
        descriptor["weight"] = 7;
        descriptor["docs"] = new JsonArray("S02", "S09");
        descriptor["billing"] = new JsonObject { ["model"] = "standing", ["unit"] = "vCore hour", ["notes"] = "Billed for each hour that the fixture scan runs" };
        descriptor["prerequisites"] = new JsonArray(
            new JsonObject { ["id"] = "plan", ["kind"] = "defender-plan", ["description"] = "The plan of the fixture is enabled" },
            new JsonObject { ["id"] = "regions", ["kind"] = "region", ["description"] = "The region is one that the fixture supports", ["values"] = new JsonArray("westeurope", "northeurope") });
        descriptor["egress"] = new JsonArray("*.fixture.example", "api.fixture.example");
        descriptor["identityRoles"] = new JsonArray(
            new JsonObject { ["kind"] = "custom", ["name"] = "Fixture Scan Role", ["scope"] = "twin-resource-group", ["actions"] = new JsonArray("Fixture/things/read", "Fixture/things/scan/action"), ["reason"] = "Run the fixture scan" },
            new JsonObject { ["kind"] = "builtin", ["name"] = "Fixture Reader", ["scope"] = "workspace", ["reason"] = "Read what the fixture scan found" });
        descriptor["options"] = new JsonObject
        {
            ["defaults"] = new JsonObject { ["strict"] = true, ["depth"] = 4, ["label"] = "deep" },
            ["schema"] = new JsonObject
            {
                ["type"] = "object",
                ["additionalProperties"] = false,
                ["properties"] = new JsonObject
                {
                    ["strict"] = new JsonObject { ["type"] = "boolean" },
                    ["depth"] = new JsonObject { ["type"] = "integer", ["minimum"] = 1, ["maximum"] = 9 },
                    ["label"] = new JsonObject { ["enum"] = new JsonArray("deep", "shallow") },
                },
            },
        };
    });

    // A module with nothing to list: no prerequisite, no host, no role and no option.
    private static JsonObject BareFixture() => TempCatalog.Descriptor("bare-fixture", descriptor =>
    {
        descriptor["prerequisites"] = new JsonArray();
        descriptor["egress"] = new JsonArray();
        descriptor["identityRoles"] = new JsonArray();
        descriptor["options"] = new JsonObject
        {
            ["defaults"] = new JsonObject(),
            ["schema"] = new JsonObject { ["type"] = "object", ["additionalProperties"] = false, ["properties"] = new JsonObject() },
        };
    });

    [Fact]
    public void AModulesNameOpensItsBlade_NotADialog_WithTheModulesDetail()
    {
        var module = ModuleOf("defender-storage-scan");
        var host = Render<BladeHost>();
        var cut = RenderPanel();
        Assert.Empty(Blades.Stack);

        cut.Find(OpenerOf(module)).Click();

        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);
        var entry = Assert.Single(Blades.Stack);
        Assert.Equal(typeof(ScanModuleBlade), entry.BladeType);
        Assert.Same(module, entry.Parameters["Module"]);
        Assert.Empty(host.FindAll("fluent-dialog"));
        var blade = host.Find(".forge-blade");
        Assert.Equal("dialog", blade.GetAttribute("role"));
        Assert.Equal(module.DisplayName, Words(blade.QuerySelector("h5")!.TextContent));
        Assert.Contains($"{module.Id} · {module.Priority} · {module.Status}", Words(blade.TextContent), StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheBlade_ShowsWhatTheModuleDoes_WhatItBills_WhatItNeeds_WhereItGoes_WhoItRunsAs_AndItsOptions()
    {
        using var temp = TempCatalog.With(BladeFixture());
        var module = Assert.Single(new ScanCatalogService(temp.Path).Modules);

        var host = await OpenAsync<ScanModuleBlade>(new { Module = module });

        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);
        Assert.Equal("Blade fixture scan", Words(host.Find(".forge-blade h5").TextContent));
        Assert.Contains("blade-fixture · P3 · in-development", Words(host.Find(".forge-blade").TextContent), StringComparison.Ordinal);
        var pairs = Pairs(host);
        Assert.Equal("vulnerability", pairs["Class"]);
        Assert.Equal("vm-disk, database", pairs["Inspects"]);
        Assert.Equal("source-side", pairs["Verdict source"]);
        Assert.Equal("7", pairs["Weight"]);
        Assert.Equal("in-development", pairs["Catalog status"]);
        Assert.Equal("S02, S09", pairs["Documentation surfaces"]);
        Assert.Equal("standing", pairs["Billing model"]);
        Assert.Equal("vCore hour", pairs["Billing unit"]);
        Assert.Equal("Billed for each hour that the fixture scan runs", pairs["Billing notes"]);
        Assert.Equal(
            [
                "defender-plan The plan of the fixture is enabled",
                "region The region is one that the fixture supports Values: westeurope, northeurope",
            ],
            ItemsOf(host, "Prerequisites"));
        Assert.Equal(["*.fixture.example", "api.fixture.example"], ItemsOf(host, "Network egress"));
        Assert.DoesNotContain("None beyond", Words(SectionOf(host, "Network egress").TextContent), StringComparison.Ordinal);
        Assert.Equal(
            [
                "Fixture Scan Role (custom) on twin-resource-group: Run the fixture scan Actions: Fixture/things/read; Fixture/things/scan/action",
                "Fixture Reader (builtin) on workspace: Read what the fixture scan found",
            ],
            ItemsOf(host, "Identity roles"));
        Assert.Equal(["depth 4", "label deep", "strict true"], ItemsOf(host, "Options"));
    }

    [Fact]
    public async Task TheBlade_OfAModuleWithNothingToList_SaysInWordsThatItNeedsNothingBeyondTheDrillRunner()
    {
        using var temp = TempCatalog.With(BareFixture());
        var module = Assert.Single(new ScanCatalogService(temp.Path).Modules);

        var host = await OpenAsync<ScanModuleBlade>(new { Module = module });

        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);
        Assert.All(["Prerequisites", "Network egress", "Identity roles", "Options"], heading => Assert.Empty(ItemsOf(host, heading)));
        Assert.Contains("The module needs nothing beyond the drill runner.", Words(SectionOf(host, "Prerequisites").TextContent), StringComparison.Ordinal);
        Assert.Contains("None beyond the baseline the drill runner already reaches.", Words(SectionOf(host, "Network egress").TextContent), StringComparison.Ordinal);
        Assert.Contains("The module needs no role beyond the drill runner's own.", Words(SectionOf(host, "Identity roles").TextContent), StringComparison.Ordinal);
        Assert.Contains("The module has no options.", Words(SectionOf(host, "Options").TextContent), StringComparison.Ordinal);
    }

    [Fact]
    public void TheBlade_SaysThatThePrerequisitesAreCheckedWhenADrillRuns_AndNeverClaimsThemMet()
    {
        var (host, _) = OpenBladeOf("defender-storage-scan");

        var blade = Words(host.Find(".forge-blade").TextContent);

        Assert.Contains("The catalog lists what a module needs. Whether it is in place is checked when a drill runs, not here.", Words(SectionOf(host, "Prerequisites").TextContent), StringComparison.Ordinal);
        foreach (var claim in ClaimsOfBeingMet)
        {
            Assert.DoesNotContain(claim, blade, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public void TheBlade_SaysThatTheScriptThatImplementsTheModuleIsCheckedWhenADrillRuns_NotHere()
    {
        var (host, _) = OpenBladeOf("defender-storage-scan");

        var words = Words(SectionOf(host, "Prerequisites").TextContent);

        Assert.Contains("The script that implements the module is checked then too.", words, StringComparison.Ordinal);
        Assert.DoesNotContain("profile alone", Words(host.Find(".forge-blade").TextContent), StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void TheBlade_NamesTheHostsAModuleContacts_WhenItContactsAny()
    {
        var (host, _) = OpenBladeOf("purview");

        Assert.Equal(["*.purview.azure.com"], ItemsOf(host, "Network egress"));
        Assert.DoesNotContain("None beyond", Words(SectionOf(host, "Network egress").TextContent), StringComparison.Ordinal);
    }

    [Fact]
    public void TheBlade_ShowsTheValuesOfAPrerequisite_WhenTheDescriptorHasThem()
    {
        var module = Catalog.Modules.First(candidate => candidate.Prerequisites.Any(prerequisite => prerequisite.Values is { Count: > 0 }));
        var (host, _) = OpenBladeOf(module.Id);

        var prerequisite = module.Prerequisites.First(candidate => candidate.Values is { Count: > 0 });

        Assert.Contains(ItemsOf(host, "Prerequisites"), item => item == $"{prerequisite.Kind} {prerequisite.Description} Values: {string.Join(", ", prerequisite.Values!)}");
    }

    [Theory]
    [MemberData(nameof(ModuleIds))]
    public void TheBlade_OpensForEveryModuleOfTheCatalog_AndShowsWhatItsDescriptorSays(string id)
    {
        var module = ModuleOf(id);

        var (host, _) = OpenBladeOf(id);

        Assert.Equal(module.DisplayName, Words(host.Find(".forge-blade h5").TextContent));
        Assert.Contains($"{module.Id} · {module.Priority} · {module.Status}", Words(host.Find(".forge-blade").TextContent), StringComparison.Ordinal);
        var pairs = Pairs(host);
        Assert.Equal(module.Class, pairs["Class"]);
        Assert.Equal(string.Join(", ", module.AppliesTo), pairs["Inspects"]);
        Assert.Equal(module.VerdictSource, pairs["Verdict source"]);
        Assert.Equal(module.Weight.ToString("0.##", CultureInfo.InvariantCulture), pairs["Weight"]);
        Assert.Equal(module.Status, pairs["Catalog status"]);
        Assert.Equal(string.Join(", ", module.Docs), pairs["Documentation surfaces"]);
        Assert.Equal(module.Billing.Model, pairs["Billing model"]);
        Assert.Equal(module.Billing.Unit, pairs["Billing unit"]);
        Assert.Equal(module.Billing.Notes, pairs["Billing notes"]);
        Assert.Equal(
            module.Prerequisites.Select(prerequisite => $"{prerequisite.Kind} {prerequisite.Description}" + (prerequisite.Values is { Count: > 0 } ? $" Values: {string.Join(", ", prerequisite.Values)}" : string.Empty)),
            ItemsOf(host, "Prerequisites"));
        Assert.Equal(module.Egress, ItemsOf(host, "Network egress"));
        Assert.Equal(
            module.IdentityRoles.Select(role => $"{role.Name} ({role.Kind}) on {role.Scope}: {role.Reason}" + (role.Actions is { Count: > 0 } ? $" Actions: {string.Join("; ", role.Actions)}" : string.Empty)),
            ItemsOf(host, "Identity roles"));
        Assert.Equal(
            module.Options.Defaults.EnumerateObject().OrderBy(option => option.Name, StringComparer.Ordinal).Select(option => $"{option.Name} {Display(option.Value)}"),
            ItemsOf(host, "Options"));
    }

    [Fact]
    public async Task TheBlade_ShowsAFractionalWeightWithAPoint_WhateverTheCurrentCulture()
    {
        // The weight is a number of the catalog, shown the same to every reader. The catalog's own weights are whole numbers, so the
        // module here has a weight that a culture with a decimal comma would spell differently.
        var german = new CultureInfo("de-DE");
        Assert.Equal(",", german.NumberFormat.NumberDecimalSeparator);
        var module = ModuleOf("purview") with { Weight = 0.5 };
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = german;

            var host = await OpenAsync<ScanModuleBlade>(new { Module = module });

            host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);
            Assert.Equal("0.5", Pairs(host)["Weight"]);
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void ClosingTheBlade_LeavesThePanelAsItWas_AndTheOpenerIsStillThereWithItsName()
    {
        var module = ModuleOf("purview");
        var (host, cut) = OpenBladeOf("purview");
        JSInterop.VerifyInvoke("forgeBlades.open");
        JSInterop.VerifyNotInvoke("forgeBlades.close");

        host.Find("fluent-button[aria-label='Close blade']").Click();

        host.WaitForAssertion(() => Assert.Empty(host.FindAll(".forge-blade")), DispatcherWait);
        Assert.Empty(Blades.Stack);
        host.WaitForAssertion(() => JSInterop.VerifyInvoke("forgeBlades.close"), DispatcherWait);
        Assert.Equal(module.DisplayName, cut.Find(OpenerOf(module)).TextContent.Trim());
        Assert.False(cut.Find(OpenerOf(module)).HasAttribute("disabled"));
        Assert.Equal(Catalog.Modules.Count, cut.FindAll("tbody tr").Count);
    }

    [Fact]
    public async Task TheBladesCloseButton_AlsoClosesIt_AndTheChangesMadeInThePanelSurvive()
    {
        var host = Render<BladeHost>();
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("purview"), true);
        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        cut.Find(OpenerOf(ModuleOf("purview"))).Click();
        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);

        Button(host, "Close").Click();

        host.WaitForAssertion(() => Assert.Empty(host.FindAll(".forge-blade")), DispatcherWait);
        Assert.Empty(Blades.Stack);
        Assert.Equal("override", Cell(cut, "purview", "Source"));
        Assert.Contains("purview:", Snippet(cut), StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheBlade_WithNoModule_SaysSoInsteadOfBreaking()
    {
        var host = await OpenAsync<ScanModuleBlade>();

        Assert.Single(host.FindAll(".forge-blade"));
        Assert.Contains("No scan module is selected.", Words(host.Find(".forge-blade").TextContent), StringComparison.Ordinal);
        Assert.Empty(host.FindAll(".forge-detail-row"));
    }

    // ----- The snippet box -----

    // The accessible name of the box has to come from a real label: Fluent UI Blazor puts an aria-label that is spelled on the component
    // on the host element only, and the text area inside its shadow DOM then has no name (seen in a real browser on 2026-11-03). A bUnit
    // test cannot see that shadow DOM, so these tests hold the contract that can be seen here: the Label of the component, and in the
    // markup a label element with that text that points at the id of the box, which is what makes the inner text area carry the name.
    internal const string SnippetLabel = "Scan modules snippet";

    [Fact]
    public void TheSnippet_IsShownInAReadOnlyBox_WithAnInstructionToSelectAllAndCopy()
    {
        var cut = RenderPanel();

        var box = cut.Find("fluent-textarea");
        Assert.True(box.HasAttribute("readonly"));
        Assert.Equal(SnippetLabel, cut.FindComponent<FluentTextArea>().Instance.Label);
        var text = Text(cut);
        Assert.Contains("Click in the box, press Ctrl+A to select all, then Ctrl+C to copy.", text, StringComparison.Ordinal);
        Assert.Contains("Paste it into the manifest YAML, merging its entries into the spec.modules section if the manifest already has one.", text, StringComparison.Ordinal);
        Assert.Equal(Nothing("validation-twin"), Snippet(cut));
    }

    [Fact]
    public void TheSnippetBox_IsNamedByARealLabel_ThatPointsAtItsId_AndIsTheOnlyPlaceItsWordsAreShown()
    {
        var cut = RenderPanel();

        var box = cut.Find("fluent-textarea");
        Assert.False(string.IsNullOrWhiteSpace(box.Id), "the box has no id for a label to point at");
        var label = Assert.Single(cut.FindAll("label"), candidate => candidate.GetAttribute("for") == box.Id);
        Assert.Equal(SnippetLabel, Words(label.TextContent));
        Assert.Equal("fluent-field", box.ParentElement?.LocalName);
        Assert.Same(box.ParentElement, label.ParentElement);
        // The label is the heading that a sighted user sees, so the same words are not drawn a second time beside it.
        Assert.Equal(1, Text(cut).Split(SnippetLabel, StringSplitOptions.None).Length - 1);
        Assert.True(!box.HasAttribute("aria-label") || box.GetAttribute("aria-label") == SnippetLabel, "the host names the box differently from its label");
        Assert.DoesNotContain(cut.FindAll("h1, h2, h3, h4, h5, h6, [role=heading]"), heading => Words(heading.TextContent) == "Snippet");
    }

    // ----- Honesty, controls and the command bar -----

    [Fact]
    public async Task EveryInteractiveControl_HasAnAccessibleName_InThePanelAndInTheBlade()
    {
        var host = Render<BladeHost>();
        var cut = RenderPanel();
        await SwitchAsync(cut, Enabled("purview"), true);
        cut.Find(OpenerOf(ModuleOf("defender-storage-scan"))).Click();
        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);

        var unnamed = ControlsWithoutAName(cut).Concat(ControlsWithoutAName(host)).ToList();

        Assert.True(unnamed.Count == 0, "Controls with no accessible name: " + string.Join(" | ", unnamed));
        Assert.Equal(Catalog.Modules.Count * 2, cut.FindAll("fluent-switch").Count);
        Assert.Equal(Catalog.Modules.Count + 1, cut.FindAll("fluent-dropdown").Count);
    }

    private static IEnumerable<string> ControlsWithoutAName(IRenderedComponent<IComponent> cut)
    {
        foreach (var control in cut.FindAll("fluent-button, fluent-switch, fluent-checkbox, fluent-dropdown, fluent-select, fluent-textarea, fluent-text-input, fluent-combobox, a[href], button, input, select, textarea"))
        {
            // A host aria-label does not name a Fluent text area: the text area in its shadow DOM stays unnamed in a real browser, so only a label counts for it.
            var name = control.LocalName == "fluent-textarea" ? null : control.GetAttribute("aria-label");
            if (string.IsNullOrWhiteSpace(name) && !string.IsNullOrEmpty(control.Id))
            {
                name = cut.FindAll("label").FirstOrDefault(label => label.GetAttribute("for") == control.Id)?.TextContent;
            }

            if (string.IsNullOrWhiteSpace(name) && control.ParentElement?.LocalName == "fluent-field")
            {
                name = control.ParentElement.QuerySelector("label")?.TextContent;
            }

            if (string.IsNullOrWhiteSpace(name) && control.LocalName is "fluent-button" or "button" or "a")
            {
                name = control.TextContent;
            }

            if (string.IsNullOrWhiteSpace(name))
            {
                var outer = Words(control.OuterHtml);
                yield return outer[..Math.Min(120, outer.Length)];
            }
        }
    }

    [Fact]
    public void TheCommandBar_PutsRefreshFirst_ThenResetChanges_AndSitsAloneInItsBlockSoItDoesNotCoverThePagesBar()
    {
        var cut = RenderPanel();

        var bar = cut.Find(".forge-command-bar");
        Assert.Equal(["Refresh", "Reset changes"], bar.QuerySelectorAll(".forge-command-bar__primary fluent-button").Select(button => button.TextContent.Trim()));
        Assert.Equal(1, bar.ParentElement!.ChildElementCount);
    }

    [Fact]
    public void EveryStateOnTheScreen_IsAlsoInWords_SoNoneRestsOnColourAlone()
    {
        var cut = RenderPanel();

        foreach (var module in Catalog.Modules)
        {
            // The source is a pill with its own text, and whether the module will run is a sentence of its own.
            Assert.Contains(Cell(cut, module.Id, "Source"), Sources);
            Assert.Matches("^(Yes|No: (Switched off|Not implemented yet))$", Cell(cut, module.Id, "Will run"));
            Assert.Equal("fluent-badge", RowOf(cut, module.Id).QuerySelectorAll("td")[5].QuerySelector("fluent-badge")!.LocalName);
        }

        var pill = cut.Find("tbody tr fluent-badge");
        Assert.Matches("^(default|override)$", pill.TextContent.Trim());
    }

    [Fact]
    public async Task AnOperator_CanUseThePanel_BecauseItChangesNothing()
    {
        var auth = this.AddAuthorization();
        auth.SetAuthorized("operator-user");
        auth.SetRoles(ForgeRoles.Operator);
        var cut = RenderPanel();

        await SwitchAsync(cut, Enabled("purview"), true);

        cut.WaitForAssertion(() => Assert.Equal("override", Cell(cut, "purview", "Source")), DispatcherWait);
        Assert.Contains("purview:", Snippet(cut), StringComparison.Ordinal);
    }

    [Fact]
    public async Task NothingThePanelDoes_ChangesAManifest_OrCallsAnythingButTheReadsItNames()
    {
        ManifestResolves("mfst-demo", "validation-twin", ModulesOf("valid-override-all-fields"));
        ManifestResolves("mfst-demo", "forensic", ModulesOf("valid-override-all-fields"));
        var cut = RenderPanel("mfst-demo");

        await SwitchAsync(cut, Enabled("purview"), false);
        await SwitchAsync(cut, Enabled("defender-sql"), true);
        await ChooseAsync(cut, ModeOf("defender-sql"), ScanModes.Gate);
        Button(cut, "Reset changes").Click();
        await PickAsync(cut, "CELL type", ScanCellTypes.Forensic);
        Button(cut, "Refresh").Click();
        cut.Find(OpenerOf(ModuleOf("purview"))).Click();

        var called = ManifestServiceMock.Invocations.Select(invocation => invocation.Method.Name).Distinct().ToList();
        Assert.Equal(["ResolveScanProfileAsync"], called);
        Assert.Empty(CustomerServiceMock.Invocations);
        Assert.Empty(CellServiceMock.Invocations);
        Assert.Empty(DrServiceMock.Invocations);
        Assert.Empty(PluginServiceMock.Invocations);
        Assert.Empty(RecoveryServiceMock.Invocations);
        Assert.Empty(InfraServiceMock.Invocations);
        Assert.Empty(AgentCatalogServiceMock.Invocations);
        Assert.Empty(MemoryExplorerServiceMock.Invocations);
    }
}

/// <summary>
/// The scan panel in a portal whose scan catalog is empty, which is what <see cref="PageTestBase"/> sets up: the pages that show
/// the panel keep working, and the panel says that there is nothing to configure instead of showing an empty grid.
/// </summary>
public sealed class ScanModulesPanelEmptyCatalogTests : PageTestBase
{
    [Fact]
    public void WithoutAnyModule_ThePanelShowsItsEmptyState_NotAnEmptyGrid()
    {
        var cut = Render<ScanModulesPanel>();

        Assert.Contains("No scan modules in the catalog", PanelText.Words(cut.Markup), StringComparison.Ordinal);
        Assert.Contains("The catalog holds no scan module, so there is nothing to configure here.", PanelText.Words(cut.Markup), StringComparison.Ordinal);
        Assert.Empty(cut.FindAll("table"));
        Assert.Empty(cut.FindAll("fluent-switch"));
        Assert.Equal(["Refresh", "Reset changes"], cut.FindAll(".forge-command-bar__primary fluent-button").Select(button => button.TextContent.Trim()));
        ScanCatalogServiceMock.Verify(service => service.ResolveProfile(It.IsAny<string>(), It.IsAny<IReadOnlyDictionary<string, JsonElement>?>()), Times.Never);
    }

    [Fact]
    public void TheEmptyPanel_StillSaysWhatItIs_AndThatItChangesNothing()
    {
        var cut = Render<ScanModulesPanel>();

        Assert.Equal("Scan modules", PanelText.Words(cut.Find("h6").TextContent));
        Assert.Contains("Nothing here changes the manifest.", PanelText.Words(string.Concat(cut.Nodes.Select(node => node.TextContent))), StringComparison.Ordinal);
    }
}

/// <summary>The Manifest Designer shows the scan panel, passes it the manifest that is open, and keeps what it had.</summary>
public sealed class ManifestDesignerScanPanelTests : PageTestBase
{
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    public ManifestDesignerScanPanelTests() => Services.AddSingleton<IScanCatalogService>(Catalog);

    [Fact]
    public void TheDesigner_ShowsTheScanPanel_BesideItsOtherSections()
    {
        var cut = Render<ManifestDesigner>();

        cut.WaitForAssertion(() => Assert.Equal(Catalog.Modules.Count, cut.FindAll("tbody tr").Count), DispatcherWait);
        Assert.Contains("Scan modules", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("Validation", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("Resolved Modules", cut.Markup, StringComparison.Ordinal);
        Assert.Null(cut.FindComponent<ScanModulesPanel>().Instance.ManifestId);
    }

    [Fact]
    public void TheDesigner_HandsTheManifestThatIsOpen_ToThePanel()
    {
        ManifestServiceMock
            .Setup(service => service.GetByIdAsync("mfst-demo", It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Manifest { Id = "mfst-demo", CustomerId = "cust-1", Name = "Demo", Version = "1.0.0", TemplateType = "tmpl-basic", YamlContent = "recovery:\n  mode: basic", IsValid = true });
        ManifestServiceMock
            .Setup(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()))
            .ReturnsAsync(Catalog.ResolveProfile(ScanCellTypes.ValidationTwin));
        var navigation = Services.GetRequiredService<NavigationManager>();
        navigation.NavigateTo(navigation.GetUriWithQueryParameter("id", "mfst-demo"));

        var cut = Render<ManifestDesigner>();

        cut.WaitForAssertion(() => Assert.Equal("mfst-demo", cut.FindComponent<ScanModulesPanel>().Instance.ManifestId), DispatcherWait);
        cut.WaitForAssertion(() => ManifestServiceMock.Verify(service => service.ResolveScanProfileAsync("mfst-demo", "validation-twin", It.IsAny<CancellationToken>()), Times.Once), DispatcherWait);
        Assert.Contains("Showing the scan profile of the manifest you opened.", PanelText.Words(string.Concat(cut.Nodes.Select(node => node.TextContent))), StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheDesigner_WritesNothing_WhateverThePanelDoes()
    {
        var cut = Render<ManifestDesigner>();
        cut.WaitForAssertion(() => Assert.Equal(Catalog.Modules.Count, cut.FindAll("tbody tr").Count), DispatcherWait);
        var purview = cut.FindComponents<FluentSwitch>().Single(candidate => LabelOf(candidate.Instance.AdditionalAttributes) == "Enabled for purview");

        await cut.InvokeAsync(() => purview.Instance.ValueChanged.InvokeAsync(true));

        var snippet = cut.FindComponents<FluentTextArea>().Single(area => area.Instance.Label == ScanModulesPanelTests.SnippetLabel);
        cut.WaitForAssertion(() => Assert.Contains("purview:", snippet.Instance.Value, StringComparison.Ordinal), DispatcherWait);
        ManifestServiceMock.Verify(service => service.CreateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.Verify(service => service.CreateFromTemplateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.Verify(service => service.PublishAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        Assert.DoesNotContain(ManifestServiceMock.Invocations, invocation => invocation.Method.Name != nameof(IManifestService.ResolveScanProfileAsync));
    }

    private static string? LabelOf(IReadOnlyDictionary<string, object>? attributes) =>
        attributes is not null && attributes.TryGetValue("aria-label", out var label) ? label?.ToString() : null;
}

/// <summary>Reads rendered text the way a person does, with every run of white space as one space.</summary>
internal static class PanelText
{
    public static string Words(string text) => string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}
