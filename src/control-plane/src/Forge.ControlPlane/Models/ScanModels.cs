using System.Collections.Frozen;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Forge.ControlPlane.Models;

// The scan catalog and the scan coverage of a drill. A scan module is a Microsoft-native
// capability that inspects something at the Scan station of the validation drill; it is not a partner capability module
// (CapabilityModule, the catalog_* tools). Every value that comes from a small fixed set is typed once, in a vocabulary
// class below, so a tool description, a service check and a test cannot offer a value that another of them rejects.

/// <summary>Text from a caller or a file, made safe to put in a message.</summary>
internal static partial class ScanText
{
    private const int MaxLength = 64;

    [GeneratedRegex(@"[\p{C}\p{Zl}\p{Zp}]")]
    private static partial Regex Unprintable();

    /// <summary>
    /// The text with each control, format (zero-width and soft-hyphen), separator or unassigned character replaced by
    /// <c>?</c>, and cut to 64 characters followed by <c>...</c> when it is longer: what the PowerShell scan resolver prints for
    /// a name it echoes, so a message can neither hide a difference nor grow without bound.
    /// </summary>
    public static string Safe(string text) =>
        text.Length > MaxLength
            ? Unprintable().Replace(text[..MaxLength], "?") + "..."
            : Unprintable().Replace(text, "?");
}

/// <summary>
/// The rule that says what a token is: a module id, or a reason, is lowercase letters, digits and hyphens, from 1 to 64 characters, the
/// first a letter or a digit. It is declared here once, and the reader of the descriptors and the mapper of the
/// coverage both take it from here, so a descriptor and a row of coverage cannot disagree about what a module is.
/// </summary>
internal static partial class ScanTokens
{
    // \z and not $: a trailing line feed must not pass. [a-z] is case-sensitive here, and the digits are ASCII.
    [GeneratedRegex(@"^[a-z0-9][a-z0-9-]{0,63}\z", RegexOptions.CultureInvariant)]
    public static partial Regex Pattern();
}

/// <summary>The values of one closed set: its names for messages, an exact check and a normalizing parse.</summary>
internal sealed class ScanVocabulary
{
    private readonly string label;
    private readonly FrozenSet<string> exact;
    private readonly FrozenDictionary<string, string> ignoringCase;

    /// <param name="label">What one value is called in a message, such as <c>CELL type</c>.</param>
    /// <param name="names">The values, comma-separated, in their order.</param>
    public ScanVocabulary(string label, string names)
    {
        this.label = label;
        Names = names;
        All = Array.AsReadOnly(names.Split(", "));
        exact = All.ToFrozenSet(StringComparer.Ordinal);
        ignoringCase = All.ToFrozenDictionary(value => value, value => value, StringComparer.OrdinalIgnoreCase);
    }

    public string Names { get; }

    public IReadOnlyList<string> All { get; }

    /// <summary>Whether the value is one of them, written exactly (a manifest key or a descriptor value is never case-folded).</summary>
    public bool Contains(string? value) => value is not null && exact.Contains(value);

    /// <summary>The canonical spelling of a caller's value; any case, and surrounding spaces are ignored.</summary>
    /// <exception cref="ArgumentException">The value is blank or not one of them.</exception>
    public string Normalize(string? value, string paramName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, paramName);
        return ignoringCase.TryGetValue(value.Trim(), out var canonical)
            ? canonical
            : throw new ArgumentException($"Unknown {label} '{ScanText.Safe(value)}'. Valid values: {Names}.", paramName);
    }
}

/// <summary>
/// The CELL types a scan profile is resolved for: the five kebab-case ids of the descriptors' <c>defaults.byCellType</c>.
/// They are not the <see cref="CellType"/> enum, which has the same five meanings under PascalCase names.
/// </summary>
public static class ScanCellTypes
{
    /// <summary>The validation twin.</summary>
    public const string ValidationTwin = "validation-twin";

    /// <summary>An ephemeral recovery twin.</summary>
    public const string RecoveryTwinEphemeral = "recovery-twin-ephemeral";

