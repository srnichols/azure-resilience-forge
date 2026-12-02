using System.Text.Json;
using System.Text.Json.Nodes;

namespace Forge.ControlPlane.Models;

// The scenario templates and what the scenario surfaces show of them. A scenario
// template is a bounded overlay of module entries per stage; resolving one against a manifest gives a diff, a plan and a cost summary, and never enables a
// module whose licence or prerequisite is unmet. The members of a resolution are the ones the PowerShell resolver writes (Resolve-Scenario), so a golden file
// that it exported is also the serialization of this model. Every allowed value is typed once here, or is a constant that already exists.

/// <summary>What a scenario does to one module of a manifest's resolved profile.</summary>
public static class ScenarioChanges
{
    /// <summary>The module was off and the scenario switches it on.</summary>
    public const string Added = "added";

    /// <summary>The module stays on or off and its mode, required flag or options change.</summary>
    public const string Changed = "changed";

    /// <summary>The module was on and the scenario switches it off.</summary>
    public const string Disabled = "disabled";

    /// <summary>The scenario's entry says what the resolved profile already says.</summary>
    public const string Unchanged = "unchanged";

    /// <summary>The manifest has an explicit entry that differs from the scenario's; the manifest wins and the snippet leaves the module out.</summary>
    public const string Conflict = "conflict";

    /// <summary>The scenario's entry is not applied; the reason says why.</summary>
    public const string NotApplied = "not-applied";

    /// <summary>The changes, comma-separated, for messages.</summary>
    public const string Names = Added + ", " + Changed + ", " + Disabled + ", " + Unchanged + ", " + Conflict + ", " + NotApplied;

    private static readonly ScanVocabulary Vocabulary = new("change", Names);

    /// <summary>Every change.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the changes.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>The reasons a scenario's entry is not applied, and the reason of a conflict.</summary>
public static class ScenarioReasons
{
    /// <summary>The catalog has no module with the id.</summary>
    public const string NotInCatalog = "not-in-catalog";

    /// <summary>The start of a reason that says the module's status is not available: <c>not-available:</c> and the status.</summary>
    public const string NotAvailablePrefix = "not-available:";

    /// <summary>The module's licence class is customer opt-in and the manifest has no explicit entry for it.</summary>
    public const string LicenceOptInRequired = "licence-opt-in-required";

    /// <summary>A pre-flight result says a prerequisite of the module is not met.</summary>
    public const string PrerequisiteUnmet = "prerequisite-unmet";

    /// <summary>The CELL type is not one of those the scenario is for.</summary>
    public const string CellTypeNotApplicable = "cell-type-not-applicable";

    /// <summary>The reason of a conflict: an explicit entry of the manifest decides the module.</summary>
    public const string ExplicitManifestEntry = "explicit-manifest-entry";

    /// <summary>A prerequisite nobody has checked: the message of its row, and the reason of the warning about it.</summary>
    public const string Unverified = "unverified";

    /// <summary>The reason that says the module's status is not available.</summary>
    /// <param name="status">The module's status.</param>
    public static string NotAvailable(string status) => NotAvailablePrefix + status;
}

/// <summary>Where a row of a scenario diff comes from, beyond the sources of a resolved stage profile.</summary>
public static class ScenarioRowSources
{
    /// <summary>The row comes from the scenario's entry.</summary>
    public const string Scenario = "scenario";

    /// <summary>The module is not in the catalog, so no profile has a row for it.</summary>
    public const string NotInCatalog = ScenarioReasons.NotInCatalog;
}

/// <summary>How a module is billed, the <c>billing.model</c> of its descriptor.</summary>
public static class ScenarioBillingModels
{
    /// <summary>Billed once for each run.</summary>
    public const string Episodic = "episodic";

    /// <summary>Billed for as long as it is set up.</summary>
    public const string Standing = "standing";

    /// <summary>Nothing is billed.</summary>
    public const string None = "none";

    /// <summary>The models, comma-separated, for messages.</summary>
    public const string Names = Episodic + ", " + Standing + ", " + None;
}

/// <summary>What a plan says of the cost of a module: the descriptor's meters carry no price, so the amount is the one that is metered after the run.</summary>
public static class ScenarioEstimates
{
    /// <summary>The module bills nothing.</summary>
    public const string None = "none";

