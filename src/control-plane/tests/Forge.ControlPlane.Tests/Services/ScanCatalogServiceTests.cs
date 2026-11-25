using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The scan catalog service reads the scan engine descriptors once and answers from memory. The
/// expectations in these tests come from the descriptor files themselves, read here with <see cref="JsonDocument"/> and not
/// through the service, so a service that loses or reorders a field fails. The values of the vocabularies (CELL types, modes,
/// priorities and so on) are typed in the tests on purpose: they are what the contracts say, and a constant that drifts from
/// them fails. Malformed descriptors are made in a folder of their own under the system temp folder.
/// </summary>
public sealed class ScanCatalogServiceTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static ScanCatalogService LoadSource() => new(ScanSourceCatalog.Directory);

    private static string[] Strings(JsonElement array) => [.. array.EnumerateArray().Select(item => item.GetString()!)];

    private static string TextOf(Exception exception) => ServiceErrors.MessageOf(exception);

    // ----- Loading -----

    [Fact]
    public void Constructor_RealDescriptors_LoadsEveryDescriptorOfTheSource()
    {
        var catalog = LoadSource();

        Assert.NotEmpty(ScanSourceCatalog.Ids);
        Assert.Equal(ScanSourceCatalog.Ids, catalog.Modules.Select(module => module.Id));
    }

    [Fact]
    public void FromDefaultDirectory_LoadsTheCopyThatShipsWithTheApp()
    {
        var shipped = ScanCatalogService.FromDefaultDirectory();

        Assert.Equal(ScanSourceCatalog.Ids, shipped.Modules.Select(module => module.Id));
    }

    [Fact]
    public void DefaultDirectory_IsTheCatalogFolderBesideTheApp()
    {
        Assert.Equal(Path.Combine(AppContext.BaseDirectory, "Catalog", "scan-engines"), ScanCatalogService.DefaultDirectory);
    }

    // ----- ListAsync -----

    [Fact]
    public async Task ListAsync_NoFilter_ReturnsEveryModuleOrderedByIdWithTheFieldsOfItsDescriptor()
    {
        var list = await LoadSource().ListAsync(ct: Ct);

        Assert.Equal(ScanSourceCatalog.Ids, list.Select(module => module.Id));
        Assert.Equal(ScanSourceCatalog.Ids.OrderBy(id => id, StringComparer.Ordinal), list.Select(module => module.Id));
        foreach (var module in list)
        {
            var json = ScanSourceCatalog.Read(module.Id);
            Assert.Equal(json.GetProperty("displayName").GetString(), module.DisplayName);
            Assert.Equal(json.GetProperty("priority").GetString(), module.Priority);
            Assert.Equal(json.GetProperty("group").GetString(), module.Group);
            Assert.Equal(json.GetProperty("status").GetString(), module.Status);
            Assert.Equal(json.GetProperty("class").GetString(), module.Class);
            Assert.Equal(Strings(json.GetProperty("appliesTo")), module.AppliesTo);
            Assert.Equal(json.GetProperty("billing").GetProperty("model").GetString(), module.BillingModel);
            var kinds = json.GetProperty("prerequisites").EnumerateArray().Select(p => p.GetProperty("kind").GetString()!).Distinct(StringComparer.Ordinal);
            Assert.Equal(kinds, module.PrerequisiteKinds);
        }
    }

    [Fact]
    public async Task ListAsync_NoFilter_ReturnsASummaryThatCarriesNoDetail()
    {
        var list = await LoadSource().ListAsync(ct: Ct);

        Assert.All(list, module => Assert.IsNotType<ScanModuleDetail>(module));
    }

    public static TheoryData<string> Priorities => new(["P1", "P2", "P3", "P4"]);

    [Theory]
    [MemberData(nameof(Priorities))]
    public async Task ListAsync_FilterByPriority_ReturnsOnlyThatPriority(string priority)
    {
        var expected = ScanSourceCatalog.Ids.Where(id => ScanSourceCatalog.Read(id).GetProperty("priority").GetString() == priority);

        var list = await LoadSource().ListAsync(priority: priority, ct: Ct);

        Assert.Equal(expected, list.Select(module => module.Id));
        Assert.All(list, module => Assert.Equal(priority, module.Priority));
    }

    public static TheoryData<string> Classes => new(["malware", "posture", "threat-intel", "classification", "isolation", "vulnerability", "egress", "ai-safety", "ai-triage"]);

    [Theory]
    [MemberData(nameof(Classes))]
    public async Task ListAsync_FilterByClass_ReturnsOnlyThatClass(string moduleClass)
    {
        var expected = ScanSourceCatalog.Ids.Where(id => ScanSourceCatalog.Read(id).GetProperty("class").GetString() == moduleClass);

        var list = await LoadSource().ListAsync(moduleClass: moduleClass, ct: Ct);

        Assert.Equal(expected, list.Select(module => module.Id));
        Assert.NotEmpty(list);
    }

    private static readonly string[] StatusNames = ["planned", "spiked", "in-development", "available", "deprecated"];

    public static TheoryData<string> Statuses => new(StatusNames);

    [Theory]
    [MemberData(nameof(Statuses))]
    public async Task ListAsync_FilterByStatus_ReturnsOnlyThatStatus(string status)
    {
        var expected = ScanSourceCatalog.Ids.Where(id => ScanSourceCatalog.Read(id).GetProperty("status").GetString() == status);

        var list = await LoadSource().ListAsync(status: status, ct: Ct);

        Assert.Equal(expected, list.Select(module => module.Id));
    }

    [Theory]
    [MemberData(nameof(Statuses))]
    public async Task ListAsync_FilterByStatus_OnACatalogWithOneModuleOfEveryStatus_ReturnsExactlyThatModule(string status)
    {
        // The statuses of the repository's own modules move as the groups build them, and a filter that is answered by an empty list proves
        // little, so this catalog has one module for each status and says so itself.
        using var temp = TempCatalog.With([.. StatusNames.Select(name => TempCatalog.Descriptor("is-" + name, root => root["status"] = name))]);

        var list = await new ScanCatalogService(temp.Path).ListAsync(status: status, ct: Ct);

        Assert.Equal(["is-" + status], list.Select(module => module.Id));
    }

    [Fact]
    public async Task ListAsync_FilterThatMatchesNothing_ReturnsAnEmptyListAndNotNull()
    {
        using var temp = TempCatalog.WithMutation(root => root["priority"] = "P1");

        var list = await new ScanCatalogService(temp.Path).ListAsync(priority: "P4", ct: Ct);

        Assert.NotNull(list);
        Assert.Empty(list);
    }

    private static void Facts(JsonObject descriptor, string priority, string moduleClass, string status)
    {
        descriptor["priority"] = priority;
        descriptor["class"] = moduleClass;
        descriptor["status"] = status;
    }

    // Four modules that each differ from the first in one fact only, so that every filter has something to refuse. The facts are written
    // here and not read from the repository's descriptors, whose statuses and priorities are theirs to change.
    private static TempCatalog CatalogOfFourFactSets() => TempCatalog.With(
        TempCatalog.Descriptor("all-three", root => Facts(root, "P1", "threat-intel", "in-development")),
        TempCatalog.Descriptor("other-priority", root => Facts(root, "P2", "threat-intel", "in-development")),
        TempCatalog.Descriptor("other-class", root => Facts(root, "P1", "posture", "in-development")),
        TempCatalog.Descriptor("other-status", root => Facts(root, "P1", "threat-intel", "available")));

    [Fact]
    public async Task ListAsync_CombinedFilters_AreAnded()
    {
        using var temp = CatalogOfFourFactSets();
        var catalog = new ScanCatalogService(temp.Path);

        var all = await catalog.ListAsync(priority: "P1", moduleClass: "threat-intel", status: "in-development", ct: Ct);
        var priorityAndClass = await catalog.ListAsync(priority: "P1", moduleClass: "threat-intel", ct: Ct);
        var priorityAndStatus = await catalog.ListAsync(priority: "P1", status: "in-development", ct: Ct);
        var classAndStatus = await catalog.ListAsync(moduleClass: "threat-intel", status: "in-development", ct: Ct);

        Assert.Equal(["all-three"], all.Select(module => module.Id));
        Assert.Equal(["all-three", "other-status"], priorityAndClass.Select(module => module.Id));
        Assert.Equal(["all-three", "other-class"], priorityAndStatus.Select(module => module.Id));
        Assert.Equal(["all-three", "other-priority"], classAndStatus.Select(module => module.Id));
    }

    [Fact]
    public async Task ListAsync_FilterValues_AreMatchedIgnoringCaseAndSurroundingSpaces()
    {
        using var temp = CatalogOfFourFactSets();
        var catalog = new ScanCatalogService(temp.Path);

        var plain = await catalog.ListAsync(priority: "P1", moduleClass: "threat-intel", status: "in-development", ct: Ct);

        var loose = await catalog.ListAsync(priority: " p1 ", moduleClass: " Threat-Intel", status: " IN-DEVELOPMENT ", ct: Ct);

        Assert.Equal(["all-three"], plain.Select(module => module.Id));
        Assert.Equal(plain.Select(module => module.Id), loose.Select(module => module.Id));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public async Task ListAsync_BlankFilter_MeansNoFilter(string? blank)
    {
        var all = await LoadSource().ListAsync(ct: Ct);

        var list = await LoadSource().ListAsync(blank, blank, blank, Ct);

        Assert.Equal(all.Select(module => module.Id), list.Select(module => module.Id));
    }

    [Theory]
    [InlineData("priority", "P9", "Unknown priority 'P9'. Valid values: P1, P2, P3, P4.")]
    [InlineData("class", "nope", "Unknown module class 'nope'. Valid values: malware, posture, threat-intel, classification, isolation, vulnerability, egress, ai-safety, ai-triage.")]
    [InlineData("status", "nope", "Unknown status 'nope'. Valid values: planned, spiked, in-development, available, deprecated.")]
    public async Task ListAsync_UnknownFilterValue_IsRefusedWithTheValidValues(string filter, string value, string message)
    {
        var catalog = LoadSource();

        var error = await Assert.ThrowsAsync<ArgumentException>(() => filter switch
        {
            "priority" => catalog.ListAsync(priority: value, ct: Ct),
            "class" => catalog.ListAsync(moduleClass: value, ct: Ct),
            _ => catalog.ListAsync(status: value, ct: Ct),
        });

        Assert.Equal(message, TextOf(error));
        Assert.Equal(ServiceErrorKind.Validation, ServiceErrors.KindOf(error));
    }

    [Fact]
    public async Task ListAsync_CancelledToken_ThrowsOperationCanceled()
    {
        using var cancelled = new CancellationTokenSource();
        await cancelled.CancelAsync();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => LoadSource().ListAsync(ct: cancelled.Token));
    }

    // ----- GetAsync -----

    [Fact]
    public async Task GetAsync_EveryModule_ReturnsAllTheFieldsOfItsDescriptor()
    {
        var catalog = LoadSource();

        foreach (var id in ScanSourceCatalog.Ids)
        {
            var json = ScanSourceCatalog.Read(id);
            var detail = await catalog.GetAsync(id, Ct);

            Assert.Equal(id, detail.Id);
            Assert.Equal(json.GetProperty("displayName").GetString(), detail.DisplayName);
            Assert.Equal(json.GetProperty("verdictSource").GetString(), detail.VerdictSource);
            Assert.Equal(json.GetProperty("weight").GetDouble(), detail.Weight);
            Assert.Equal(json.GetProperty("billing").GetProperty("model").GetString(), detail.Billing.Model);
            Assert.Equal(json.GetProperty("billing").GetProperty("unit").GetString(), detail.Billing.Unit);
            Assert.Equal(json.GetProperty("billing").GetProperty("notes").GetString(), detail.Billing.Notes);
            Assert.Equal(Strings(json.GetProperty("egress")), detail.Egress);
            Assert.Equal(Strings(json.GetProperty("docs")), detail.Docs);
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(json.GetProperty("options").GetProperty("defaults").GetRawText()), JsonNode.Parse(detail.Options.Defaults.GetRawText())));
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(json.GetProperty("options").GetProperty("schema").GetRawText()), JsonNode.Parse(detail.Options.Schema.GetRawText())));

            var prerequisites = json.GetProperty("prerequisites").EnumerateArray().ToList();
            Assert.Equal(prerequisites.Count, detail.Prerequisites.Count);
            for (var i = 0; i < prerequisites.Count; i++)
            {
                Assert.Equal(prerequisites[i].GetProperty("id").GetString(), detail.Prerequisites[i].Id);
                Assert.Equal(prerequisites[i].GetProperty("kind").GetString(), detail.Prerequisites[i].Kind);
                Assert.Equal(prerequisites[i].GetProperty("description").GetString(), detail.Prerequisites[i].Description);
                if (prerequisites[i].TryGetProperty("values", out var values))
                {
                    Assert.Equal(Strings(values), detail.Prerequisites[i].Values);
                }
                else
                {
                    Assert.Null(detail.Prerequisites[i].Values);
                }
            }

            var roles = json.GetProperty("identityRoles").EnumerateArray().ToList();
            Assert.Equal(roles.Count, detail.IdentityRoles.Count);
            for (var i = 0; i < roles.Count; i++)
            {
                Assert.Equal(roles[i].GetProperty("kind").GetString(), detail.IdentityRoles[i].Kind);
                Assert.Equal(roles[i].GetProperty("name").GetString(), detail.IdentityRoles[i].Name);
                Assert.Equal(roles[i].GetProperty("scope").GetString(), detail.IdentityRoles[i].Scope);
                Assert.Equal(roles[i].GetProperty("reason").GetString(), detail.IdentityRoles[i].Reason);
                if (roles[i].TryGetProperty("actions", out var actions))
                {
                    Assert.Equal(Strings(actions), detail.IdentityRoles[i].Actions);
                }
                else
                {
                    Assert.Null(detail.IdentityRoles[i].Actions);
                }
            }
        }
    }

    [Fact]
    public async Task GetAsync_KnownId_ReturnsTheSameSummaryFieldsAsTheList()
    {
        var catalog = LoadSource();
        var listed = (await catalog.ListAsync(ct: Ct)).ToDictionary(module => module.Id, StringComparer.Ordinal);

        foreach (var id in ScanSourceCatalog.Ids)
        {
            var detail = await catalog.GetAsync(id, Ct);
            var summary = listed[id];

            Assert.Equal(summary.DisplayName, detail.DisplayName);
            Assert.Equal(summary.Priority, detail.Priority);
            Assert.Equal(summary.Group, detail.Group);
            Assert.Equal(summary.Status, detail.Status);
            Assert.Equal(summary.Class, detail.Class);
            Assert.Equal(summary.AppliesTo, detail.AppliesTo);
            Assert.Equal(summary.BillingModel, detail.BillingModel);
            Assert.Equal(summary.PrerequisiteKinds, detail.PrerequisiteKinds);
            Assert.Equal(summary.Defaults.Keys, detail.Defaults.Keys);
        }
    }

    [Fact]
    public async Task GetAsync_UnknownId_ThrowsNotFoundNamingTheId()
    {
        var error = await Assert.ThrowsAsync<NotFoundException>(() => LoadSource().GetAsync("no-such-module", Ct));

        Assert.Equal("Scan module 'no-such-module' not found.", TextOf(error));
        Assert.Equal(ServiceErrorKind.NotFound, ServiceErrors.KindOf(error));
    }

    [Theory]
    [InlineData("Defender-TI")]
    [InlineData(" defender-ti")]
    [InlineData("defender-ti ")]
    public async Task GetAsync_IdIsMatchedExactly_NotIgnoringCaseOrSpaces(string id)
    {
        Assert.Contains("defender-ti", ScanSourceCatalog.Ids);

        await Assert.ThrowsAsync<NotFoundException>(() => LoadSource().GetAsync(id, Ct));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("  ")]
    public async Task GetAsync_BlankId_IsRefusedAsMissing(string? id)
    {
        var error = await Assert.ThrowsAnyAsync<ArgumentException>(() => LoadSource().GetAsync(id!, Ct));

        Assert.Equal("scanModuleId is required.", TextOf(error));
    }

    [Fact]
    public async Task GetAsync_IdWithInvisibleOrLongText_IsEchoedSafely()
    {
        var invisible = await Assert.ThrowsAsync<NotFoundException>(() => LoadSource().GetAsync("a\u200Bb\nc\u2028d", Ct));
        var longId = await Assert.ThrowsAsync<NotFoundException>(() => LoadSource().GetAsync(new string('x', 100), Ct));

        Assert.Equal("Scan module 'a?b?c?d' not found.", TextOf(invisible));
        Assert.Equal($"Scan module '{new string('x', 64)}...' not found.", TextOf(longId));
    }

    // ----- Defaults -----

    public static TheoryData<string> CellTypes => new(["validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics"]);

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void GetDefaults_EachCellType_ReturnsTheDefaultOfEveryModuleFromItsDescriptor(string cellType)
    {
        var defaults = LoadSource().GetDefaults(cellType);

        Assert.Equal(ScanSourceCatalog.Ids, defaults.Keys);
        foreach (var id in ScanSourceCatalog.Ids)
        {
            var expected = ScanSourceCatalog.Read(id).GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType);
            Assert.Equal(expected.GetProperty("enabled").GetBoolean(), defaults[id].Enabled);
            Assert.Equal(expected.GetProperty("mode").GetString(), defaults[id].Mode);
            Assert.Equal(expected.GetProperty("required").GetBoolean(), defaults[id].Required);
        }
    }

    [Fact]
    public async Task Summaries_CarryTheDefaultsOfAllFiveCellTypes()
    {
        var list = await LoadSource().ListAsync(ct: Ct);

        foreach (var module in list)
        {
            Assert.Equal(["analytics", "forensic", "recovery-twin-ephemeral", "recovery-twin-persistent", "validation-twin"], module.Defaults.Keys);
            foreach (var cellType in ScanCellTypes.All)
            {
                var expected = ScanSourceCatalog.Read(module.Id).GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType);
                Assert.Equal(expected.GetProperty("enabled").GetBoolean(), module.Defaults[cellType].Enabled);
                Assert.Equal(expected.GetProperty("mode").GetString(), module.Defaults[cellType].Mode);
                Assert.Equal(expected.GetProperty("required").GetBoolean(), module.Defaults[cellType].Required);
            }
        }
    }

    [Fact]
    public void GetDefaults_CellTypeIsMatchedIgnoringCaseAndSurroundingSpaces()
    {
        var catalog = LoadSource();

        Assert.Equal(catalog.GetDefaults("validation-twin").Keys, catalog.GetDefaults(" Validation-Twin ").Keys);
    }

    [Theory]
    [InlineData("nope")]
    [InlineData("recovery_twin")]
    public void GetDefaults_UnknownCellType_IsRefusedWithTheValidValues(string cellType)
    {
        var error = Assert.Throws<ArgumentException>(() => LoadSource().GetDefaults(cellType));

        Assert.Equal($"Unknown CELL type '{cellType}'. Valid values: validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic, analytics.", TextOf(error));
        Assert.Equal(ServiceErrorKind.Validation, ServiceErrors.KindOf(error));
    }

    [Theory]
    [InlineData(null)]
    [InlineData(" ")]
    public void GetDefaults_BlankCellType_IsRefusedAsMissing(string? cellType)
    {
        var error = Assert.ThrowsAny<ArgumentException>(() => LoadSource().GetDefaults(cellType!));

        Assert.Equal("cellType is required.", TextOf(error));
    }

    // ----- ResolveProfile (the defaults; overrides are the validation of implementation stage) -----

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void ResolveProfile_NoOverrides_ReturnsTheDefaultsOfTheCellTypeOrderedById(string cellType)
    {
        var resolution = LoadSource().ResolveProfile(cellType);

        Assert.Equal(cellType, resolution.CellType);
        Assert.Equal("defaults", resolution.Source);
        Assert.Empty(resolution.PassThroughKeys);
        Assert.Empty(resolution.Warnings);
        Assert.Equal(ScanSourceCatalog.Ids, resolution.Entries.Select(entry => entry.Id));
        foreach (var entry in resolution.Entries)
        {
            var json = ScanSourceCatalog.Read(entry.Id);
            var expected = json.GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType);
            Assert.Equal(expected.GetProperty("enabled").GetBoolean(), entry.Enabled);
            Assert.Equal(expected.GetProperty("mode").GetString(), entry.Mode);
            Assert.Equal(expected.GetProperty("required").GetBoolean(), entry.Required);
            Assert.Equal("default", entry.Source);
            // Whether it will run is read from the descriptor file, not from the service: switched on, and a script named there.
            Assert.Equal(ScanSourceCatalog.WillRun(entry.Id, expected.GetProperty("enabled").GetBoolean()), entry.WillRun);
            Assert.Equal(ScanSourceCatalog.SkipReason(entry.Id, expected.GetProperty("enabled").GetBoolean()), entry.SkipReason);

            var defaults = json.GetProperty("options").GetProperty("defaults");
            Assert.Equal(defaults.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal), entry.Options.Keys);
            foreach (var property in defaults.EnumerateObject())
            {
                Assert.True(JsonNode.DeepEquals(JsonNode.Parse(property.Value.GetRawText()), JsonNode.Parse(entry.Options[property.Name].GetRawText())));
            }
        }
    }

    [Fact]
    public void ResolveProfile_EmptyOverrides_ResolveLikeNoOverrides()
    {
        var catalog = LoadSource();

        var none = catalog.ResolveProfile("forensic");
        var empty = catalog.ResolveProfile("forensic", new Dictionary<string, JsonElement>());

        Assert.Equal(none.Source, empty.Source);
        Assert.Equal(none.Entries.Select(entry => (entry.Id, entry.Enabled, entry.Mode, entry.Required)), empty.Entries.Select(entry => (entry.Id, entry.Enabled, entry.Mode, entry.Required)));
    }

    [Fact]
    public void ResolveProfile_AModuleThatIsOffByDefault_WillNotRunAndSaysWhy()
    {
        var disabled = ScanCellTypes.All
            .SelectMany(cellType => ScanSourceCatalog.Ids.Select(id => (cellType, id)))
            .First(pair => !ScanSourceCatalog.Read(pair.id).GetProperty("defaults").GetProperty("byCellType").GetProperty(pair.cellType).GetProperty("enabled").GetBoolean());

        var entry = LoadSource().ResolveProfile(disabled.cellType).Entries.Single(e => e.Id == disabled.id);

        Assert.False(entry.Enabled);
        Assert.False(entry.WillRun);
        Assert.Equal("disabled", entry.SkipReason);
    }

    [Fact]
    public void ResolveProfile_UnknownCellType_IsRefusedWithTheValidValues()
    {
        var error = Assert.Throws<ArgumentException>(() => LoadSource().ResolveProfile("nope"));

        Assert.Equal("Unknown CELL type 'nope'. Valid values: validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic, analytics.", TextOf(error));
    }

    // ----- Will run: switched on, and a script named in the descriptor -----

    // The module of the one-module catalogs below is on in two CELL types and off in the other three. The table is written here and is
    // never read back from the service, and the five CELL types are typed here for the same reason.
    private static readonly string[] OnInCellTypes = ["validation-twin", "forensic"];

    private static readonly string[] AllCellTypes = ["validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics"];

    private static void SwitchOnOnlyIn(JsonObject descriptor, params string[] cellTypes) => TempCatalog.SwitchOnOnlyIn(descriptor, cellTypes);

    // The baseline descriptor after a change, as a catalog of its own. The folder is read when the service is built, so it can go at once.
    // The baseline names no script and has the status planned (TempCatalog.BaselineDescriptor), so each test says in its change what it is about.
    private static ScanCatalogService CatalogOf(Action<JsonObject> change)
    {
        using var temp = TempCatalog.WithMutation(change);
        return new ScanCatalogService(temp.Path);
    }

    private static JsonObject Script(string name) => new() { ["script"] = name };

    private static Dictionary<string, JsonElement> Overrides(string json)
    {
        using var document = JsonDocument.Parse(json);
        return document.RootElement.EnumerateObject().ToDictionary(property => property.Name, property => property.Value.Clone(), StringComparer.Ordinal);
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void ResolveProfile_AModuleThatNamesAScript_WillRunWhereItIsSwitchedOn_AndIsDisabledWhereItIsNot(string cellType)
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor, OnInCellTypes);
            descriptor["implementation"] = Script("defender-storage-scan.ps1");
        });

        var entry = catalog.ResolveProfile(cellType).Entries.Single();

        var on = OnInCellTypes.Contains(cellType);
        Assert.Equal((on, on, on ? null : "disabled", "default"), (entry.Enabled, entry.WillRun, entry.SkipReason, entry.Source));
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void ResolveProfile_AModuleThatNamesNoScript_NeverWillRun_NotImplementedWhereItIsSwitchedOn_AndDisabledWhereItIsNot(string cellType)
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor, OnInCellTypes);
            descriptor.Remove("implementation");
        });

        var entry = catalog.ResolveProfile(cellType).Entries.Single();

        var on = OnInCellTypes.Contains(cellType);
        Assert.Equal((on, false, on ? "not-implemented" : "disabled"), (entry.Enabled, entry.WillRun, entry.SkipReason));
    }

    [Fact]
    public void ResolveProfile_AModuleThatIsSwitchedOffAndNamesNoScript_IsDisabled_AndNotNotImplemented()
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor);
            descriptor.Remove("implementation");
        });

        var entry = catalog.ResolveProfile("forensic").Entries.Single();

        Assert.Equal((false, false, "disabled"), (entry.Enabled, entry.WillRun, entry.SkipReason));
    }

    [Fact]
    public void ResolveProfile_AModuleThatIsSwitchedOffAndNamesAScript_IsDisabled()
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor);
            descriptor["implementation"] = Script("defender-storage-scan.ps1");
        });

        var entry = catalog.ResolveProfile("forensic").Entries.Single();

        Assert.Equal((false, false, "disabled"), (entry.Enabled, entry.WillRun, entry.SkipReason));
    }

    public static TheoryData<string> ImplementationsThatNameNoScript => new(
    [
        "{}",
        """{ "other": "defender-storage-scan.ps1" }""",
        """{ "script": "" }""",
        """{ "script": " " }""",
        "{ \"script\": \"\\t\\r\\n\" }",
        "{ \"script\": \"\\u00a0\\u2003\" }",
        """{ "script": null }""",
        """{ "script": 7 }""",
        """{ "script": true }""",
        """{ "script": ["defender-storage-scan.ps1"] }""",
        """{ "script": { "name": "defender-storage-scan.ps1" } }""",
        "null",
        "7",
        "true",
        "\"defender-storage-scan.ps1\"",
        """["defender-storage-scan.ps1"]""",
    ]);

    [Theory]
    [MemberData(nameof(ImplementationsThatNameNoScript))]
    public void ResolveProfile_AnImplementationThatNamesNoScript_IsNotImplemented_AndTheCatalogStillLoads(string implementationJson)
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor, "validation-twin");
            descriptor["implementation"] = JsonNode.Parse(implementationJson);
        });

        var entry = catalog.ResolveProfile("validation-twin").Entries.Single();

        Assert.Equal((true, false, "not-implemented"), (entry.Enabled, entry.WillRun, entry.SkipReason));
    }

    [Fact]
    public void ResolveProfile_ADescriptorWithNoImplementationMember_IsNotImplemented()
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor, "validation-twin");
            descriptor.Remove("implementation");
        });

        var entry = catalog.ResolveProfile("validation-twin").Entries.Single();

        Assert.Equal((true, false, "not-implemented"), (entry.Enabled, entry.WillRun, entry.SkipReason));
    }

    [Theory]
    [InlineData("defender-storage-scan.ps1")]
    [InlineData("a.ps1")]
    [InlineData("no-such-file-on-this-machine.ps1")]
    public void ResolveProfile_AScriptThatIsNamed_IsDeclared_AndTheFileIsNotLookedFor(string script)
    {
        // The control plane cannot see the scripts: the plan of a drill looks for the file, here the name is all there is to read.
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor, "validation-twin");
            descriptor["implementation"] = Script(script);
        });

        var module = catalog.Modules.Single();
        var entry = catalog.ResolveProfile("validation-twin").Entries.Single();

        Assert.Equal(script, module.ImplementationScript);
        Assert.Equal((true, true, (string?)null), (entry.Enabled, entry.WillRun, entry.SkipReason));
    }

    [Fact]
    public void Constructor_ADescriptorWithNoScript_HoldsNoScriptName()
    {
        var catalog = CatalogOf(descriptor => descriptor.Remove("implementation"));

        Assert.Null(catalog.Modules.Single().ImplementationScript);
    }

    [Theory]
    [InlineData(true, false, true, true, null)]
    [InlineData(true, false, false, false, "disabled")]
    [InlineData(true, true, true, true, null)]
    [InlineData(true, true, false, false, "disabled")]
    [InlineData(false, false, true, false, "not-implemented")]
    [InlineData(false, false, false, false, "disabled")]
    [InlineData(false, true, true, false, "not-implemented")]
    [InlineData(false, true, false, false, "disabled")]
    public void ResolveProfile_AnOverride_IsJudgedByTheSameRule_WhateverTheDefaultWas(bool namesScript, bool onByDefault, bool overrideEnabled, bool willRun, string? skipReason)
    {
        var catalog = CatalogOf(descriptor =>
        {
            SwitchOnOnlyIn(descriptor, onByDefault ? ["forensic"] : []);
            descriptor.Remove("implementation");
            if (namesScript)
            {
                descriptor["implementation"] = Script("defender-storage-scan.ps1");
            }
        });

        var entry = catalog.ResolveProfile("forensic", Overrides($$"""{ "defender-storage-scan": { "enabled": {{(overrideEnabled ? "true" : "false")}} } }""")).Entries.Single();

        Assert.Equal((overrideEnabled, willRun, skipReason, "override"), (entry.Enabled, entry.WillRun, entry.SkipReason, entry.Source));
    }

    [Fact]
    public void ResolveProfile_AModuleThatNoOverrideNames_KeepsItsDefaultAnswer_WhenAnotherOneIsOverridden()
    {
        // Three modules, all on in the validation twin: the first names a script, the second none, and the override names the third.
        using var temp = TempCatalog.With(
            TempCatalog.Descriptor("named", descriptor => { SwitchOnOnlyIn(descriptor, "validation-twin"); descriptor["implementation"] = Script("named.ps1"); }),
            TempCatalog.Descriptor("unnamed", descriptor => SwitchOnOnlyIn(descriptor, "validation-twin")),
            TempCatalog.Descriptor("overridden", descriptor => SwitchOnOnlyIn(descriptor, "validation-twin")));
        var catalog = new ScanCatalogService(temp.Path);

        var profile = catalog.ResolveProfile("validation-twin", Overrides("""{ "overridden": { "enabled": false } }"""));

        var named = profile.Entries.Single(entry => entry.Id == "named");
        var unnamed = profile.Entries.Single(entry => entry.Id == "unnamed");
        var overridden = profile.Entries.Single(entry => entry.Id == "overridden");
        Assert.Equal(("default", true, (string?)null), (named.Source, named.WillRun, named.SkipReason));
        Assert.Equal(("default", false, "not-implemented"), (unnamed.Source, unnamed.WillRun, unnamed.SkipReason));
        Assert.Equal(("override", false, "disabled"), (overridden.Source, overridden.WillRun, overridden.SkipReason));
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void ResolveProfile_EveryModuleOfTheRealCatalog_WithAnOverrideThatSwitchesItOnOrOff_SaysWhatItsDescriptorSays(string cellType)
    {
        var catalog = LoadSource();

        foreach (var id in ScanSourceCatalog.Ids)
        {
            var on = catalog.ResolveProfile(cellType, Overrides($$"""{ "{{id}}": { "enabled": true } }""")).Entries.Single(entry => entry.Id == id);
            var off = catalog.ResolveProfile(cellType, Overrides($$"""{ "{{id}}": { "enabled": false } }""")).Entries.Single(entry => entry.Id == id);

            Assert.Equal((true, "override", ScanSourceCatalog.WillRun(id, enabled: true), ScanSourceCatalog.SkipReason(id, enabled: true)), (on.Enabled, on.Source, on.WillRun, on.SkipReason));
            Assert.Equal((false, "override", false, "disabled"), (off.Enabled, off.Source, off.WillRun, off.SkipReason));
        }
    }

    [Fact]
    public void ResolveProfile_ADefaultEntryAndAnOverriddenEntry_AgreeOnWillRun_WhenTheOverrideChangesNothing()
    {
        var catalog = LoadSource();

        foreach (var cellType in AllCellTypes)
        {
            var defaults = catalog.ResolveProfile(cellType).Entries.ToDictionary(entry => entry.Id, StringComparer.Ordinal);
            foreach (var id in ScanSourceCatalog.Ids)
            {
                var same = defaults[id].Enabled ? "true" : "false";
                var entry = catalog.ResolveProfile(cellType, Overrides($$"""{ "{{id}}": { "enabled": {{same}} } }""")).Entries.Single(candidate => candidate.Id == id);

                Assert.Equal((defaults[id].WillRun, defaults[id].SkipReason), (entry.WillRun, entry.SkipReason));
            }
        }
    }

    [Fact]
    public void ThePublicShapes_OfTheModuleAndOfTheProfileEntry_CarryNoMemberForTheScript()
    {
        // The script is read for the rule and kept inside the model: nothing a tool, a field or a page returns gains or loses a member.
        static string[] Members(Type type) =>
            [.. type.GetProperties(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance).Select(property => property.Name).Order(StringComparer.Ordinal)];
        string[] summary = ["AppliesTo", "BillingModel", "Class", "Defaults", "DisplayName", "Group", "Id", "PrerequisiteKinds", "Priority", "Status"];

        Assert.Equal(summary, Members(typeof(ScanModuleSummary)));
        Assert.Equal(
            [.. summary.Concat(["Billing", "Docs", "Egress", "IdentityRoles", "Options", "Prerequisites", "VerdictSource", "Weight"]).Order(StringComparer.Ordinal)],
            Members(typeof(ScanModuleDetail)));
        Assert.Equal(["Enabled", "Id", "Mode", "Options", "Required", "SkipReason", "Source", "WillRun"], Members(typeof(ScanProfileEntry)));
    }

    [Fact]
    public void ScanSkipReasons_AreTheTwoReasonsOfTheProfile_EachAToken_AndTheSecondIsTheOneThePipelineUses()
    {
        var reasons = typeof(ScanSkipReasons).GetFields(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Static)
            .Where(field => field.IsLiteral)
            .Select(field => (string)field.GetRawConstantValue()!)
            .Order(StringComparer.Ordinal)
            .ToList();

        Assert.Equal(["disabled", "not-implemented"], reasons);
        Assert.Equal("not-implemented", ScanSkipReasons.NotImplemented);
        Assert.All(reasons, reason => Assert.Matches(ScanTokens.Pattern(), reason));
    }

    // ----- The vocabularies -----

    private static string FlipCase(string value) =>
        string.Equals(value, value.ToUpperInvariant(), StringComparison.Ordinal) ? value.ToLowerInvariant() : value.ToUpperInvariant();

    private static void AssertVocabulary(string label, string names, IReadOnlyList<string> all, Func<string?, bool> contains, Func<string, string> normalize, string[] expected, string sample)
    {
        Assert.Equal(expected, all);
        Assert.Equal(string.Join(", ", expected), names);
        Assert.All(expected, value => Assert.True(contains(value)));
        Assert.False(contains(null));
        Assert.False(contains(sample + " "));
        Assert.False(contains(" " + expected[0]));
        Assert.False(contains(FlipCase(expected[0])));

        Assert.Equal(expected[0], normalize(" " + FlipCase(expected[0]) + " "));
        var unknown = Assert.Throws<ArgumentException>(() => normalize("zzz"));
        Assert.Equal($"Unknown {label} 'zzz'. Valid values: {names}.", TextOf(unknown));
        Assert.Throws<ArgumentException>(() => normalize(" "));
    }

    [Fact]
    public void ScanCellTypes_AreTheFiveIdsOfTheDescriptors() =>
        AssertVocabulary("CELL type", ScanCellTypes.Names, ScanCellTypes.All, ScanCellTypes.Contains, value => ScanCellTypes.Normalize(value),
            ["validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics"], "forensic");

    [Fact]
    public void ScanModes_AreGateAndAdvisory() =>
        AssertVocabulary("mode", ScanModes.Names, ScanModes.All, ScanModes.Contains, value => ScanModes.Normalize(value), ["gate", "advisory"], "gate");

    [Fact]
    public void ScanPriorities_AreP1ToP4() =>
        AssertVocabulary("priority", ScanPriorities.Names, ScanPriorities.All, ScanPriorities.Contains, value => ScanPriorities.Normalize(value), ["P1", "P2", "P3", "P4"], "p1");

    [Fact]
    public void ScanModuleClasses_AreTheNineClassesOfTheDescriptors() =>
        AssertVocabulary("module class", ScanModuleClasses.Names, ScanModuleClasses.All, ScanModuleClasses.Contains, value => ScanModuleClasses.Normalize(value),
            ["malware", "posture", "threat-intel", "classification", "isolation", "vulnerability", "egress", "ai-safety", "ai-triage"], "malware");

    [Fact]
    public void ScanModuleClasses_OnlyClassificationAndAiTriageAreAdvisoryOnly()
    {
        Assert.Equal(["classification", "ai-triage"], ScanModuleClasses.All.Where(ScanModuleClasses.IsAdvisoryOnly));
        Assert.False(ScanModuleClasses.IsAdvisoryOnly(null));
        Assert.False(ScanModuleClasses.IsAdvisoryOnly("Classification"));
    }

    [Fact]
    public void ScanModuleStatuses_AreTheFiveStatusesOfTheDescriptors() =>
        AssertVocabulary("status", ScanModuleStatuses.Names, ScanModuleStatuses.All, ScanModuleStatuses.Contains, value => ScanModuleStatuses.Normalize(value),
            ["planned", "spiked", "in-development", "available", "deprecated"], "planned");

    [Fact]
    public void ScanCoverageStates_AreTheFiveStatesOfAnEngineResult() =>
        AssertVocabulary("coverage state", ScanCoverageStates.Names, ScanCoverageStates.All, ScanCoverageStates.Contains, value => ScanCoverageStates.Normalize(value),
            ["complete", "partial", "skipped", "unavailable", "not-applicable"], "complete");

    [Fact]
    public void ScanOverallResults_AreTheFourVerdictsOfAScanProfile() =>
        AssertVocabulary("overall result", ScanOverallResults.Names, ScanOverallResults.All, ScanOverallResults.Contains, value => ScanOverallResults.Normalize(value),
            ["pass", "partial", "fail", "error"], "pass");

    [Fact]
    public void ScanFindingSeverities_AreTheFiveSeveritiesOfAFinding() =>
        AssertVocabulary("severity", ScanFindingSeverities.Names, ScanFindingSeverities.All, ScanFindingSeverities.Contains, value => ScanFindingSeverities.Normalize(value),
            ["critical", "high", "medium", "low", "info"], "high");

    [Fact]
    public void TheSourcesOfAProfileAndOfItsEntries_AreTyped()
    {
        Assert.Equal("defaults", ScanProfileSources.Defaults);
        Assert.Equal("overrides", ScanProfileSources.Overrides);
        Assert.Equal("default", ScanEntrySources.Default);
        Assert.Equal("override", ScanEntrySources.Override);
        Assert.Equal("disabled", ScanSkipReasons.Disabled);
    }

    [Fact]
    public void ScanText_Safe_ReplacesInvisibleAndControlCharactersAndShortensLongText()
    {
        Assert.Equal("plain-text", ScanText.Safe("plain-text"));
        Assert.Equal("a?b", ScanText.Safe("a\u200Bb"));
        Assert.Equal("a?b", ScanText.Safe("a\u00ADb"));
        Assert.Equal("a?b?c?d?e", ScanText.Safe("a\nb\rc\u2028d\u2029e"));
        Assert.Equal("a?b", ScanText.Safe("a\0b"));
        Assert.Equal(new string('x', 64), ScanText.Safe(new string('x', 64)));
        Assert.Equal(new string('x', 64) + "...", ScanText.Safe(new string('x', 65)));
        Assert.Equal(string.Empty, ScanText.Safe(string.Empty));
    }

    // ----- Malformed and extended descriptors -----

    private static readonly string[] RequiredProperties =
        ["id", "displayName", "priority", "group", "status", "class", "appliesTo", "verdictSource", "weight", "prerequisites", "defaults", "options", "billing", "egress", "identityRoles", "docs"];

    public static TheoryData<string> RequiredPropertyNames => new(RequiredProperties);

    [Theory]
    [MemberData(nameof(RequiredPropertyNames))]
    public void Constructor_DescriptorWithoutARequiredProperty_FailsNamingTheFileAndTheProperty(string property)
    {
        using var temp = TempCatalog.WithMutation(root => root.Remove(property));

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("'defender-storage-scan.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains($"{property} is missing", error.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("weight", "\"heavy\"", "weight must be a number")]
    [InlineData("weight", "-1", "weight must be a number of at least 0")]
    [InlineData("displayName", "\"\"", "displayName must be a non-empty string")]
    [InlineData("displayName", "7", "displayName must be a non-empty string")]
    [InlineData("appliesTo", "\"files\"", "appliesTo must be an array")]
    [InlineData("appliesTo", "[1]", "appliesTo[0] must be a string")]
    [InlineData("egress", "[\"ok.example.com\", 3]", "egress[1] must be a string")]
    [InlineData("docs", "{}", "docs must be an array")]
    [InlineData("prerequisites", "[7]", "prerequisites[0] must be an object")]
    [InlineData("prerequisites", "[{\"id\":\"a\",\"description\":\"d\"}]", "prerequisites[0].kind is missing")]
    [InlineData("prerequisites", "[{\"id\":\"A b\",\"kind\":\"rbac\",\"description\":\"d\"}]", "prerequisites[0].id must be a lower-case token")]
    [InlineData("prerequisites", "[{\"id\":\"a\\n\",\"kind\":\"rbac\",\"description\":\"d\"}]", "prerequisites[0].id must be a lower-case token")]
    [InlineData("prerequisites", "[{\"id\":\"\\u212a\",\"kind\":\"rbac\",\"description\":\"d\"}]", "prerequisites[0].id must be a lower-case token")]
    [InlineData("prerequisites", "[{\"id\":\"\\u0661\",\"kind\":\"rbac\",\"description\":\"d\"}]", "prerequisites[0].id must be a lower-case token")]
    [InlineData("prerequisites", "[{\"id\":\"a\",\"kind\":\"rbac\",\"description\":\"d\",\"values\":[1]}]", "prerequisites[0].values[0] must be a string")]
    [InlineData("identityRoles", "[{\"kind\":\"builtin\",\"name\":\"Reader\",\"reason\":\"r\"}]", "identityRoles[0].scope is missing")]
    [InlineData("identityRoles", "[{\"kind\":\"builtin\",\"name\":\"Reader\",\"scope\":\"workspace\",\"reason\":\"r\",\"actions\":\"x\"}]", "identityRoles[0].actions must be an array")]
    [InlineData("billing", "{\"model\":\"episodic\",\"notes\":\"n\"}", "billing.unit is missing")]
    [InlineData("billing", "[]", "billing must be an object")]
    [InlineData("options", "{\"defaults\":{}}", "options.schema is missing")]
    [InlineData("options", "{\"defaults\":[],\"schema\":{}}", "options.defaults must be an object")]
    [InlineData("options", "{\"defaults\":{},\"schema\":[]}", "options.schema must be an object")]
    [InlineData("priority", "\"P9\"", "priority must be one of: P1, P2, P3, P4")]
    [InlineData("status", "\"retired\"", "status must be one of: planned, spiked, in-development, available, deprecated")]
    [InlineData("class", "\"sideways\"", "class must be one of: malware, posture, threat-intel, classification, isolation, vulnerability, egress, ai-safety, ai-triage")]
    [InlineData("defaults", "{\"byCellType\":{}}", "defaults.byCellType.validation-twin is missing")]
    [InlineData("defaults", "{}", "defaults.byCellType is missing")]
    public void Constructor_DescriptorWithAnInvalidProperty_FailsNamingTheFileAndTheProblem(string property, string valueJson, string problem)
    {
        using var temp = TempCatalog.WithMutation(root => root[property] = JsonNode.Parse(valueJson));

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("'defender-storage-scan.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains(problem, error.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("mode", "\"loud\"", "defaults.byCellType.forensic.mode must be one of: gate, advisory")]
    [InlineData("mode", "null", "defaults.byCellType.forensic.mode must be one of: gate, advisory")]
    [InlineData("enabled", "\"yes\"", "defaults.byCellType.forensic.enabled must be a boolean")]
    [InlineData("required", "1", "defaults.byCellType.forensic.required must be a boolean")]
    public void Constructor_DescriptorWithAnInvalidCellDefault_FailsNamingTheFileAndTheProblem(string property, string valueJson, string problem)
    {
        using var temp = TempCatalog.WithMutation(root => root["defaults"]!["byCellType"]!["forensic"]![property] = JsonNode.Parse(valueJson));

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("'defender-storage-scan.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains(problem, error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_DescriptorWithAMissingCellDefault_FailsNamingTheCellType()
    {
        using var temp = TempCatalog.WithMutation(root => ((JsonObject)root["defaults"]!["byCellType"]!).Remove("analytics"));

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("defaults.byCellType.analytics is missing", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_IdThatIsNotTheFileName_FailsNamingBoth()
    {
        using var temp = TempCatalog.WithMutation(root => root["id"] = "another-module");

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("'defender-storage-scan.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains("has the id 'another-module', which must equal its file name", error.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("Upper-Case")]
    [InlineData("under_score")]
    [InlineData("-leading-dash")]
    [InlineData("a b")]
    public void Constructor_IdThatIsNotALowerCaseToken_Fails(string id)
    {
        using var temp = new TempCatalog();
        var root = TempCatalog.BaselineDescriptor();
        root["id"] = id;
        temp.Write(id + ".json", root.ToJsonString());

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("id must be a lower-case token", error.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("{\"id\":")]
    [InlineData("not json")]
    [InlineData("")]
    [InlineData("{ // a comment\n}")]
    [InlineData("{ /* a comment */ }")]
    [InlineData("{\"id\":\"x\",}")]
    public void Constructor_FileThatIsNotJson_FailsNamingTheFile(string text)
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        temp.Write("broken.json", text);

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'broken.json' is not valid JSON", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_DescriptorNestedDeeperThanTheLimit_FailsAsNotJson()
    {
        const int depth = 40;
        using var temp = TempCatalog.WithMutation(root =>
            root["options"]!["schema"] = JsonNode.Parse(new string('[', depth) + new string(']', depth)));

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'defender-storage-scan.json' is not valid JSON", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_FileThatCannotBeRead_FailsNamingTheFile()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        temp.Write("locked.json", "{}");
        using var held = new FileStream(Path.Combine(temp.Path, "locked.json"), FileMode.Open, FileAccess.ReadWrite, FileShare.None);

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'locked.json' cannot be read", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_FileThatIsNotUtf8_FailsNamingTheFile()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        File.WriteAllBytes(Path.Combine(temp.Path, "binary.json"), [0xFF, 0xFE, 0x00, 0x7B]);

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'binary.json' is not valid JSON", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_FileThatIsNotAnObject_FailsNamingTheFile()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        temp.Write("list.json", "[1, 2]");

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'list.json' must be a JSON object", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_SeveralBadDescriptors_ReportsEveryProblemOfEveryFile()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        temp.Write("first.json", "{");
        temp.Write("second.json", "[]");
        var third = TempCatalog.BaselineDescriptor();
        third["id"] = "third";
        third.Remove("priority");
        third["status"] = "retired";
        temp.Write("third.json", third.ToJsonString());

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'first.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains("Descriptor 'second.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains("Descriptor 'third.json'", error.Message, StringComparison.Ordinal);
        Assert.Contains("priority is missing", error.Message, StringComparison.Ordinal);
        Assert.Contains("status must be one of", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_ProblemsAreListedInOrdinalFileNameOrder_WhateverTheFolderLists()
    {
        using var temp = new TempCatalog();
        temp.Write("m.json", "[]");
        temp.Write("a.json", "[]");
        temp.Write("B.json", "[]");

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        string[] names = ["B.json", "a.json", "m.json"];
        var at = names.Select(name => error.Message.IndexOf($"Descriptor '{name}'", StringComparison.Ordinal)).ToArray();
        Assert.All(at, position => Assert.True(position >= 0, error.Message));
        Assert.Equal(at.Order(), at);
    }

    [Fact]
    public void Constructor_ModulesAreOrderedByIdNotByFileName()
    {
        using var temp = new TempCatalog();
        foreach (var id in new[] { "a-b", "a" })
        {
            var root = TempCatalog.BaselineDescriptor();
            root["id"] = id;
            temp.Write(id + ".json", root.ToJsonString());
        }

        var catalog = new ScanCatalogService(temp.Path);

        // "a-b.json" sorts before "a.json" (the dash is before the dot), but the id "a" sorts before "a-b".
        Assert.Equal(["a", "a-b"], catalog.Modules.Select(module => module.Id));
    }

    [Fact]
    public void Constructor_AnUpperCaseJsonExtension_IsADescriptorToo()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        temp.Write("Shouting.JSON", "[]");

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("Descriptor 'Shouting.JSON' must be a JSON object", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_FolderThatDoesNotExist_Fails()
    {
        using var temp = new TempCatalog();
        var missing = Path.Combine(temp.Path, "missing");

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(missing));

        Assert.Contains("does not exist", error.Message, StringComparison.Ordinal);
        Assert.Contains(missing, error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_FolderWithoutDescriptors_Fails()
    {
        using var temp = new TempCatalog();
        temp.Write("README.md", "# nothing here");

        var error = Assert.Throws<InvalidOperationException>(() => new ScanCatalogService(temp.Path));

        Assert.Contains("holds no descriptor", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_UnknownAdditionalFields_AreIgnored()
    {
        using var extended = TempCatalog.WithMutation(root =>
        {
            root["futureField"] = new JsonObject { ["anything"] = 1 };
            root["billing"]!["futureBillingField"] = true;
            root["prerequisites"]![0]!["futurePrerequisiteField"] = "x";
            root["identityRoles"]![0]!["futureRoleField"] = new JsonArray(1, 2);
            root["defaults"]!["futureDefaultsField"] = 1;
            root["defaults"]!["byCellType"]!["forensic"]!["futureCellField"] = "x";
            root["options"]!["futureOptionsField"] = "x";
        });
        using var plain = TempCatalog.WithMutation(_ => { });

        var withExtras = new ScanCatalogService(extended.Path).Modules.Single();
        var without = new ScanCatalogService(plain.Path).Modules.Single();

        Assert.Equal(without.Id, withExtras.Id);
        Assert.Equal(without.Billing, withExtras.Billing);
        Assert.Equal(without.Prerequisites.Select(p => p.Id), withExtras.Prerequisites.Select(p => p.Id));
        Assert.Equal(without.IdentityRoles.Select(r => r.Name), withExtras.IdentityRoles.Select(r => r.Name));
        Assert.Equal(without.Defaults["forensic"], withExtras.Defaults["forensic"]);
        Assert.Equal(without.Options.Schema.GetRawText(), withExtras.Options.Schema.GetRawText());
    }

    [Fact]
    public void Constructor_FilesThatAreNotDescriptors_AreIgnored()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        temp.Write("README.md", "# not a descriptor");
        temp.Write("notes.txt", "{ not json");
        temp.Write("descriptor.json.bak", "{ not json");

        var catalog = new ScanCatalogService(temp.Path);

        Assert.Equal(["defender-ti"], catalog.Modules.Select(module => module.Id));
    }

    [Fact]
    public void Constructor_DescriptorThatStartsWithAByteOrderMark_Loads()
    {
        using var temp = new TempCatalog();
        var text = TempCatalog.BaselineDescriptor().ToJsonString();
        File.WriteAllBytes(Path.Combine(temp.Path, "defender-storage-scan.json"), [.. new byte[] { 0xEF, 0xBB, 0xBF }, .. System.Text.Encoding.UTF8.GetBytes(text)]);

        var catalog = new ScanCatalogService(temp.Path);

        Assert.Equal(["defender-storage-scan"], catalog.Modules.Select(module => module.Id));
    }

    [Fact]
    public void Constructor_ReadsTheFolderOnce_SoALaterChangeOfAFileChangesNothing()
    {
        using var temp = TempCatalog.WithSource("defender-ti");
        var catalog = new ScanCatalogService(temp.Path);

        temp.Write("defender-ti.json", "{ this file is now broken");
        temp.Write("extra.json", "{}");

        Assert.Equal(["defender-ti"], catalog.Modules.Select(module => module.Id));
    }

    // ----- Immutability and threads -----

    [Fact]
    public async Task ReturnedCollections_CannotBeChangedByACaller()
    {
        var catalog = LoadSource();
        var list = await catalog.ListAsync(ct: Ct);
        var detail = await catalog.GetAsync(ScanSourceCatalog.Ids[0], Ct);

        Assert.Throws<NotSupportedException>(() => ((ICollection<ScanModuleSummary>)list).Clear());
        Assert.Throws<NotSupportedException>(() => ((ICollection<ScanModuleDetail>)catalog.Modules).Clear());
        Assert.Throws<NotSupportedException>(() => ((ICollection<string>)detail.AppliesTo).Clear());
        Assert.Throws<NotSupportedException>(() => ((ICollection<ScanPrerequisite>)detail.Prerequisites).Clear());
        Assert.Throws<NotSupportedException>(() => ((IDictionary<string, ScanCellDefault>)detail.Defaults).Clear());
        Assert.Throws<NotSupportedException>(() => ((IDictionary<string, ScanCellDefault>)catalog.GetDefaults("forensic")).Clear());
        Assert.Throws<NotSupportedException>(() => ((IDictionary<string, JsonElement>)catalog.ResolveProfile("forensic").Entries[0].Options).Clear());
        Assert.Throws<NotSupportedException>(() => ((ICollection<ScanProfileEntry>)catalog.ResolveProfile("forensic").Entries).Clear());
    }

    [Fact]
    public async Task Catalog_AnswersTheSameFromManyThreadsAtOnce()
    {
        var catalog = LoadSource();
        var expected = string.Join(",", ScanSourceCatalog.Ids);

        var results = await Task.WhenAll(Enumerable.Range(0, 64).Select(i => Task.Run(async () =>
        {
            var listed = string.Join(",", (await catalog.ListAsync(ct: Ct)).Select(module => module.Id));
            var got = (await catalog.GetAsync(ScanSourceCatalog.Ids[i % ScanSourceCatalog.Ids.Count], Ct)).Id;
            var defaults = string.Join(",", catalog.GetDefaults(ScanCellTypes.All[i % ScanCellTypes.All.Count]).Keys);
            var resolved = string.Join(",", catalog.ResolveProfile(ScanCellTypes.All[i % ScanCellTypes.All.Count]).Entries.Select(entry => entry.Id));
            return (listed, got, defaults, resolved, i);
        }, Ct)));

        Assert.All(results, result =>
        {
            Assert.Equal(expected, result.listed);
            Assert.Equal(ScanSourceCatalog.Ids[result.i % ScanSourceCatalog.Ids.Count], result.got);
            Assert.Equal(expected, result.defaults);
            Assert.Equal(expected, result.resolved);
        });
    }
}

/// <summary>The descriptors of the repository's catalog, as the test project links them (Forge.ControlPlane.Tests.csproj).</summary>
internal static class ScanSourceCatalog
{
    public static string Directory { get; } = Path.Combine(AppContext.BaseDirectory, "ScanCatalog", "source");

    /// <summary>The file names without their extension, in ordinal order.</summary>
    public static IReadOnlyList<string> Ids { get; } = System.IO.Directory.Exists(Directory)
        ? [.. System.IO.Directory.EnumerateFiles(Directory, "*.json").Select(file => Path.GetFileNameWithoutExtension(file)).Order(StringComparer.Ordinal)]
        : [];

    public static JsonElement Read(string id)
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(Directory, id + ".json")));
        return document.RootElement.Clone();
    }

    /// <summary>
    /// Whether a descriptor names an implementation script, read from the file itself and never through the service under test:
    /// <c>implementation.script</c> is a string that is not blank. Besides being switched on, this is all a module needs to read as
    /// one that will run, so what a test expects of the real catalog moves with the descriptors.
    /// </summary>
    public static bool DeclaresScript(JsonElement descriptor) =>
        descriptor.TryGetProperty("implementation", out var implementation)
        && implementation.ValueKind == JsonValueKind.Object
        && implementation.TryGetProperty("script", out var script)
        && script.ValueKind == JsonValueKind.String
        && !string.IsNullOrWhiteSpace(script.GetString());

    public static bool DeclaresScript(string id) => DeclaresScript(Read(id));

    /// <summary>Whether the descriptor switches the module on by default in the CELL type.</summary>
    public static bool DefaultEnabled(string id, string cellType) =>
        Read(id).GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType).GetProperty("enabled").GetBoolean();

    /// <summary>Whether the module will run when it is switched on or off as given: switched on, and a script named.</summary>
    public static bool WillRun(string id, bool enabled) => enabled && DeclaresScript(id);

    /// <summary>Why the module will not run, in the words of the contract: being switched off wins over having no script.</summary>
    public static string? SkipReason(string id, bool enabled) => !enabled ? "disabled" : DeclaresScript(id) ? null : "not-implemented";
}

/// <summary>A folder under the system temp folder that holds descriptors a test made or changed, and is deleted with it.</summary>
internal sealed class TempCatalog : IDisposable
{
    // The five CELL types are typed here on purpose: they are what the contract says, and are not read back from the code under test.
    private static readonly string[] CellTypeNames = ["validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics"];

    public TempCatalog() => Path = System.IO.Directory.CreateTempSubdirectory("scan-catalog-").FullName;

    public string Path { get; }

    /// <summary>
    /// A descriptor to build a state on. The repository's defender-storage-scan gives the other members, but the two facts that a later group
    /// edits are set here and never inherited from the file: no script is named and the status is planned. A test that is about a script or
    /// a status sets it after this call, so what it expects does not depend on what the real descriptor says today or after scan descriptor implementation.
    /// </summary>
    public static JsonObject BaselineDescriptor()
    {
        var root = (JsonObject)JsonNode.Parse(File.ReadAllText(System.IO.Path.Combine(ScanSourceCatalog.Directory, "defender-storage-scan.json")))!;
        root.Remove("implementation");
        root["status"] = "planned";
        return root;
    }

    /// <summary>The baseline descriptor under another id, after the change.</summary>
    public static JsonObject Descriptor(string id, Action<JsonObject>? change = null)
    {
        var root = BaselineDescriptor();
        root["id"] = id;
        change?.Invoke(root);
        return root;
    }

    /// <summary>Switches the module on in exactly the given CELL types and off in every other one.</summary>
    public static void SwitchOnOnlyIn(JsonObject descriptor, params string[] cellTypes)
    {
        foreach (var cellType in CellTypeNames)
        {
            descriptor["defaults"]!["byCellType"]![cellType]!["enabled"] = cellTypes.Contains(cellType, StringComparer.Ordinal);
        }
    }

    /// <summary>A folder with a copy of the given descriptors of the repository.</summary>
    public static TempCatalog WithSource(params string[] ids)
    {
        var temp = new TempCatalog();
        foreach (var id in ids)
        {
            File.Copy(System.IO.Path.Combine(ScanSourceCatalog.Directory, id + ".json"), System.IO.Path.Combine(temp.Path, id + ".json"));
        }

        return temp;
    }

    /// <summary>A folder with one descriptor, defender-storage-scan, after the change.</summary>
    public static TempCatalog WithMutation(Action<JsonObject> change)
    {
        var temp = new TempCatalog();
        var root = BaselineDescriptor();
        change(root);
        temp.Write("defender-storage-scan.json", root.ToJsonString());
        return temp;
    }

    /// <summary>A folder with one file for each descriptor the test made, named after its id.</summary>
    public static TempCatalog With(params JsonObject[] descriptors)
    {
        var temp = new TempCatalog();
        foreach (var descriptor in descriptors)
        {
            temp.Write(descriptor["id"]!.GetValue<string>() + ".json", descriptor.ToJsonString());
        }

        return temp;
    }

    /// <summary>
    /// A folder with a copy of every descriptor of the repository in which exactly the modules named in <paramref name="withScript"/> name a script
    /// (<c>&lt;id&gt;.ps1</c>) and every other module names none, whatever the repository's own descriptors say about it. The state is the test's
    /// and not the file's: scan descriptor implementation gives four of the real descriptors a script, and no test here may notice.
    /// </summary>
    public static TempCatalog WithAllSource(params string[] withScript)
    {
        var unknown = withScript.Except(ScanSourceCatalog.Ids, StringComparer.Ordinal).ToList();
        if (unknown.Count > 0)
        {
            throw new ArgumentException($"Not a module of the catalog: {string.Join(", ", unknown)}.", nameof(withScript));
        }

        var temp = new TempCatalog();
        foreach (var id in ScanSourceCatalog.Ids)
        {
            var root = (JsonObject)JsonNode.Parse(File.ReadAllText(System.IO.Path.Combine(ScanSourceCatalog.Directory, id + ".json")))!;
            root.Remove("implementation");
            if (withScript.Contains(id, StringComparer.Ordinal))
            {
                root["implementation"] = new JsonObject { ["script"] = id + ".ps1" };
            }

            temp.Write(id + ".json", root.ToJsonString());
        }

        return temp;
    }

    public void Write(string fileName, string text) => File.WriteAllText(System.IO.Path.Combine(Path, fileName), text);

    public void Dispose() => System.IO.Directory.Delete(Path, recursive: true);
}