    /// <summary>A persistent recovery twin.</summary>
    public const string RecoveryTwinPersistent = "recovery-twin-persistent";

    /// <summary>A forensic twin.</summary>
    public const string Forensic = "forensic";

    /// <summary>An analytics CELL.</summary>
    public const string Analytics = "analytics";

    /// <summary>The CELL types, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = ValidationTwin + ", " + RecoveryTwinEphemeral + ", " + RecoveryTwinPersistent + ", " + Forensic + ", " + Analytics;

    private static readonly ScanVocabulary Vocabulary = new("CELL type", Names);

    /// <summary>Every CELL type, in the order of the descriptors' contract.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the CELL types.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The CELL type's canonical name.</summary>
    /// <param name="cellType">The CELL type as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the CELL types.</exception>
    public static string Normalize(string? cellType, string paramName = "cellType") => Vocabulary.Normalize(cellType, paramName);
}

/// <summary>How a scan module's verdict counts: <c>gate</c> fails the stage on a high or critical finding, <c>advisory</c> never does.</summary>
public static class ScanModes
{
    /// <summary>A high or critical finding fails the stage.</summary>
    public const string Gate = "gate";

    /// <summary>Recorded, never fails the stage.</summary>
    public const string Advisory = "advisory";

    /// <summary>The modes, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Gate + ", " + Advisory;

    private static readonly ScanVocabulary Vocabulary = new("mode", Names);

    /// <summary>Every mode.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the modes.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The mode's canonical name.</summary>
    /// <param name="mode">The mode as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the modes.</exception>
    public static string Normalize(string? mode, string paramName = "mode") => Vocabulary.Normalize(mode, paramName);
}

/// <summary>The build-order tiers of the catalogue, P1 first.</summary>
public static class ScanPriorities
{
    /// <summary>Built first.</summary>
    public const string P1 = "P1";

    /// <summary>Built next, data-centric and network.</summary>
    public const string P2 = "P2";

    /// <summary>Built later or specialised.</summary>
    public const string P3 = "P3";

    /// <summary>A watchlist item.</summary>
    public const string P4 = "P4";

    /// <summary>The priorities, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = P1 + ", " + P2 + ", " + P3 + ", " + P4;

    private static readonly ScanVocabulary Vocabulary = new("priority", Names);

    /// <summary>Every priority.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the priorities.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The priority's canonical name.</summary>
    /// <param name="priority">The priority as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the priorities.</exception>
    public static string Normalize(string? priority, string paramName = "priority") => Vocabulary.Normalize(priority, paramName);
}

/// <summary>What a scan module inspects for, the <c>class</c> of its descriptor.</summary>
public static class ScanModuleClasses
{
    /// <summary>Malware scanning.</summary>
    public const string Malware = "malware";

    /// <summary>Security posture and policy compliance.</summary>
    public const string Posture = "posture";

    /// <summary>Threat-intelligence matching.</summary>
    public const string ThreatIntel = "threat-intel";

    /// <summary>Data classification; advisory only.</summary>
    public const string Classification = "classification";

    /// <summary>Network isolation.</summary>
    public const string Isolation = "isolation";

    /// <summary>Vulnerability and secret scanning.</summary>
    public const string Vulnerability = "vulnerability";

    /// <summary>Egress observability.</summary>
    public const string Egress = "egress";

    /// <summary>AI content safety.</summary>
    public const string AiSafety = "ai-safety";

    /// <summary>AI triage of the other modules' evidence; advisory only.</summary>
    public const string AiTriage = "ai-triage";

    /// <summary>The classes, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Malware + ", " + Posture + ", " + ThreatIntel + ", " + Classification + ", " + Isolation + ", "
        + Vulnerability + ", " + Egress + ", " + AiSafety + ", " + AiTriage;

    private static readonly ScanVocabulary Vocabulary = new("module class", Names);

    /// <summary>Every class.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the classes.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The class's canonical name.</summary>
    /// <param name="moduleClass">The class as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the classes.</exception>
    public static string Normalize(string? moduleClass, string paramName = "moduleClass") => Vocabulary.Normalize(moduleClass, paramName);

