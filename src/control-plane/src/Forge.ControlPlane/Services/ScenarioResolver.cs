using System.Text.Json;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Resolves a scenario template against a manifest: what applying the scenario would do to the
/// manifest's resolved profile, the plan that results with the cost meters of each module, the suggestions of the scenario and what a person should know.
/// It is the C# counterpart of the PowerShell <c>Resolve-Scenario</c> and gives the same diff, plan, summary, suggestions and warnings, so a golden file
/// that was exported from the PowerShell resolver is also the serialization of this one's answer. It resolves through
/// <see cref="StageProfileResolver"/> for the manifest as it is (before), for the manifest with every applicable scenario entry laid over it (desired) and
/// for the manifest with the scenario entries that no explicit entry already decides (actual), so the stage logic exists once.
/// </summary>
/// <remarks>
/// The resolver is pure: it reads its arguments and the two catalogs and nothing else, holds no state between calls, has no clock, and gives the same
/// answer for the same arguments, sorted by stage order and then by module id. A scenario entry is never applied when its CELL type is not one the
/// scenario is for, when the catalog has no such module, when the module's status is not <c>available</c>, when its licence needs an opt-in and the manifest
/// has no explicit entry for it, or when a pre-flight result says a prerequisite is unmet: the diff row says which. An explicit entry of the manifest always wins.
/// One difference from the PowerShell resolver: the profile resolver writes no warning for a manifest key that is within two edits of a module id (see
/// <see cref="StageProfileResolver"/>), so such a key adds none to the warnings here either.
/// </remarks>
public sealed class ScenarioResolver
{
    private static readonly IReadOnlyDictionary<string, JsonElement> NoOptions = new Dictionary<string, JsonElement>(StringComparer.Ordinal).AsReadOnly();

    private readonly IStageModuleCatalogService catalog;
    private readonly StageProfileResolver profiles;

    /// <summary>Creates the resolver over the stage-module catalog and the stage profile resolver.</summary>
    /// <param name="catalog">The stage-module catalog: the descriptors of every module, whose status, licence, prerequisites and billing a resolution reads.</param>
    /// <param name="profiles">Resolves the profile of one stage from a manifest's entries.</param>
    public ScenarioResolver(IStageModuleCatalogService catalog, StageProfileResolver profiles)
    {
        ArgumentNullException.ThrowIfNull(catalog);
        ArgumentNullException.ThrowIfNull(profiles);
        this.catalog = catalog;
        this.profiles = profiles;
    }

