using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Text.Json;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Resolves the profile of one stage for a CELL type: one row for each module of the stage, from the default of its descriptor, the manifest and a
/// profile file. It is the C# counterpart of the PowerShell <c>Resolve-StageProfile</c>, with the same precedence, the
/// same sources and reasons and the same messages, so a golden file that was exported from the PowerShell resolver is also the answer of
/// this one. The highest layer that names a module decides its whole entry: the profile file over the manifest over the default of the descriptor for
/// the CELL type, and an entry is never merged with the entry of a lower layer, so a row has one source. For stage scan the rows are the ones of the
/// scan catalog's profile (the manifest is not read for it, as the Scan station reads the profile file alone). It reads nothing but its arguments and
/// the two catalogs, and reaches nothing outside them.
/// </summary>
/// <remarks>
/// One difference from the PowerShell resolver: it writes no warning for a key that is within two edits of a module id. A caller of this class has no
/// stream to write one to, and the warning changes no row.
/// </remarks>
public sealed class StageProfileResolver
{
    private static readonly (string Place, string Stage, Func<StageEntries, IReadOnlyDictionary<string, JsonElement>> Entries)[] Sections =
    [
        ("spec.modules", string.Empty, entries => entries.Modules),
        ($"spec.validation.{ScoreStages.Integrity}", ScoreStages.Integrity, entries => entries.Integrity),
        ($"spec.validation.{ScoreStages.Functional}", ScoreStages.Functional, entries => entries.Functional),
    ];

    private static readonly string[] EntryKeys = ["enabled", "mode", "required", "options"];
    private static readonly string[] EntryShapeKeys = ["mode", "required", "options"];

    private readonly IStageModuleCatalogService catalog;
    private readonly IScanCatalogService scanCatalog;

    /// <summary>Creates the resolver over the two catalogs.</summary>
    /// <param name="catalog">The stage-module catalog, which also holds the scan modules.</param>
    /// <param name="scanCatalog">The scan catalog, which resolves the profile of stage scan.</param>
    public StageProfileResolver(IStageModuleCatalogService catalog, IScanCatalogService scanCatalog)
    {
        ArgumentNullException.ThrowIfNull(catalog);
        ArgumentNullException.ThrowIfNull(scanCatalog);
        this.catalog = catalog;
        this.scanCatalog = scanCatalog;
    }

    /// <summary>Resolves the rows of one stage, ordered by module id in ordinal order; a stage with no module gives no row.</summary>
    /// <param name="cellType">The CELL type (<see cref="ScanCellTypes"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="stage">The stage (<see cref="StageNames"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="manifest">The entries of the manifest (<see cref="StageEntries.FromDocument"/> or the manifest YAML), or <see langword="null"/> for none. Not read for stage scan.</param>
    /// <param name="profile">The entries of a profile file, or <see langword="null"/> for none. For stage scan it is the scan profile.</param>
    /// <exception cref="ArgumentException">
    /// The CELL type or the stage is blank or unknown, or a document or an entry breaks a rule. The message lists every problem, joined by <c>; </c>:
    /// the problems of the documents first, then those of each entry in id order.
    /// </exception>
    public IReadOnlyList<StageProfileRow> Resolve(string cellType, string stage, StageEntries? manifest = null, StageEntries? profile = null)
    {
        var cell = ScanCellTypes.Normalize(cellType, nameof(cellType));
        var wanted = StageNames.Normalize(stage, nameof(stage));
        return string.Equals(wanted, ScoreStages.Scan, StringComparison.Ordinal)
            ? ResolveScan(cell, profile)
            : ResolveStage(cell, wanted, [(manifest, StageProfileSources.Manifest), (profile, StageProfileSources.Profile)]);
    }