    /// <summary>
    /// Whether a module of this class is advisory only: it is never a gate and never required, whatever the
    /// CELL type, because classification and AI summaries never pass or fail a drill on their own.
    /// </summary>
    public static bool IsAdvisoryOnly(string? moduleClass) => moduleClass is Classification or AiTriage;
}

/// <summary>Where a scan module is in its life, the <c>status</c> of its descriptor.</summary>
public static class ScanModuleStatuses
{
    /// <summary>Described, not built.</summary>
    public const string Planned = "planned";

    /// <summary>The service's behaviour was checked in a spike.</summary>
    public const string Spiked = "spiked";

    /// <summary>Being built.</summary>
    public const string InDevelopment = "in-development";

    /// <summary>Built and usable.</summary>
    public const string Available = "available";

    /// <summary>Still present, no longer recommended.</summary>
    public const string Deprecated = "deprecated";

    /// <summary>The statuses, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Planned + ", " + Spiked + ", " + InDevelopment + ", " + Available + ", " + Deprecated;

    private static readonly ScanVocabulary Vocabulary = new("status", Names);

    /// <summary>Every status.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the statuses.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The status's canonical name.</summary>
    /// <param name="status">The status as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the statuses.</exception>
    public static string Normalize(string? status, string paramName = "status") => Vocabulary.Normalize(status, paramName);
}

/// <summary>Where a resolved scan profile as a whole comes from.</summary>
public static class ScanProfileSources
{
    /// <summary>The catalog's defaults for the CELL type, with no overrides.</summary>
    public const string Defaults = "defaults";

    /// <summary>The defaults with a manifest's or the Designer's overrides applied.</summary>
    public const string Overrides = "overrides";
}

/// <summary>Where one entry of a resolved scan profile comes from.</summary>
public static class ScanEntrySources
{
    /// <summary>The catalog's default for the CELL type.</summary>
    public const string Default = "default";

    /// <summary>An entry of the overrides.</summary>
    public const string Override = "override";
}

/// <summary>
/// Why a module of a resolved profile will not run. Both reasons are static: one comes from the profile and the other from
/// the module's descriptor. Neither looks at Azure, at the script file or at a prerequisite, which a drill checks when it runs.
/// </summary>
public static class ScanSkipReasons
{
    /// <summary>The module is switched off. It is the reason that wins when both apply.</summary>
    public const string Disabled = "disabled";

    /// <summary>The module is switched on and its descriptor names no implementation script. The plan of a drill gives the same reason for such a module.</summary>
    public const string NotImplemented = "not-implemented";
}

/// <summary>How much of a module's scope a drill inspected.</summary>
public static class ScanCoverageStates
{
    /// <summary>Everything in scope was inspected.</summary>
    public const string Complete = "complete";

    /// <summary>Part of the scope was inspected.</summary>
    public const string Partial = "partial";

    /// <summary>The module was left out.</summary>
    public const string Skipped = "skipped";

    /// <summary>The module could not run.</summary>
    public const string Unavailable = "unavailable";

    /// <summary>The module has nothing to inspect in this drill.</summary>
    public const string NotApplicable = "not-applicable";

    /// <summary>The states, comma-separated, for messages.</summary>
    public const string Names = Complete + ", " + Partial + ", " + Skipped + ", " + Unavailable + ", " + NotApplicable;

    private static readonly ScanVocabulary Vocabulary = new("coverage state", Names);

    /// <summary>Every state.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the states.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The state's canonical name.</summary>
    /// <param name="state">The state as written; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the states.</exception>
    public static string Normalize(string? state, string paramName = "state") => Vocabulary.Normalize(state, paramName);
}

/// <summary>The verdict of a drill's scan profile.</summary>
public static class ScanOverallResults
{
    /// <summary>Every module in the denominator was complete and no gate failed.</summary>
    public const string Pass = "pass";

    /// <summary>The drill passed, but a module in the denominator was not complete.</summary>
    public const string Partial = "partial";

    /// <summary>A stage failed, the score was too low, a gate module reported a high finding or a required module was not complete.</summary>
    public const string Fail = "fail";