    /// <summary>The amount is metered after the run.</summary>
    public const string MeteredAfterRun = "metered after run";
}

/// <summary>The manifest paths that a scenario's defaults suggest; they are never applied.</summary>
public static class ScenarioSuggestionPaths
{
    /// <summary>The frequency of the schedule.</summary>
    public const string ScheduleFrequency = "spec.schedule.frequency";

    /// <summary>The recovery-point tier a restore prefers.</summary>
    public const string TierPreference = "spec.restore.recoveryPoint.tierPreference";
}

/// <summary>The frequencies a scenario may suggest for the schedule.</summary>
public static class ScenarioFrequencies
{
    /// <summary>Every week.</summary>
    public const string Weekly = "weekly";

    /// <summary>Every month.</summary>
    public const string Monthly = "monthly";

    /// <summary>Every quarter.</summary>
    public const string Quarterly = "quarterly";

    /// <summary>The frequencies, comma-separated, for messages.</summary>
    public const string Names = Weekly + ", " + Monthly + ", " + Quarterly;

    private static readonly ScanVocabulary Vocabulary = new("frequency", Names);

    /// <summary>Whether the value is exactly one of the frequencies.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>The recovery-point tiers a scenario may suggest: the ones the manifest extension allows.</summary>
public static class ScenarioTierPreferences
{
    /// <summary>The snapshot tier.</summary>
    public const string Snapshot = "snapshot";

    /// <summary>The vault tier.</summary>
    public const string Vault = "vault";

    /// <summary>Either tier.</summary>
    public const string Any = "any";

    /// <summary>The tiers, comma-separated, for messages.</summary>
    public const string Names = Snapshot + ", " + Vault + ", " + Any;

    private static readonly ScanVocabulary Vocabulary = new("tier preference", Names);

    /// <summary>Whether the value is exactly one of the tiers.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>The texts that the scenario surfaces say when they have nothing to list, typed once so each surface says the same thing.</summary>
public static class ScenarioMessages
{
    /// <summary>The catalog holds no scenario template.</summary>
    public const string NoScenarios = "There are no scenario templates in the catalog.";
}

/// <summary>One module entry of a scenario: the entry that the scenario lays over a manifest's resolved profile.</summary>
/// <param name="Stage">The stage it is under (<see cref="StageNames"/>).</param>
/// <param name="Id">The module id.</param>
/// <param name="Entry">The entry as the scenario file holds it: <c>enabled</c>, and optionally <c>mode</c>, <c>required</c> and <c>options</c>.</param>
public sealed record ScenarioEntry(string Stage, string Id, JsonElement Entry);

/// <summary>What a scenario suggests for the manifest outside its module entries; each is <see langword="null"/> when the scenario suggests nothing.</summary>
/// <param name="ScheduleFrequency">The frequency of the schedule (<see cref="ScenarioFrequencies"/>).</param>
/// <param name="TierPreference">The recovery-point tier a restore prefers (<see cref="ScenarioTierPreferences"/>).</param>
public sealed record ScenarioDefaults(string? ScheduleFrequency, string? TierPreference);

/// <summary>A scenario template as the catalog holds it: a bounded overlay of module entries per stage for a named recovery or validation purpose.</summary>
public sealed record ScenarioTemplate
{
    /// <summary>The scenario id, also its file name.</summary>
    public required string Id { get; init; }

    /// <summary>The name shown to people.</summary>
    public required string Title { get; init; }

    /// <summary>What the scenario is for.</summary>
    public required string Purpose { get; init; }

    /// <summary>The CELL types the scenario is for (<see cref="ScanCellTypes"/>); for any other the scenario does not apply.</summary>
    public required IReadOnlyList<string> AppliesTo { get; init; }

    /// <summary>The module entries, ordered by stage and then by id in ordinal order.</summary>
    public required IReadOnlyList<ScenarioEntry> Entries { get; init; }

    /// <summary>What the scenario suggests for the schedule and the restore tier.</summary>
    public required ScenarioDefaults Defaults { get; init; }

    /// <summary>The documentation links of the scenario, all https.</summary>
    public required IReadOnlyList<string> Docs { get; init; }
}

/// <summary>One scenario as the list shows it.</summary>
public sealed record ScenarioSummary
{
    /// <summary>The scenario id.</summary>
    public required string Id { get; init; }

    /// <summary>The name shown to people.</summary>
    public required string Title { get; init; }

    /// <summary>What the scenario is for.</summary>
    public required string Purpose { get; init; }