    /// <summary>Resolves a scenario for a CELL type against the entries of a manifest.</summary>
    /// <param name="scenario">The scenario template.</param>
    /// <param name="cellType">The CELL type (<see cref="ScanCellTypes"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="manifest">The module entries of the manifest (<see cref="StageEntries.FromDocument"/> or the manifest YAML), or <see langword="null"/> for none.</param>
    /// <param name="preflight">What a pre-flight said about modules, or <see langword="null"/> when nothing was checked; a result with <c>Ok</c> false makes the module's entry not applied.</param>
    /// <exception cref="ArgumentNullException"><paramref name="scenario"/> is <see langword="null"/>.</exception>
    /// <exception cref="ArgumentException">The CELL type is blank or unknown, a pre-flight result is not an id with a flag or is listed twice, or an entry of the manifest or of the scenario breaks a rule of the stage profile; the message lists every problem.</exception>
    public ScenarioResolution Resolve(ScenarioTemplate scenario, string cellType, StageEntries? manifest = null, IReadOnlyList<ScenarioPreflightResult>? preflight = null)
    {
        ArgumentNullException.ThrowIfNull(scenario);
        var cell = ScanCellTypes.Normalize(cellType, nameof(cellType));
        var original = manifest ?? StageEntries.None;
        var results = PreflightMap(preflight);
        var descriptors = catalog.Modules.ToDictionary(module => module.Id, StringComparer.Ordinal);
        var explicitEntries = ExplicitEntries(original);
        var applicable = scenario.AppliesTo.Contains(cell, StringComparer.Ordinal);
        var states = scenario.Entries.Select(entry => StateOf(entry, explicitEntries.ContainsKey(entry.Id), descriptors.GetValueOrDefault(entry.Id), applicable, results)).ToList();

        var before = Resolve(cell, original, ScanProfile(View.Before, explicitEntries, descriptors, states));
        var desired = Resolve(cell, Overlay(original, states, View.Desired), ScanProfile(View.Desired, explicitEntries, descriptors, states));
        var actual = Resolve(cell, Overlay(original, states, View.Actual), ScanProfile(View.Actual, explicitEntries, descriptors, states));

        var diff = new List<ScenarioDiffRow>();
        foreach (var stage in StageNames.All)
        {
            var rows = new StageRows(Index(before[stage]), Index(desired[stage]), Index(actual[stage]));
            diff.AddRange(states.Where(state => string.Equals(state.Item.Stage, stage, StringComparison.Ordinal)).Select(state => DiffRow(state, rows)));
        }

        var stateById = new Dictionary<string, ScenarioState>(StringComparer.Ordinal);
        foreach (var state in states)
        {
            stateById[state.Item.Id] = state;
        }

        var planRows = StageNames.All
            .SelectMany(stage => actual[stage])
            .Select(row => PlanRow(row, descriptors[row.Id], results.GetValueOrDefault(row.Id), stateById.GetValueOrDefault(row.Id)))
            .ToList();
        return new ScenarioResolution
        {
            SchemaVersion = ScenarioResolution.CurrentSchemaVersion,
            Scenario = new ScenarioReference(scenario.Id, scenario.Title),
            CellType = cell,
            Applicable = applicable,
            Diff = diff,
            Plan = new ScenarioPlan(planRows, Summary(planRows, diff)),
            Suggestions = Suggestions(scenario.Defaults),
            Warnings = Warnings(planRows),
        };
    }

    // The three ways the scenario is laid over the manifest: not at all, every applicable entry replacing the manifest's own, and only the entries that
    // no explicit entry already decides.
    private enum View
    {
        Before,
        Desired,
        Actual,
    }

    // One entry of the scenario with what decides it: whether the manifest has an explicit entry for the module, and why the entry is not applied.
    private sealed record ScenarioState(ScenarioEntry Item, bool Explicit, string? Reason)
    {
        public bool Apply => Reason is null;
    }

    // The row of one module in each of the three resolutions of its stage.
    private sealed record StageRows(Dictionary<string, StageProfileRow> Before, Dictionary<string, StageProfileRow> Desired, Dictionary<string, StageProfileRow> Actual);

    private static Dictionary<string, StageProfileRow> Index(IReadOnlyList<StageProfileRow> rows) => rows.ToDictionary(row => row.Id, StringComparer.Ordinal);

    private static ScenarioState StateOf(
        ScenarioEntry item,
        bool isExplicit,
        StageModuleDetail? descriptor,
        bool applicable,
        Dictionary<string, ScenarioPreflightResult> results)
    {
        var reason = !applicable ? ScenarioReasons.CellTypeNotApplicable
            : descriptor is null ? ScenarioReasons.NotInCatalog
            : !string.Equals(descriptor.Status, ScanModuleStatuses.Available, StringComparison.Ordinal) ? ScenarioReasons.NotAvailable(descriptor.Status)
            : !isExplicit && string.Equals(descriptor.Licence?.Class, StageLicenceClasses.CustomerOptIn, StringComparison.Ordinal) ? ScenarioReasons.LicenceOptInRequired
            : null;
        if (reason is null && results.TryGetValue(item.Id, out var result) && !result.Ok)
        {
            reason = ScenarioReasons.PrerequisiteUnmet;
        }

        return new ScenarioState(item, isExplicit, reason);
    }