    /// <summary>The drill itself did not run to the end.</summary>
    public const string Error = "error";

    /// <summary>The verdicts, comma-separated, for messages.</summary>
    public const string Names = Pass + ", " + Partial + ", " + Fail + ", " + Error;

    private static readonly ScanVocabulary Vocabulary = new("overall result", Names);

    /// <summary>Every verdict.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the verdicts.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The verdict's canonical name.</summary>
    /// <param name="result">The verdict as written; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the verdicts.</exception>
    public static string Normalize(string? result, string paramName = "overall") => Vocabulary.Normalize(result, paramName);
}

/// <summary>The severities of a finding, most severe first.</summary>
public static class ScanFindingSeverities
{
    /// <summary>Critical.</summary>
    public const string Critical = "critical";

    /// <summary>High.</summary>
    public const string High = "high";

    /// <summary>Medium.</summary>
    public const string Medium = "medium";

    /// <summary>Low.</summary>
    public const string Low = "low";

    /// <summary>Informational.</summary>
    public const string Info = "info";

    /// <summary>The severities, comma-separated, for messages.</summary>
    public const string Names = Critical + ", " + High + ", " + Medium + ", " + Low + ", " + Info;

    private static readonly ScanVocabulary Vocabulary = new("severity", Names);

    /// <summary>Every severity.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the severities.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The severity's canonical name.</summary>
    /// <param name="severity">The severity as written; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the severities.</exception>
    public static string Normalize(string? severity, string paramName = "severity") => Vocabulary.Normalize(severity, paramName);
}

/// <summary>What a module does by default in one CELL type.</summary>
/// <param name="Enabled">Whether the module is switched on.</param>
/// <param name="Mode">Its mode (<see cref="ScanModes"/>).</param>
/// <param name="Required">Whether incomplete coverage of the module fails the stage; only with the gate mode.</param>
public sealed record ScanCellDefault(bool Enabled, string Mode, bool Required);

/// <summary>One scan module as the catalog lists it.</summary>
public record ScanModuleSummary
{
    /// <summary>The module id: the key under <c>spec.modules</c> and the descriptor's file name.</summary>
    public required string Id { get; init; }

    /// <summary>The name shown to people.</summary>
    public required string DisplayName { get; init; }

    /// <summary>The build-order tier (<see cref="ScanPriorities"/>).</summary>
    public required string Priority { get; init; }

    /// <summary>The group of plans that builds it.</summary>
    public required string Group { get; init; }

    /// <summary>Where it is in its life (<see cref="ScanModuleStatuses"/>).</summary>
    public required string Status { get; init; }

    /// <summary>What it inspects for (<see cref="ScanModuleClasses"/>).</summary>
    public required string Class { get; init; }

    /// <summary>The data shapes it can inspect, such as <c>files</c> or <c>vm-disk</c>.</summary>
    public required IReadOnlyList<string> AppliesTo { get; init; }

    /// <summary>What the module does by default in each CELL type, keyed by CELL type and ordered by it.</summary>
    public required IReadOnlyDictionary<string, ScanCellDefault> Defaults { get; init; }

    /// <summary>How the module is billed: <c>episodic</c>, <c>standing</c> or <c>none</c>.</summary>
    public required string BillingModel { get; init; }

    /// <summary>The kinds of prerequisite it needs, each once, in the order the descriptor lists them.</summary>
    public required IReadOnlyList<string> PrerequisiteKinds { get; init; }
}

/// <summary>What a module bills.</summary>
/// <param name="Model">How it is billed: <c>episodic</c>, <c>standing</c> or <c>none</c>.</param>
/// <param name="Unit">What is metered.</param>
/// <param name="Notes">What else the bill includes, and any cap.</param>
public sealed record ScanBilling(string Model, string Unit, string Notes);