    /// <summary>The CELL types the scenario is for.</summary>
    public required IReadOnlyList<string> AppliesTo { get; init; }

    /// <summary>The stages that hold at least one module entry, in stage order.</summary>
    public required IReadOnlyList<string> Stages { get; init; }

    /// <summary>The number of module entries in all.</summary>
    public required int ModuleCount { get; init; }
}

/// <summary>The scenario a resolution is of.</summary>
/// <param name="Id">The scenario id.</param>
/// <param name="Title">The name shown to people.</param>
public sealed record ScenarioReference(string Id, string Title);

/// <summary>What a pre-flight said about a module: a result with the id of the module and whether its prerequisites are met.</summary>
/// <param name="Id">The module id, a token.</param>
/// <param name="Ok">Whether the prerequisites are met; <see langword="false"/> makes the module's entry <see cref="ScenarioReasons.PrerequisiteUnmet"/>.</param>
/// <param name="Kind">The kind of the prerequisite that was checked, or <see langword="null"/>.</param>
/// <param name="Message">What the check found, or <see langword="null"/>.</param>
/// <param name="Remediation">What to do about it, or <see langword="null"/>.</param>
public sealed record ScenarioPreflightResult(string Id, bool Ok, string? Kind = null, string? Message = null, string? Remediation = null);

/// <summary>What one module's row of a resolved profile says, as the diff shows it.</summary>
public sealed record ScenarioRowState
{
    /// <summary>Whether the module is switched on.</summary>
    public required bool Enabled { get; init; }

    /// <summary>Its mode (<see cref="ScanModes"/>); <see langword="null"/> when the module is not in the catalog.</summary>
    public string? Mode { get; init; }

    /// <summary>Whether incomplete coverage of the module fails the stage.</summary>
    public required bool Required { get; init; }

    /// <summary>Its options, by name.</summary>
    public required IReadOnlyDictionary<string, JsonElement> Options { get; init; }

    /// <summary>Which layer decided the row (<see cref="StageProfileSources"/>, <see cref="ScenarioRowSources"/>).</summary>
    public required string Source { get; init; }

    /// <summary>Why the module will not run (<see cref="StageProfileReasons"/>); <see langword="null"/> when it will.</summary>
    public string? Reason { get; init; }
}

/// <summary>What a scenario does to one module it names.</summary>
public sealed record ScenarioDiffRow
{
    /// <summary>The stage the scenario puts the module under.</summary>
    public required string Stage { get; init; }

    /// <summary>The module id.</summary>
    public required string Module { get; init; }

    /// <summary>What the scenario does (<see cref="ScenarioChanges"/>).</summary>
    public required string Change { get; init; }

    /// <summary>The module's row for the manifest as it is.</summary>
    public required ScenarioRowState Before { get; init; }

    /// <summary>The module's row once the scenario is applied; for a conflict and a row that is not applied, the row of the manifest as it is.</summary>
    public required ScenarioRowState After { get; init; }

    /// <summary>Why a row is a conflict or is not applied (<see cref="ScenarioReasons"/>); <see langword="null"/> for any other change.</summary>
    public string? Reason { get; init; }
}

/// <summary>A prerequisite of a module in a plan, with what is known about it: <see cref="Ok"/> is <see langword="null"/> when nobody has checked it.</summary>
/// <param name="Id">The prerequisite id.</param>
/// <param name="Kind">What kind of prerequisite it is.</param>
/// <param name="Ok">Whether it is met; <see langword="null"/> when it is unverified.</param>
/// <param name="Message">What is known; <see cref="ScenarioReasons.Unverified"/> when nothing is.</param>
/// <param name="Remediation">What to do about it, or <see langword="null"/>.</param>
public sealed record ScenarioPrerequisite(string Id, string? Kind, bool? Ok, string? Message, string? Remediation);

/// <summary>What a module costs: the descriptor's billing meters, with no price.</summary>
/// <param name="Model">How it is billed (<see cref="ScenarioBillingModels"/>).</param>
/// <param name="Unit">What is metered.</param>
/// <param name="Notes">What else the bill includes, and any cap.</param>
/// <param name="Estimate">The amount: <see cref="ScenarioEstimates.None"/> or <see cref="ScenarioEstimates.MeteredAfterRun"/>.</param>
public sealed record ScenarioEstimatedCost(string Model, string Unit, string Notes, string Estimate);

/// <summary>One module of a resolved plan: whether it will run, why not, and what it needs and costs.</summary>
public sealed record ScenarioPlanRow
{
    /// <summary>The stage it runs in.</summary>
    public required string Stage { get; init; }

