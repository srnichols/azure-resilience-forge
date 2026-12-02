using System.Collections.Frozen;
using System.Text.Json;

namespace Forge.ControlPlane.Models;

// The stage-module catalog and the stage profile. A stage module is one step of a drill: the scan modules are
// the ones of stage scan, and every other stage has its own descriptors. The values of the stage and of the CELL type come from
// the constants that exist (ScoreStages, ScanCellTypes); this file adds only what no constant had yet.

/// <summary>The eight stages of a drill, as <see cref="ScoreStages"/> types them, with the parse that a caller's value needs.</summary>
public static class StageNames
{
    /// <summary>The stages, comma-separated, in the order of <see cref="ScoreStages.All"/>, for tool and parameter descriptions.</summary>
    public const string Names = ScoreStages.Protect + ", " + ScoreStages.Deploy + ", " + ScoreStages.Restore + ", " + ScoreStages.Integrity + ", "
        + ScoreStages.Scan + ", " + ScoreStages.Functional + ", " + ScoreStages.Score + ", " + ScoreStages.Respond;

    private static readonly ScanVocabulary Vocabulary = new("stage", Names);

    private static readonly FrozenDictionary<string, int> Order =
        ScoreStages.All.Select((stage, index) => (stage, index)).ToFrozenDictionary(pair => pair.stage, pair => pair.index, StringComparer.Ordinal);

    /// <summary>Every stage, in the order that <see cref="ScoreStages"/> sorts in.</summary>
    public static IReadOnlyList<string> All => ScoreStages.All;

    /// <summary>The place of a stage in the order that every collection is sorted in; a value that is not a stage sorts last.</summary>
    /// <param name="stage">The stage, written exactly.</param>
    public static int OrderOf(string? stage) => stage is not null && Order.TryGetValue(stage, out var index) ? index : int.MaxValue;

    /// <summary>Whether the value is exactly one of the stages.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The stage's canonical name.</summary>
    /// <param name="stage">The stage as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the stages.</exception>
    public static string Normalize(string? stage, string paramName = "stage") => Vocabulary.Normalize(stage, paramName);
}

/// <summary>The build-order tiers of the stage modules, P1 first: the priorities of the scan catalog, under the name that a stage descriptor gives them.</summary>
public static class StageTiers
{
    /// <summary>The tiers, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = ScanPriorities.Names;

    private static readonly ScanVocabulary Vocabulary = new("tier", Names);

    /// <summary>Every tier.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the tiers.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The tier's canonical name.</summary>
    /// <param name="tier">The tier as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the tiers.</exception>
    public static string Normalize(string? tier, string paramName = "tier") => Vocabulary.Normalize(tier, paramName);
}

/// <summary>How far a module's descriptor says it can be trusted, the <c>maturity</c> of the descriptor.</summary>
public static class StageMaturities
{
    /// <summary>The Azure feature that the module uses is generally available.</summary>
    public const string Ga = "ga";

    /// <summary>A preview feature of Azure: opt-in, never required.</summary>
    public const string Preview = "preview";

    /// <summary>An open-source tool that Forge runs.</summary>
    public const string Oss = "oss";

    /// <summary>Described, not built.</summary>
    public const string Planned = "planned";

    /// <summary>The maturities, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Ga + ", " + Preview + ", " + Oss + ", " + Planned;

    private static readonly ScanVocabulary Vocabulary = new("maturity", Names);

    /// <summary>Every maturity.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the maturities.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The maturity's canonical name.</summary>
    /// <param name="maturity">The maturity as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the maturities.</exception>
    public static string Normalize(string? maturity, string paramName = "maturity") => Vocabulary.Normalize(maturity, paramName);
}

/// <summary>The licence classes of an open-source tool.</summary>
public static class StageLicenceClasses
{
    /// <summary>Apache, MIT, BSD and MPL: Forge may bundle the tool.</summary>
    public const string Bundle = "bundle";

    /// <summary>GPL: only as a separate process.</summary>
    public const string SeparateProcess = "separate-process";

    /// <summary>AGPL, BUSL, SSPL and custom source-available licences: the customer opts in.</summary>
    public const string CustomerOptIn = "customer-opt-in";

    /// <summary>The classes, comma-separated, for messages.</summary>
    public const string Names = Bundle + ", " + SeparateProcess + ", " + CustomerOptIn;

    private static readonly FrozenSet<string> Known = new[] { Bundle, SeparateProcess, CustomerOptIn }.ToFrozenSet(StringComparer.Ordinal);

    /// <summary>Whether the value is exactly one of the classes.</summary>
    public static bool Contains(string? value) => value is not null && Known.Contains(value);
}

/// <summary>Where one row of a resolved stage profile comes from; a row is never a mix of two layers.</summary>
public static class StageProfileSources
{
    /// <summary>The descriptor's default for the CELL type.</summary>
    public const string Default = "default";