/// <summary>Something a module needs before it can run. The catalog lists it and never claims it is met.</summary>
/// <param name="Id">The prerequisite id, which becomes the reason when its check fails at drill time.</param>
/// <param name="Kind">What it is: <c>defender-plan</c>, <c>policy</c>, <c>rbac</c>, <c>region</c>, <c>license</c> or <c>customer-config</c>.</param>
/// <param name="Description">What has to be true.</param>
/// <param name="Values">Data the check needs, such as the supported regions of a region prerequisite; <see langword="null"/> when there is none.</param>
public sealed record ScanPrerequisite(string Id, string Kind, string Description, IReadOnlyList<string>? Values);

/// <summary>A role the module needs for the identity that runs the drill.</summary>
/// <param name="Kind"><c>builtin</c> or <c>custom</c>.</param>
/// <param name="Name">The role's name.</param>
/// <param name="Scope">Where it is assigned, such as <c>twin-resource-group</c> or <c>workspace</c>.</param>
/// <param name="Actions">The actions of a custom role; <see langword="null"/> for a built-in role.</param>
/// <param name="Reason">Why the module needs it.</param>
public sealed record ScanIdentityRole(string Kind, string Name, string Scope, IReadOnlyList<string>? Actions, string Reason);

/// <summary>The options of a module: their default values and the JSON schema an entry's options are checked against.</summary>
/// <param name="Defaults">The default value of each option, a JSON object.</param>
/// <param name="Schema">The schema of the options, a JSON object.</param>
public sealed record ScanModuleOptions(JsonElement Defaults, JsonElement Schema);

/// <summary>One scan module with everything its descriptor says.</summary>
public sealed record ScanModuleDetail : ScanModuleSummary
{
    /// <summary>Where the module's answer comes from: <c>cloud-side</c>, <c>control-plane</c>, <c>source-side</c> or <c>in-guest</c>.</summary>
    public required string VerdictSource { get; init; }

    /// <summary>Its weight in the coverage-aware security health; 0 takes the module out of the score.</summary>
    public required double Weight { get; init; }

    /// <summary>What it bills.</summary>
    public required ScanBilling Billing { get; init; }

    /// <summary>Its options.</summary>
    public required ScanModuleOptions Options { get; init; }

    /// <summary>What it needs before it can run.</summary>
    public required IReadOnlyList<ScanPrerequisite> Prerequisites { get; init; }

    /// <summary>The hosts it contacts beyond the baseline the drill runner already reaches; empty means none.</summary>
    public required IReadOnlyList<string> Egress { get; init; }

    /// <summary>The roles the drill runner needs for it.</summary>
    public required IReadOnlyList<ScanIdentityRole> IdentityRoles { get; init; }

    /// <summary>The documentation surfaces it affects, by id.</summary>
    public required IReadOnlyList<string> Docs { get; init; }

    /// <summary>
    /// The <c>implementation.script</c> of the descriptor as it is written, or <see langword="null"/> when the descriptor has none. It is read
    /// for one rule, <see cref="DeclaresImplementation"/>, and is not public on purpose: no tool, field or page returns it, so the shape
    /// of the catalog stays as it was.
    /// </summary>
    internal string? ImplementationScript { get; init; }

    /// <summary>
    /// Whether the descriptor names an implementation script: it holds one that is not blank. The script file is out of sight of the control
    /// plane (the scripts are not on its host), so this says only that a script is declared, and a drill looks for the file when it runs.
    /// </summary>
    internal bool DeclaresImplementation => !string.IsNullOrWhiteSpace(ImplementationScript);
}

/// <summary>One module in a resolved scan profile.</summary>
public sealed record ScanProfileEntry
{
    /// <summary>The module id.</summary>
    public required string Id { get; init; }

    /// <summary>Whether the module is switched on.</summary>
    public required bool Enabled { get; init; }

    /// <summary>Its mode (<see cref="ScanModes"/>).</summary>
    public required string Mode { get; init; }

    /// <summary>Whether incomplete coverage of the module fails the stage.</summary>
    public required bool Required { get; init; }

    /// <summary>Its options after the overrides, by option name.</summary>
    public required IReadOnlyDictionary<string, JsonElement> Options { get; init; }

    /// <summary>Where the entry comes from (<see cref="ScanEntrySources"/>).</summary>
    public required string Source { get; init; }