    /// <summary>The module id.</summary>
    public required string Id { get; init; }

    /// <summary>Whether it will run: switched on, available, with no unmet prerequisite.</summary>
    public required bool WillRun { get; init; }

    /// <summary>Why it will not run; <see langword="null"/> when it will.</summary>
    public string? SkipReason { get; init; }

    /// <summary>Its mode.</summary>
    public required string Mode { get; init; }

    /// <summary>Whether incomplete coverage of it fails the stage.</summary>
    public required bool Required { get; init; }

    /// <summary>How far it can be trusted (<see cref="StageMaturities"/>).</summary>
    public required string Maturity { get; init; }

    /// <summary>Its build-order tier (<see cref="StageTiers"/>).</summary>
    public required string Tier { get; init; }

    /// <summary>Whether Forge ships it on Azure services.</summary>
    public required bool Native { get; init; }

    /// <summary>What it needs, and what is known about each.</summary>
    public required IReadOnlyList<ScenarioPrerequisite> Prerequisites { get; init; }

    /// <summary>What it costs.</summary>
    public required ScenarioEstimatedCost EstimatedCost { get; init; }
}

/// <summary>The number of planned modules for each way a module is billed.</summary>
/// <param name="Episodic">Modules billed once for each run.</param>
/// <param name="Standing">Modules billed for as long as they are set up.</param>
/// <param name="None">Modules that bill nothing.</param>
public sealed record ScenarioBillingCounts(int Episodic, int Standing, int None);

/// <summary>What a plan comes to.</summary>
/// <param name="Run">The modules that will run.</param>
/// <param name="Skipped">The modules that will not.</param>
/// <param name="UnverifiedPrerequisites">The prerequisites nobody has checked.</param>
/// <param name="NotApplied">The scenario's entries that are not applied.</param>
/// <param name="ByBillingModel">The cost summary: the number of modules for each billing model.</param>
public sealed record ScenarioPlanSummary(int Run, int Skipped, int UnverifiedPrerequisites, int NotApplied, ScenarioBillingCounts ByBillingModel);

/// <summary>The resolved plan: one row for each module of the stages, ordered by stage and then by id, and what the plan comes to.</summary>
/// <param name="Rows">The rows.</param>
/// <param name="Summary">What the plan comes to.</param>
public sealed record ScenarioPlan(IReadOnlyList<ScenarioPlanRow> Rows, ScenarioPlanSummary Summary);

/// <summary>A suggestion of a scenario for the manifest, never applied.</summary>
/// <param name="Path">The manifest path.</param>
/// <param name="Value">The suggested value.</param>
public sealed record ScenarioSuggestion(string Path, string Value);

/// <summary>What applying a scenario to a manifest would do: the diff, the resolved plan, the cost summary, the suggestions and the warnings. It holds no timestamp.</summary>
public sealed record ScenarioResolution
{
    /// <summary>The version of this shape.</summary>
    public const int CurrentSchemaVersion = 1;

    /// <summary>The version of this shape; <see cref="CurrentSchemaVersion"/>.</summary>
    public required int SchemaVersion { get; init; }

    /// <summary>The scenario that was resolved.</summary>
    public required ScenarioReference Scenario { get; init; }

    /// <summary>The CELL type it was resolved for.</summary>
    public required string CellType { get; init; }

    /// <summary>Whether the scenario is for that CELL type.</summary>
    public required bool Applicable { get; init; }

    /// <summary>What the scenario does to each module it names, ordered by stage and then by id.</summary>
    public required IReadOnlyList<ScenarioDiffRow> Diff { get; init; }

    /// <summary>The resolved plan.</summary>
    public required ScenarioPlan Plan { get; init; }

    /// <summary>What the scenario suggests for the manifest and the resolution never applies.</summary>
    public required IReadOnlyList<ScenarioSuggestion> Suggestions { get; init; }