    /// <summary>An entry of the manifest.</summary>
    public const string Manifest = "manifest";

    /// <summary>An entry of a profile file.</summary>
    public const string Profile = "profile";
}

/// <summary>Why a row of a resolved stage profile will not run.</summary>
public static class StageProfileReasons
{
    /// <summary>The module is switched off. It wins when more than one reason applies.</summary>
    public const string Disabled = ScanSkipReasons.Disabled;

    /// <summary>The module is switched on and its descriptor says <c>planned</c>: it is described and not built.</summary>
    public const string MaturityPlanned = "maturity-planned";
}

/// <summary>The licence of an open-source stage module.</summary>
/// <param name="Spdx">The SPDX identifier of the tool's licence.</param>
/// <param name="Class">The licence class (<see cref="StageLicenceClasses"/>).</param>
/// <param name="Invocation">How the tool is invoked, such as <c>container</c>.</param>
public sealed record StageModuleLicence(string Spdx, string Class, string Invocation);

/// <summary>One stage module as the catalog lists it.</summary>
public record StageModuleSummary
{
    /// <summary>The module id: the key of its entry and the descriptor's file name.</summary>
    public required string Id { get; init; }

    /// <summary>The name shown to people.</summary>
    public required string DisplayName { get; init; }

    /// <summary>The stage it runs in (<see cref="StageNames"/>).</summary>
    public required string Stage { get; init; }

    /// <summary>What it is, the <c>class</c> of its descriptor.</summary>
    public required string Class { get; init; }

    /// <summary>How far it can be trusted (<see cref="StageMaturities"/>).</summary>
    public required string Maturity { get; init; }

    /// <summary>The build-order tier (<see cref="ScanPriorities"/>).</summary>
    public required string Tier { get; init; }

    /// <summary>The group of modules that it belongs to.</summary>
    public required string Group { get; init; }

    /// <summary>Where it is in its life (<see cref="ScanModuleStatuses"/>).</summary>
    public required string Status { get; init; }

    /// <summary>Whether Forge ships it on Azure services; <see langword="false"/> for an open-source or partner module.</summary>
    public required bool Native { get; init; }

    /// <summary>The data shapes it can inspect, such as <c>files</c> or <c>vm-disk</c>.</summary>
    public required IReadOnlyList<string> AppliesTo { get; init; }

    /// <summary>What the module does by default in each CELL type, keyed by CELL type and ordered by it.</summary>
    public required IReadOnlyDictionary<string, ScanCellDefault> Defaults { get; init; }

    /// <summary>How the module is billed: <c>episodic</c>, <c>standing</c> or <c>none</c>.</summary>
    public required string BillingModel { get; init; }

    /// <summary>The kinds of prerequisite it needs, each once, in the order the descriptor lists them.</summary>
    public required IReadOnlyList<string> PrerequisiteKinds { get; init; }
}

/// <summary>One stage module with everything its descriptor says.</summary>
public sealed record StageModuleDetail : StageModuleSummary
{
    /// <summary>Where the module's answer comes from: <c>cloud-side</c>, <c>control-plane</c>, <c>source-side</c> or <c>in-guest</c>.</summary>
    public required string VerdictSource { get; init; }

    /// <summary>Its weight in the coverage-aware score; 0 takes the module out of the score.</summary>
    public required double Weight { get; init; }

    /// <summary>What it bills.</summary>
    public required ScanBilling Billing { get; init; }

    /// <summary>Its options: their default values and the schema an entry's options are checked against.</summary>
    public required ScanModuleOptions Options { get; init; }

    /// <summary>What it needs before it can run.</summary>
    public required IReadOnlyList<ScanPrerequisite> Prerequisites { get; init; }

    /// <summary>The hosts it contacts beyond the baseline the drill runner already reaches; empty means none.</summary>
    public required IReadOnlyList<string> Egress { get; init; }

    /// <summary>The roles the drill runner needs for it.</summary>
    public required IReadOnlyList<ScanIdentityRole> IdentityRoles { get; init; }

    /// <summary>The documentation surfaces it affects, by id.</summary>
    public required IReadOnlyList<string> Docs { get; init; }

    /// <summary>The partner capability the descriptor says it stands in for; <see langword="null"/> when it names none.</summary>
    public string? Replaces { get; init; }

    /// <summary>The verdict tags of the native-parity matrix for the capability it covers; empty when the descriptor has none.</summary>
    public IReadOnlyList<string> Parity { get; init; } = [];

    /// <summary>The reasons it can return beyond its prerequisite ids; empty when the descriptor lists none.</summary>
    public IReadOnlyList<string> Reasons { get; init; } = [];

    /// <summary>The licence of an open-source module; <see langword="null"/> for any other.</summary>
    public StageModuleLicence? Licence { get; init; }
}