    private ReadOnlyCollection<StageProfileRow> ResolveScan(string cell, StageEntries? profile)
    {
        if (profile is { Problems.Count: > 0 })
        {
            throw new ArgumentException(string.Join("; ", profile.Problems));
        }

        var resolution = scanCatalog.ResolveProfile(cell, profile is { Modules.Count: > 0 } ? profile.Modules : null);
        var modules = scanCatalog.Modules.ToDictionary(module => module.Id, StringComparer.Ordinal);
        return resolution.Entries.Select(entry => new StageProfileRow
        {
            Id = entry.Id,
            Stage = ScoreStages.Scan,
            Enabled = entry.Enabled,
            Mode = entry.Mode,
            Required = entry.Required,
            Options = entry.Options,
            Source = string.Equals(entry.Source, ScanEntrySources.Override, StringComparison.Ordinal) ? StageProfileSources.Profile : StageProfileSources.Default,
            Reason = entry.Enabled ? null : StageProfileReasons.Disabled,
            Class = modules[entry.Id].Class,
            Recommended = modules[entry.Id].Defaults[cell].Enabled,
            Weight = modules[entry.Id].Weight,
        }).ToList().AsReadOnly();
    }

    // The documents in the order of their layers: the manifest, then the profile file, which wins for a module that both name.
    private ReadOnlyCollection<StageProfileRow> ResolveStage(string cell, string stage, (StageEntries? Document, string Source)[] layers)
    {
        var problems = new List<string>();
        var selection = new Selection(stage, catalog.Modules.ToDictionary(module => module.Id, StringComparer.Ordinal), problems);
        foreach (var (document, source) in layers)
        {
            if (document is not null)
            {
                selection.Add(document, source);
            }
        }

        var rows = new List<StageProfileRow>();
        foreach (var module in catalog.Modules.Where(candidate => string.Equals(candidate.Stage, stage, StringComparison.Ordinal)))
        {
            if (!selection.Chosen.TryGetValue(module.Id, out var chosen))
            {
                var defaults = module.Defaults[cell];
                rows.Add(Row(module, cell, new ResolvedEntry(defaults.Enabled, defaults.Mode, defaults.Required, DefaultOptions(module)), StageProfileSources.Default));
            }
            else if (ResolveEntry(module, cell, chosen.Entry, problems) is { } resolved)
            {
                rows.Add(Row(module, cell, resolved, chosen.Source));
            }
        }

        return problems.Count > 0 ? throw new ArgumentException(string.Join("; ", problems)) : rows.AsReadOnly();
    }

    // An entry holds mode, required or options: that is what tells a module entry from other content of spec.modules.
    private static bool LooksLikeEntry(JsonElement value) =>
        value.ValueKind == JsonValueKind.Object && EntryShapeKeys.Any(key => value.TryGetProperty(key, out _));

    private static StageProfileRow Row(StageModuleDetail module, string cell, ResolvedEntry resolved, string source) => new()
    {
        Id = module.Id,
        Stage = module.Stage,
        Enabled = resolved.Enabled,
        Mode = resolved.Mode,
        Required = resolved.Required,
        Options = resolved.Options,
        Source = source,
        Reason = !resolved.Enabled ? StageProfileReasons.Disabled
            : string.Equals(module.Maturity, StageMaturities.Planned, StringComparison.Ordinal) ? StageProfileReasons.MaturityPlanned
            : null,
        Class = module.Class,
        Recommended = module.Defaults[cell].Enabled,
        Weight = module.Weight,
    };

    private static ImmutableSortedDictionary<string, JsonElement> DefaultOptions(StageModuleDetail module) =>
        ImmutableSortedDictionary.CreateRange(StringComparer.Ordinal, module.Options.Defaults.EnumerateObject().Select(option => KeyValuePair.Create(option.Name, option.Value)));

    private sealed record ResolvedEntry(bool Enabled, string Mode, bool Required, IReadOnlyDictionary<string, JsonElement> Options);

    // What an enabled entry says about its mode and its required flag, and whether it said so at all (a default is not an entry's word).
    private readonly record struct EntryChoice(string Mode, bool Required, bool NamesMode, bool NamesRequired);