    /// <summary>What a person should know about the plan, in ordinal order and each once.</summary>
    public required IReadOnlyList<string> Warnings { get; init; }
}

/// <summary>The options of a module in a view: at most <see cref="StageViewLimits.Options"/> of them.</summary>
/// <param name="Defaults">The default value of each option shown, a JSON object.</param>
/// <param name="Schema">The schema of the options, with the options that are not shown taken out of its properties.</param>
/// <param name="Omitted">How many options the cap left out.</param>
public sealed record StageModuleOptionsView(JsonElement Defaults, JsonElement Schema, int Omitted);

/// <summary>
/// One stage module with everything its descriptor says, cut for a view: the options, prerequisites, egress hosts, identity roles and documentation
/// links stop at their <see cref="StageViewLimits"/> and each member that ends in <c>Omitted</c> says how many the cap left out.
/// </summary>
public sealed record StageModuleView
{
    /// <summary>The module id.</summary>
    public required string Id { get; init; }

    /// <summary>The name shown to people.</summary>
    public required string DisplayName { get; init; }

    /// <summary>The stage it runs in (<see cref="StageNames"/>).</summary>
    public required string Stage { get; init; }

    /// <summary>What it is, the <c>class</c> of its descriptor.</summary>
    public required string Class { get; init; }

    /// <summary>How far it can be trusted (<see cref="StageMaturities"/>).</summary>
    public required string Maturity { get; init; }

    /// <summary>The build-order tier.</summary>
    public required string Tier { get; init; }

    /// <summary>The group of modules that it belongs to.</summary>
    public required string Group { get; init; }

    /// <summary>Where it is in its life (<see cref="ScanModuleStatuses"/>).</summary>
    public required string Status { get; init; }

    /// <summary>Whether Forge ships it on Azure services.</summary>
    public required bool Native { get; init; }

    /// <summary>The data shapes it can inspect.</summary>
    public required IReadOnlyList<string> AppliesTo { get; init; }

    /// <summary>What the module does by default in each CELL type.</summary>
    public required IReadOnlyDictionary<string, ScanCellDefault> Defaults { get; init; }

    /// <summary>How the module is billed.</summary>
    public required string BillingModel { get; init; }

    /// <summary>The kinds of prerequisite it needs.</summary>
    public required IReadOnlyList<string> PrerequisiteKinds { get; init; }

    /// <summary>Where the module's answer comes from.</summary>
    public required string VerdictSource { get; init; }

    /// <summary>Its weight in the coverage-aware score.</summary>
    public required double Weight { get; init; }

    /// <summary>What it bills.</summary>
    public required ScanBilling Billing { get; init; }

    /// <summary>Its options, at most <see cref="StageViewLimits.Options"/>.</summary>
    public required StageModuleOptionsView Options { get; init; }

    /// <summary>What it needs before it can run, at most <see cref="StageViewLimits.Prerequisites"/>.</summary>
    public required IReadOnlyList<ScanPrerequisite> Prerequisites { get; init; }

    /// <summary>The prerequisites that the cap left out.</summary>
    public required int PrerequisitesOmitted { get; init; }

    /// <summary>The hosts it contacts, at most <see cref="StageViewLimits.EgressHosts"/>.</summary>
    public required IReadOnlyList<string> Egress { get; init; }

    /// <summary>The egress hosts that the cap left out.</summary>
    public required int EgressOmitted { get; init; }

    /// <summary>The roles the drill runner needs, at most <see cref="StageViewLimits.IdentityRoles"/>.</summary>
    public required IReadOnlyList<ScanIdentityRole> IdentityRoles { get; init; }

    /// <summary>The identity roles that the cap left out.</summary>
    public required int IdentityRolesOmitted { get; init; }

    /// <summary>The documentation surfaces it affects, at most <see cref="StageViewLimits.DocumentationLinks"/>.</summary>
    public required IReadOnlyList<string> Docs { get; init; }

    /// <summary>The documentation links that the cap left out.</summary>
    public required int DocsOmitted { get; init; }

    /// <summary>The partner capability the descriptor says it stands in for; <see langword="null"/> when it names none.</summary>
    public string? Replaces { get; init; }

    /// <summary>The verdict tags of the native-parity matrix for the capability it covers.</summary>
    public IReadOnlyList<string> Parity { get; init; } = [];

    /// <summary>The reasons it can return beyond its prerequisite ids.</summary>
    public IReadOnlyList<string> Reasons { get; init; } = [];

    /// <summary>The licence of an open-source module; <see langword="null"/> for any other.</summary>
    public StageModuleLicence? Licence { get; init; }