    /// <summary>
    /// Whether the module will run: it is switched on and its descriptor names an implementation script. A module that
    /// is switched off, or that names no script, will not run, and <see cref="SkipReason"/> says which. The control plane cannot see the
    /// script file, and a prerequisite is checked when the drill runs, so nothing here claims that either is in place; the module's status
    /// in the catalog is a separate fact.
    /// </summary>
    public required bool WillRun { get; init; }

    /// <summary>
    /// Why the module will not run: disabled when it is switched off, which wins when both apply, and not-implemented when it is switched on
    /// and names no script (the tokens of <see cref="ScanSkipReasons"/>); <see langword="null"/> when it will run.
    /// </summary>
    public string? SkipReason { get; init; }
}

/// <summary>The scan profile of a CELL type: the catalog's defaults with any overrides applied.</summary>
public sealed record ScanProfileResolution
{
    /// <summary>The CELL type it was resolved for (<see cref="ScanCellTypes"/>).</summary>
    public required string CellType { get; init; }

    /// <summary>Where the profile comes from (<see cref="ScanProfileSources"/>).</summary>
    public required string Source { get; init; }

    /// <summary>One entry for each catalog module, ordered by id.</summary>
    public required IReadOnlyList<ScanProfileEntry> Entries { get; init; }

    /// <summary>The keys of the overrides that are not scan entries and pass through untouched, ordered. Every such key is listed, however many there are.</summary>
    public required IReadOnlyList<string> PassThroughKeys { get; init; }

    /// <summary>
    /// A hint for each pass-through key that is within two edits of a scan module id, a probable typo, in the order of the keys. The list stays short
    /// whatever the manifest: when there are more hints than it lists, its last entry says how many were left out.
    /// </summary>
    public required IReadOnlyList<string> Warnings { get; init; }
}

/// <summary>How many findings of each severity a module reported. Counts only: a finding's text and references are never copied.</summary>
/// <param name="Critical">Critical findings.</param>
/// <param name="High">High findings.</param>
/// <param name="Medium">Medium findings.</param>
/// <param name="Low">Low findings.</param>
/// <param name="Info">Informational findings.</param>
public sealed record ScanFindingCounts(int Critical, int High, int Medium, int Low, int Info);

/// <summary>What one scan module covered in a drill.</summary>
public sealed record ScanModuleCoverage
{
    /// <summary>The module id. An id that is not a catalog module, such as <c>partner-scan</c>, is kept as it is.</summary>
    public required string Id { get; init; }

    /// <summary>The mode it ran in (<see cref="ScanModes"/>).</summary>
    public required string Mode { get; init; }

    /// <summary>Whether incomplete coverage of the module fails the stage.</summary>
    public required bool Required { get; init; }

    /// <summary>How much of its scope it inspected (<see cref="ScanCoverageStates"/>).</summary>
    public required string State { get; init; }

    /// <summary>The share of its scope it inspected, from 0 to 1.</summary>
    public required double Fraction { get; init; }

    /// <summary>Why the coverage is not complete; <see langword="null"/> when it is complete.</summary>
    public string? Reason { get; init; }

    /// <summary>How many findings of each severity it reported.</summary>
    public required ScanFindingCounts FindingCounts { get; init; }
}

/// <summary>What the scan station covered in one drill, one row for each module that ran.</summary>
public sealed record DrScanCoverage
{
    /// <summary>The drill's operation id.</summary>
    public required string OperationId { get; init; }

    /// <summary>The CELL type the profile was resolved for (<see cref="ScanCellTypes"/>).</summary>
    public required string CellType { get; init; }

    /// <summary>The verdict of the scan profile (<see cref="ScanOverallResults"/>).</summary>
    public required string Overall { get; init; }

    /// <summary>The coverage-aware security health, from 0 to 1.</summary>
    public required double SecurityHealth { get; init; }

    /// <summary>One row for each module that ran, ordered by id.</summary>
    public required IReadOnlyList<ScanModuleCoverage> Modules { get; init; }

    /// <summary>The ids of the recommended modules that did not run.</summary>
    public required IReadOnlyList<string> RecommendedNotRun { get; init; }
}