/// <summary>One row of a resolved stage profile: what a stage runs for a CELL type, and from which layer each module's entry comes.</summary>
public sealed record StageProfileRow
{
    /// <summary>The module id.</summary>
    public required string Id { get; init; }

    /// <summary>The stage it runs in.</summary>
    public required string Stage { get; init; }

    /// <summary>Whether the module is switched on.</summary>
    public required bool Enabled { get; init; }

    /// <summary>Its mode (<see cref="ScanModes"/>).</summary>
    public required string Mode { get; init; }

    /// <summary>Whether incomplete coverage of the module fails the stage.</summary>
    public required bool Required { get; init; }

    /// <summary>Its options after the layer that names it is applied, by option name.</summary>
    public required IReadOnlyDictionary<string, JsonElement> Options { get; init; }

    /// <summary>Which layer decided the row (<see cref="StageProfileSources"/>).</summary>
    public required string Source { get; init; }

    /// <summary>Why the module will not run (<see cref="StageProfileReasons"/>); <see langword="null"/> when it will.</summary>
    public string? Reason { get; init; }

    /// <summary>The class of the descriptor.</summary>
    public required string Class { get; init; }

    /// <summary>Whether the descriptor's default for the CELL type is on: a module that a profile switches off is still recommended.</summary>
    public required bool Recommended { get; init; }

    /// <summary>The descriptor's weight in the score.</summary>
    public required double Weight { get; init; }
}

/// <summary>
/// The module entries of a manifest-shaped document, by the three places that hold them: <c>spec.modules</c>,
/// <c>spec.validation.integrity</c> and <c>spec.validation.functional</c>. A manifest, a profile file and the overlay of a
/// scenario all reduce to this shape, so the resolver reads one thing.
/// </summary>
/// <param name="Modules">The entries of <c>spec.modules</c>, by key.</param>
/// <param name="Integrity">The entries of <c>spec.validation.integrity</c>, by key.</param>
/// <param name="Functional">The entries of <c>spec.validation.functional</c>, by key.</param>
/// <param name="Problems">What the document itself got wrong when it was read: a section that is no object, or a document that is neither a manifest nor a map of entries.</param>
public sealed record StageEntries(
    IReadOnlyDictionary<string, JsonElement> Modules,
    IReadOnlyDictionary<string, JsonElement> Integrity,
    IReadOnlyDictionary<string, JsonElement> Functional,
    IReadOnlyList<string> Problems)
{
    private static readonly IReadOnlyDictionary<string, JsonElement> NoEntries = new Dictionary<string, JsonElement>(StringComparer.Ordinal).ToFrozenDictionary(StringComparer.Ordinal);

    /// <summary>No entry in any place, and nothing wrong.</summary>
    public static StageEntries None { get; } = new(NoEntries, NoEntries, NoEntries, []);

    /// <summary>
    /// Reads the entries of a document: a manifest (it has a <c>spec</c> member) is read in its three places, and any other JSON object is a bare
    /// map of module ids to entries, which is <c>spec.modules</c> (the way a profile file is read).
    /// </summary>
    /// <param name="document">The parsed document.</param>
    public static StageEntries FromDocument(JsonElement document)
    {
        if (document.ValueKind != JsonValueKind.Object)
        {
            return None with { Problems = ["The document must be a JSON object that maps module ids to entries, or a manifest with a spec member"] };
        }

        if (!document.TryGetProperty("spec", out var spec))
        {
            return None with { Modules = Entries(document) };
        }

        if (spec.ValueKind != JsonValueKind.Object)
        {
            return None with { Problems = ["spec must be an object"] };
        }

        var problems = new List<string>();
        var modules = Section(spec, "modules", "spec.modules", problems);
        var integrity = NoEntries;
        var functional = NoEntries;
        if (spec.TryGetProperty("validation", out var validation))
        {
            if (validation.ValueKind == JsonValueKind.Object)
            {
                integrity = Section(validation, "integrity", "spec.validation.integrity", problems);
                functional = Section(validation, "functional", "spec.validation.functional", problems);
            }
            else
            {
                problems.Add("spec.validation must be an object");
            }
        }

        return new StageEntries(modules, integrity, functional, problems.AsReadOnly());
    }

    private static IReadOnlyDictionary<string, JsonElement> Section(JsonElement parent, string name, string path, List<string> problems)
    {
        if (!parent.TryGetProperty(name, out var section))
        {
            return NoEntries;
        }

        if (section.ValueKind == JsonValueKind.Object)
        {
            return Entries(section);
        }

        problems.Add($"{path} must be an object");
        return NoEntries;
    }

    private static FrozenDictionary<string, JsonElement> Entries(JsonElement map) =>
        map.EnumerateObject().ToFrozenDictionary(property => property.Name, property => property.Value.Clone(), StringComparer.Ordinal);
}