    /// <summary>Cuts a module at the caps of a view.</summary>
    /// <param name="detail">The module as the catalog holds it.</param>
    public static StageModuleView From(StageModuleDetail detail)
    {
        ArgumentNullException.ThrowIfNull(detail);
        return new StageModuleView
        {
            Id = detail.Id,
            DisplayName = detail.DisplayName,
            Stage = detail.Stage,
            Class = detail.Class,
            Maturity = detail.Maturity,
            Tier = detail.Tier,
            Group = detail.Group,
            Status = detail.Status,
            Native = detail.Native,
            AppliesTo = detail.AppliesTo,
            Defaults = detail.Defaults,
            BillingModel = detail.BillingModel,
            PrerequisiteKinds = detail.PrerequisiteKinds,
            VerdictSource = detail.VerdictSource,
            Weight = detail.Weight,
            Billing = detail.Billing,
            Options = CutOptions(detail.Options),
            Prerequisites = [.. detail.Prerequisites.Take(StageViewLimits.Prerequisites)],
            PrerequisitesOmitted = Omitted(detail.Prerequisites.Count, StageViewLimits.Prerequisites),
            Egress = [.. detail.Egress.Take(StageViewLimits.EgressHosts)],
            EgressOmitted = Omitted(detail.Egress.Count, StageViewLimits.EgressHosts),
            IdentityRoles = [.. detail.IdentityRoles.Take(StageViewLimits.IdentityRoles)],
            IdentityRolesOmitted = Omitted(detail.IdentityRoles.Count, StageViewLimits.IdentityRoles),
            Docs = [.. detail.Docs.Take(StageViewLimits.DocumentationLinks)],
            DocsOmitted = Omitted(detail.Docs.Count, StageViewLimits.DocumentationLinks),
            Replaces = detail.Replaces,
            Parity = detail.Parity,
            Reasons = detail.Reasons,
            Licence = detail.Licence,
        };
    }

    private static int Omitted(int count, int cap) => Math.Max(0, count - cap);

    // An option is a name that the defaults or the schema's properties hold; the first names in ordinal order are the ones that stay.
    private static StageModuleOptionsView CutOptions(ScanModuleOptions options)
    {
        var names = new SortedSet<string>(StringComparer.Ordinal);
        if (options.Defaults.ValueKind == JsonValueKind.Object)
        {
            names.UnionWith(options.Defaults.EnumerateObject().Select(property => property.Name));
        }

        if (options.Schema.ValueKind == JsonValueKind.Object
            && options.Schema.TryGetProperty("properties", out var properties)
            && properties.ValueKind == JsonValueKind.Object)
        {
            names.UnionWith(properties.EnumerateObject().Select(property => property.Name));
        }

        if (names.Count <= StageViewLimits.Options || options.Defaults.ValueKind != JsonValueKind.Object || options.Schema.ValueKind != JsonValueKind.Object)
        {
            return new StageModuleOptionsView(options.Defaults, options.Schema, 0);
        }

        var kept = names.Take(StageViewLimits.Options).ToHashSet(StringComparer.Ordinal);
        var defaults = new JsonObject();
        foreach (var property in options.Defaults.EnumerateObject().Where(property => kept.Contains(property.Name)))
        {
            defaults[property.Name] = JsonNode.Parse(property.Value.GetRawText());
        }

        var schema = JsonNode.Parse(options.Schema.GetRawText())!.AsObject();
        if (schema["properties"] is JsonObject schemaProperties)
        {
            foreach (var name in schemaProperties.Select(pair => pair.Key).Where(name => !kept.Contains(name)).ToList())
            {
                schemaProperties.Remove(name);
            }
        }

        return new StageModuleOptionsView(JsonSerializer.SerializeToElement(defaults), JsonSerializer.SerializeToElement(schema), names.Count - kept.Count);
    }
}

/// <summary>
/// What one recorded run holds, as the MCP tool and the GraphQL field show it: the run when the results source has it, and otherwise only what is
/// known of a drill that succeeded without stage results. The evidence pointer is always <see langword="null"/> and <see cref="Message"/> says why.
/// </summary>
public sealed record DrRunEvidenceView
{
    /// <summary>The drill's operation id.</summary>
    public required string OperationId { get; init; }

    /// <summary>The CELL it ran in.</summary>
    public string? CellId { get; init; }

    /// <summary>When the drill was recorded.</summary>
    public DateTimeOffset? CompletedAt { get; init; }

    /// <summary>The overall result, as recorded; <see langword="null"/> when the source has no stage results for the drill.</summary>
    public string? OverallResult { get; init; }

    /// <summary>The score, as recorded.</summary>
    public int? Score { get; init; }