    // The explicit entries of the manifest by module id, from every place that holds one; the later place wins, as it does in the PowerShell resolver.
    private static Dictionary<string, JsonElement> ExplicitEntries(StageEntries entries)
    {
        var map = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (var section in new[] { entries.Modules, entries.Integrity, entries.Functional })
        {
            foreach (var pair in section.OrderBy(pair => pair.Key, StringComparer.Ordinal))
            {
                map[pair.Key] = pair.Value;
            }
        }

        return map;
    }

    private static Dictionary<string, ScenarioPreflightResult> PreflightMap(IReadOnlyList<ScenarioPreflightResult>? results)
    {
        var map = new Dictionary<string, ScenarioPreflightResult>(StringComparer.Ordinal);
        foreach (var result in results ?? [])
        {
            if (result.Id is not { } id || !ScanTokens.Pattern().IsMatch(id))
            {
                throw new ArgumentException("A pre-flight result needs a token id and a Boolean ok member.", nameof(results));
            }

            if (!map.TryAdd(id, result))
            {
                throw new ArgumentException($"Pre-flight result '{id}' is listed more than once.", nameof(results));
            }
        }

        return map;
    }

    // The manifest with the scenario's entries laid over it, as Resolve-StageProfile reads them: an entry of stage integrity or functional sits under
    // spec.validation, every other stage under spec.modules, and the entries of stage scan are not read from a manifest at all (see ScanProfile).
    private static StageEntries Overlay(StageEntries original, List<ScenarioState> states, View view)
    {
        var modules = new Dictionary<string, JsonElement>(original.Modules, StringComparer.Ordinal);
        var integrity = new Dictionary<string, JsonElement>(original.Integrity, StringComparer.Ordinal);
        var functional = new Dictionary<string, JsonElement>(original.Functional, StringComparer.Ordinal);
        foreach (var state in states.Where(candidate => candidate.Apply))
        {
            var id = state.Item.Id;
            if (state.Explicit && view == View.Desired)
            {
                modules.Remove(id);
                integrity.Remove(id);
                functional.Remove(id);
            }

            if (state.Explicit && view == View.Actual)
            {
                continue;
            }

            switch (state.Item.Stage)
            {
                case ScoreStages.Scan:
                    break;
                case ScoreStages.Integrity:
                    integrity[id] = state.Item.Entry;
                    break;
                case ScoreStages.Functional:
                    functional[id] = state.Item.Entry;
                    break;
                default:
                    modules[id] = state.Item.Entry;
                    break;
            }
        }

        return new StageEntries(modules, integrity, functional, original.Problems);
    }

    // The scan profile of a view: the explicit entries of the manifest that name a scan module, and for the desired view the scenario's entries over them,
    // for the actual view the scenario's entries the manifest has no explicit entry for. The before view holds the explicit entries alone.
    private static StageEntries ScanProfile(View view, Dictionary<string, JsonElement> explicitEntries, Dictionary<string, StageModuleDetail> descriptors, List<ScenarioState> states)
    {
        var modules = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (var (id, entry) in explicitEntries.Where(pair => descriptors.TryGetValue(pair.Key, out var module) && string.Equals(module.Stage, ScoreStages.Scan, StringComparison.Ordinal)))
        {
            modules[id] = entry;
        }

        foreach (var state in states.Where(candidate => candidate.Apply && string.Equals(candidate.Item.Stage, ScoreStages.Scan, StringComparison.Ordinal)))
        {
            if (view == View.Before || (view == View.Actual && state.Explicit))
            {
                continue;
            }

            modules[state.Item.Id] = state.Item.Entry;
        }

        return StageEntries.None with { Modules = modules };
    }

    // The rows of every stage for one view of the manifest.
    private Dictionary<string, IReadOnlyList<StageProfileRow>> Resolve(string cell, StageEntries manifest, StageEntries scanProfile) =>
        StageNames.All.ToDictionary(
            stage => stage,
            stage => string.Equals(stage, ScoreStages.Scan, StringComparison.Ordinal) ? profiles.Resolve(cell, stage, null, scanProfile) : profiles.Resolve(cell, stage, manifest),
            StringComparer.Ordinal);