    // Judges the entry of one module (the shape first, then the rules) and returns what the entry resolves to, or null when it added a problem.
    // enabled:false ignores the rest of the entry, so the default mode and required flag stay: a module that is off but required by default is still
    // visible to the gate as one that was recommended and is not covered.
    private static ResolvedEntry? ResolveEntry(StageModuleDetail module, string cell, JsonElement entry, List<string> problems)
    {
        var id = module.Id;
        if (entry.ValueKind != JsonValueKind.Object)
        {
            problems.Add($"Module '{id}': entry must be an object");
            return null;
        }

        var before = problems.Count;
        foreach (var name in entry.EnumerateObject().Select(member => member.Name).Order(StringComparer.Ordinal))
        {
            if (!EntryKeys.Contains(name, StringComparer.Ordinal))
            {
                problems.Add($"Module '{id}': unknown key '{ScanText.Safe(name)}'");
            }
        }

        if (!entry.TryGetProperty("enabled", out var enabledElement) || enabledElement.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
        {
            problems.Add($"Module '{id}': enabled must be true or false");
        }

        var namesMode = entry.TryGetProperty("mode", out var modeElement);
        if (namesMode && (modeElement.ValueKind != JsonValueKind.String || !ScanModes.Contains(modeElement.GetString())))
        {
            problems.Add($"Module '{id}': mode must be '{ScanModes.Gate}' or '{ScanModes.Advisory}'");
        }

        var namesRequired = entry.TryGetProperty("required", out var requiredElement);
        if (namesRequired && requiredElement.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
        {
            problems.Add($"Module '{id}': required must be true or false");
        }

        var hasOptions = entry.TryGetProperty("options", out var optionsElement);
        if (hasOptions && optionsElement.ValueKind != JsonValueKind.Object)
        {
            problems.Add($"Module '{id}': options must be an object");
        }

        if (problems.Count > before)
        {
            return null;
        }

        var enabled = enabledElement.GetBoolean();
        var defaults = module.Defaults[cell];
        var choice = new EntryChoice(defaults.Mode, defaults.Required, namesMode, namesRequired);
        IReadOnlyDictionary<string, JsonElement> options = DefaultOptions(module);
        if (enabled)
        {
            choice = choice with
            {
                Mode = namesMode ? modeElement.GetString()! : choice.Mode,
                Required = namesRequired ? requiredElement.GetBoolean() : choice.Required,
            };
            var refused = RefuseByClassOrMaturity(module, choice, problems);
            if (!refused && choice.Required && !string.Equals(choice.Mode, ScanModes.Gate, StringComparison.Ordinal))
            {
                problems.Add($"Module '{id}': required:true needs mode '{ScanModes.Gate}'");
            }

            options = MergeOptions(module, hasOptions ? optionsElement : null, problems);
        }

        return problems.Count > before ? null : new ResolvedEntry(enabled, choice.Mode, choice.Required, options);
    }

    // A module of an advisory-only class is never a gate and never required; and a preview module cannot be required.
    private static bool RefuseByClassOrMaturity(StageModuleDetail module, EntryChoice choice, List<string> problems)
    {
        var refused = false;
        if (ScanModuleClasses.IsAdvisoryOnly(module.Class))
        {
            if (choice.NamesMode && string.Equals(choice.Mode, ScanModes.Gate, StringComparison.Ordinal))
            {
                problems.Add($"Module '{module.Id}': class {module.Class} is advisory only: mode '{ScanModes.Gate}' is not allowed");
                refused = true;
            }

            if (choice.NamesRequired && choice.Required)
            {
                problems.Add($"Module '{module.Id}': class {module.Class} is advisory only: required:true is not allowed");
                refused = true;
            }
        }

        if (choice.NamesRequired && choice.Required && string.Equals(module.Maturity, StageMaturities.Preview, StringComparison.Ordinal))
        {
            problems.Add($"Module '{module.Id}': a preview module cannot be required");
            refused = true;
        }

        return refused;
    }

    // The options of an entry are merged over the defaults of the descriptor and checked against its schema (the subset of ScanOptionValidator). A
    // timeoutMinutes that the schema did not refuse must still be a whole number of minutes from 1 to 1440, and that message comes after
    // the options that were refused and before the options that nobody set.
    private static IReadOnlyDictionary<string, JsonElement> MergeOptions(StageModuleDetail module, JsonElement? overrides, List<string> problems)
    {
        var id = module.Id;
        var check = ScanOptionValidator.Check(module.Options.Schema, module.Options.Defaults, overrides);
        var timeoutRejected = false;
        var timeoutJudged = false;
        foreach (var problem in check.Problems)
        {
            if (problem.Kind == ScanOptionProblemKind.Required && !timeoutJudged)
            {
                JudgeTimeout();
            }

            var name = ScanText.Safe(problem.Name);
            switch (problem.Kind)
            {
                case ScanOptionProblemKind.Unknown:
                    problems.Add($"Module '{id}': unknown option '{name}'");
                    break;
                case ScanOptionProblemKind.Invalid:
                    problems.Add($"Module '{id}': option '{name}' is invalid: {problem.Rule}");
                    timeoutRejected |= string.Equals(problem.Name, TimeoutOption, StringComparison.Ordinal);
                    break;
                default:
                    problems.Add($"Module '{id}': option '{name}' is required");
                    break;
            }
        }

        JudgeTimeout();
        return check.Options;

        void JudgeTimeout()
        {
            if (timeoutJudged)
            {
                return;
            }

            timeoutJudged = true;
            if (!timeoutRejected && overrides is { ValueKind: JsonValueKind.Object } given && given.TryGetProperty(TimeoutOption, out var timeout) && !IsWholeMinutes(timeout))
            {
                problems.Add($"Module '{id}': {TimeoutOption} must be a whole number from 1 to 1440");
            }
        }
    }

    private const string TimeoutOption = "timeoutMinutes";

    // A whole number of minutes from 1 to 1440; a boolean, text and null are not numbers here.
    private static bool IsWholeMinutes(JsonElement value) =>
        value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var minutes) && minutes is >= 1 and <= 1440 && minutes == Math.Floor(minutes);

    // The entries that the documents hold for one stage, by module id, with the layer each came from. What is wrong with a document goes to the
    // problems: the problems it carries itself, a module that belongs to another stage under spec.validation, a module in two places, and a key that
    // has the shape of an entry and names no module (any other key passes through).
    private sealed class Selection(string stage, Dictionary<string, StageModuleDetail> byId, List<string> problems)
    {
        private readonly string known = string.Join(", ", byId.Keys.Order(StringComparer.Ordinal));

        public Dictionary<string, (JsonElement Entry, string Source)> Chosen { get; } = new(StringComparer.Ordinal);

        public void Add(StageEntries document, string source)
        {
            problems.AddRange(document.Problems);
            var placeOf = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var (place, sectionStage, entries) in Sections)
            {
                if (sectionStage.Length > 0 && !string.Equals(sectionStage, stage, StringComparison.Ordinal))
                {
                    continue;
                }

                foreach (var (key, value) in entries(document).OrderBy(pair => pair.Key, StringComparer.Ordinal))
                {
                    AddEntry(key, value, (place, sectionStage), placeOf, source);
                }
            }
        }

        private void AddEntry(string key, JsonElement value, (string Place, string Stage) section, Dictionary<string, string> placeOf, string source)
        {
            if (!byId.TryGetValue(key, out var module))
            {
                if (LooksLikeEntry(value))
                {
                    problems.Add($"Unknown stage module '{ScanText.Safe(key)}'. Known: {known}");
                }
            }
            else if (section.Stage.Length > 0 && !string.Equals(module.Stage, section.Stage, StringComparison.Ordinal))
            {
                problems.Add($"Module '{key}' belongs to the stage '{module.Stage}', not to '{section.Stage}'");
            }
            else if (string.Equals(module.Stage, stage, StringComparison.Ordinal))
            {
                if (placeOf.TryGetValue(key, out var first))
                {
                    problems.Add($"Module '{key}' is set in two places: {first} and {section.Place}");
                }
                else
                {
                    placeOf[key] = section.Place;
                    Chosen[key] = (value, source);
                }
            }
        }
    }
}