    /// <summary>The version of the score definition, as recorded.</summary>
    public string? ScoreVersion { get; init; }

    /// <summary>The recorded RTO.</summary>
    public MeasuredRecoveryView? Rto { get; init; }

    /// <summary>The recorded RPO.</summary>
    public MeasuredRecoveryView? Rpo { get; init; }

    /// <summary>Every module of the run, ordered by stage and then by id. The tool pages it and the GraphQL type serves it as a connection.</summary>
    public required IReadOnlyList<StageModuleResultView> Modules { get; init; }

    /// <summary>What to say when <see cref="Modules"/> is empty: that the source holds no stage results for the drill, or that it is not configured; otherwise <see langword="null"/>.</summary>
    public string? ModulesMessage { get; init; }

    /// <summary>The pointer to the evidence bundle; always <see langword="null"/>.</summary>
    public string? EvidenceBundle { get; init; }

    /// <summary>Why there is no pointer (<see cref="StageResultsMessages.EvidencePointer"/>).</summary>
    public required string Message { get; init; }

    /// <summary>Where the answer comes from (<see cref="ScanResultsSources"/>).</summary>
    public required string DataSource { get; init; }

    /// <summary>What a drill that succeeded says when the results source holds no stage results for it. It names two tools, and a test holds each name to a registered tool.</summary>
    public const string NoStageResultsMessage = "No stage results are recorded for this drill: it ran before the stage modules existed, it was simulated, or it is outside the lookback window of the results source. dr_history lists the drills of a CELL, and stage_module_list lists the modules a drill can record.";

    /// <summary>The run with every module it holds.</summary>
    /// <param name="evidence">The run, as the results service read it.</param>
    public static DrRunEvidenceView Of(RunEvidence evidence)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        return new DrRunEvidenceView
        {
            OperationId = evidence.OperationId,
            CellId = evidence.CellId,
            CompletedAt = evidence.CompletedAt,
            OverallResult = evidence.OverallResult,
            Score = evidence.Score,
            ScoreVersion = evidence.ScoreVersion,
            Rto = evidence.Rto,
            Rpo = evidence.Rpo,
            Modules = evidence.Modules,
            ModulesMessage = evidence.Modules.Count == 0 ? NoStageResultsMessage : null,
            EvidenceBundle = null,
            Message = StageResultsMessages.EvidencePointer,
            DataSource = evidence.DataSource,
        };
    }

    /// <summary>What is known of a drill the results source holds no stage results for: the operation and nothing recorded.</summary>
    /// <param name="operationId">The operation id.</param>
    /// <param name="cellId">The CELL the operation ran in.</param>
    /// <param name="dataSource">The source of the results service.</param>
    public static DrRunEvidenceView WithoutStageResults(string operationId, string? cellId, string dataSource) =>
        new()
        {
            OperationId = operationId,
            CellId = cellId,
            Modules = [],
            ModulesMessage = string.Equals(dataSource, ScanResultsSources.Unconfigured, StringComparison.Ordinal) ? StageResultsMessages.Unconfigured : NoStageResultsMessage,
            EvidenceBundle = null,
            Message = StageResultsMessages.EvidencePointer,
            DataSource = dataSource,
        };
}

/// <summary>Cuts what a view shows of a protection posture at the caps of <see cref="StageViewLimits"/>.</summary>
public static class StageSurfaceViews
{
    /// <summary>The answer with the vaults and the findings of its posture cut at their caps; the omitted counts say how many were left out. An answer with no posture is returned as it is.</summary>
    /// <param name="result">The answer of the results service.</param>
    public static ProtectionPostureResult Cut(ProtectionPostureResult result)
    {
        ArgumentNullException.ThrowIfNull(result);
        if (result.Posture is not { } posture
            || (posture.Vaults.Count <= StageViewLimits.Vaults && posture.Findings.Count <= StageViewLimits.Findings))
        {
            return result;
        }

        return result with
        {
            Posture = posture with
            {
                Vaults = [.. posture.Vaults.Take(StageViewLimits.Vaults)],
                VaultsOmitted = posture.VaultsOmitted + Math.Max(0, posture.Vaults.Count - StageViewLimits.Vaults),
                Findings = [.. posture.Findings.Take(StageViewLimits.Findings)],
                FindingsOmitted = posture.FindingsOmitted + Math.Max(0, posture.Findings.Count - StageViewLimits.Findings),
            },
        };
    }
}