    private static ScenarioDiffRow DiffRow(ScenarioState state, StageRows rows)
    {
        var id = state.Item.Id;
        var beforeRow = rows.Before.GetValueOrDefault(id);
        var actualRow = rows.Actual.GetValueOrDefault(id);
        var before = Project(beforeRow);
        var actual = Project(actualRow);
        var desired = Project(rows.Desired.GetValueOrDefault(id), ScenarioRowSources.Scenario);

        string change;
        string? reason = null;
        ScenarioRowState after;
        if (!state.Apply)
        {
            change = ScenarioChanges.NotApplied;
            reason = state.Reason;
            after = before;
        }
        else if (state.Explicit)
        {
            change = Same(before, desired) ? ScenarioChanges.Unchanged : ScenarioChanges.Conflict;
            reason = string.Equals(change, ScenarioChanges.Conflict, StringComparison.Ordinal) ? ScenarioReasons.ExplicitManifestEntry : null;
            after = Project(beforeRow, StageProfileSources.Manifest);
        }
        else if (!Same(before, actual))
        {
            after = Project(actualRow, ScenarioRowSources.Scenario);
            change = !actual.Enabled && before.Enabled ? ScenarioChanges.Disabled
                : actual.Enabled && !before.Enabled ? ScenarioChanges.Added
                : ScenarioChanges.Changed;
        }
        else
        {
            change = ScenarioChanges.Unchanged;
            after = Project(actualRow, ScenarioRowSources.Scenario);
        }

        return new ScenarioDiffRow { Stage = state.Item.Stage, Module = id, Change = change, Before = before, After = after, Reason = reason };
    }

    // The row as the diff shows it; a module the catalog does not have has no row, and says where that came from.
    private static ScenarioRowState Project(StageProfileRow? row, string? source = null) => row is null
        ? new ScenarioRowState { Enabled = false, Mode = null, Required = false, Options = NoOptions, Source = ScenarioRowSources.NotInCatalog, Reason = null }
        : new ScenarioRowState { Enabled = row.Enabled, Mode = row.Mode, Required = row.Required, Options = row.Options, Source = source ?? row.Source, Reason = row.Reason };

    // Two rows say the same when they agree on whether the module is on, its mode, its required flag and its options; where they come from does not count.
    private static bool Same(ScenarioRowState left, ScenarioRowState right) =>
        left.Enabled == right.Enabled
        && string.Equals(left.Mode ?? string.Empty, right.Mode ?? string.Empty, StringComparison.Ordinal)
        && left.Required == right.Required
        && left.Options.Count == right.Options.Count
        && left.Options.All(pair => right.Options.TryGetValue(pair.Key, out var other) && SameJson(pair.Value, other));

    private static bool SameJson(JsonElement left, JsonElement right)
    {
        if (left.ValueKind != right.ValueKind)
        {
            return false;
        }

        return left.ValueKind switch
        {
            JsonValueKind.Object => left.EnumerateObject().Count() == right.EnumerateObject().Count()
                && left.EnumerateObject().All(member => right.TryGetProperty(member.Name, out var other) && SameJson(member.Value, other)),
            JsonValueKind.Array => left.GetArrayLength() == right.GetArrayLength() && left.EnumerateArray().Zip(right.EnumerateArray()).All(pair => SameJson(pair.First, pair.Second)),
            JsonValueKind.String => string.Equals(left.GetString(), right.GetString(), StringComparison.Ordinal),
            JsonValueKind.Number => left.TryGetDecimal(out var a) && right.TryGetDecimal(out var b) ? a == b : string.Equals(left.GetRawText(), right.GetRawText(), StringComparison.Ordinal),
            _ => true,
        };
    }

    private static ScenarioPlanRow PlanRow(StageProfileRow row, StageModuleDetail descriptor, ScenarioPreflightResult? preflight, ScenarioState? state)
    {
        var skipReason = !row.Enabled ? StageProfileReasons.Disabled
            : !string.Equals(descriptor.Status, ScanModuleStatuses.Available, StringComparison.Ordinal) ? ScenarioReasons.NotAvailable(descriptor.Status)
            : preflight is { Ok: false } ? ScenarioReasons.PrerequisiteUnmet
            : state is { Apply: false } ? state.Reason
            : !string.IsNullOrEmpty(row.Reason) ? row.Reason
            : null;
        return new ScenarioPlanRow
        {
            Stage = row.Stage,
            Id = row.Id,
            WillRun = skipReason is null,
            SkipReason = skipReason,
            Mode = row.Mode,
            Required = row.Required,
            Maturity = descriptor.Maturity,
            Tier = descriptor.Tier,
            Native = descriptor.Native,
            Prerequisites = Prerequisites(descriptor, preflight, row.Enabled),
            EstimatedCost = new ScenarioEstimatedCost(
                descriptor.Billing.Model,
                descriptor.Billing.Unit,
                descriptor.Billing.Notes,
                string.Equals(descriptor.Billing.Model, ScenarioBillingModels.None, StringComparison.Ordinal) ? ScenarioEstimates.None : ScenarioEstimates.MeteredAfterRun),
        };
    }

    // What a pre-flight said replaces the descriptor's list; without one an enabled module lists its prerequisites as unverified, and a module that is
    // switched off lists none.
    private static List<ScenarioPrerequisite> Prerequisites(StageModuleDetail descriptor, ScenarioPreflightResult? preflight, bool enabled)
    {
        if (preflight is not null)
        {
            return [new ScenarioPrerequisite(preflight.Id, preflight.Kind, preflight.Ok, preflight.Message, preflight.Remediation)];
        }

        return enabled
            ? [.. descriptor.Prerequisites.Select(prerequisite => new ScenarioPrerequisite(prerequisite.Id, prerequisite.Kind, null, ScenarioReasons.Unverified, null))]
            : [];
    }

    private static ScenarioPlanSummary Summary(List<ScenarioPlanRow> planRows, List<ScenarioDiffRow> diff) => new(
        planRows.Count(row => row.WillRun),
        planRows.Count(row => !row.WillRun),
        planRows.Sum(row => row.Prerequisites.Count(prerequisite => prerequisite.Ok is null)),
        diff.Count(row => string.Equals(row.Change, ScenarioChanges.NotApplied, StringComparison.Ordinal)),
        new ScenarioBillingCounts(
            planRows.Count(row => string.Equals(row.EstimatedCost.Model, ScenarioBillingModels.Episodic, StringComparison.Ordinal)),
            planRows.Count(row => string.Equals(row.EstimatedCost.Model, ScenarioBillingModels.Standing, StringComparison.Ordinal)),
            planRows.Count(row => string.Equals(row.EstimatedCost.Model, ScenarioBillingModels.None, StringComparison.Ordinal))));

    private static List<ScenarioSuggestion> Suggestions(ScenarioDefaults defaults)
    {
        var suggestions = new List<ScenarioSuggestion>();
        if (defaults.ScheduleFrequency is { } frequency)
        {
            suggestions.Add(new ScenarioSuggestion(ScenarioSuggestionPaths.ScheduleFrequency, frequency));
        }

        if (defaults.TierPreference is { } tier)
        {
            suggestions.Add(new ScenarioSuggestion(ScenarioSuggestionPaths.TierPreference, tier));
        }

        return suggestions;
    }

    // A prerequisite nobody checked is a warning, one for each, each once, in ordinal order.
    private static List<string> Warnings(List<ScenarioPlanRow> planRows) =>
    [
        .. planRows
            .SelectMany(row => row.Prerequisites.Where(prerequisite => prerequisite.Ok is null).Select(prerequisite => $"Module '{row.Id}' prerequisite '{prerequisite.Id}' is {ScenarioReasons.Unverified}; the drill-time pre-flight decides."))
            .Distinct(StringComparer.Ordinal)
            .Order(StringComparer.Ordinal),
    ];
}
