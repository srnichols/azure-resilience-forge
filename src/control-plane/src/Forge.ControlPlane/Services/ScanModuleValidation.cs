using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Text.Json;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>An entry of <c>spec.modules</c> that passed, resolved for one CELL type.</summary>
/// <param name="Enabled">Whether the module is switched on.</param>
/// <param name="Mode">Its mode: the entry's, or the descriptor's default for the CELL type.</param>
/// <param name="Required">Whether incomplete coverage fails the stage.</param>
/// <param name="Options">Its options: the descriptor's defaults with the entry's options applied (only the defaults when the entry is switched off).</param>
internal sealed record ScanModuleResolved(bool Enabled, string Mode, bool Required, IReadOnlyDictionary<string, JsonElement> Options);

/// <summary>What <see cref="ScanModuleValidation"/> found in a <c>spec.modules</c> mapping.</summary>
/// <param name="Errors">The refusals, in the order of the rules: the keys in ordinal order, and for each entry its shape first. At most <see cref="ScanModuleValidation.MaxErrors"/> are listed; when there are more, a last entry says how many were left out.</param>
/// <param name="Warnings">A hint for each pass-through key within two edits of a scan module id, in the order of the keys. At most <see cref="ScanModuleValidation.MaxErrors"/> are listed; when there are more, a last entry says how many were left out.</param>
/// <param name="PassThroughKeys">The keys that are not scan entries, in ordinal order: all of them, since they are data and not a message.</param>
/// <param name="Resolved">The entries that passed, by module id; empty when no CELL type was given.</param>
internal sealed record ScanModuleValidationResult(
    IReadOnlyList<string> Errors,
    IReadOnlyList<string> Warnings,
    IReadOnlyList<string> PassThroughKeys,
    IReadOnlyDictionary<string, ScanModuleResolved> Resolved);

/// <summary>
/// The rules for the scan entries of a manifest's <c>spec.modules</c>, with the exact messages the PowerShell
/// resolver (<c>Resolve-ScanProfile</c>) gives for the same rule; <c>ScanProfileParityTests</c> keeps the two equal. A key is a scan
/// entry when it is a module of the catalog, or when its value is an object that carries <c>mode</c>, <c>required</c> or <c>options</c>: such
/// a key that is not in the catalog is refused, and any other key passes through untouched, with a warning when it is within two
/// edits of a module id (a probable typo). An entry is judged in two steps: its shape (unknown keys, <c>enabled</c>, <c>mode</c>, <c>required</c>,
/// <c>options</c>), and only if the shape is right the rules (a class that is advisory only never takes the gate mode or
/// <c>required</c>; <c>required:true</c> needs the gate mode; the options against the descriptor's schema). <c>enabled:false</c>
/// ignores the rules.
/// <para>
/// The rules that need the mode or the required flag a descriptor supplies when the entry is silent are judged only when a CELL
/// type is given: a manifest belongs to none, so for it only what the entry says itself counts.
/// </para>
/// <para>
/// The one difference from the PowerShell resolver is the size of the answer: this one lists at most <see cref="MaxErrors"/> problems and as many
/// hints, each list ending with a sentence that says how many more were left out, and the resolver lists them all.
/// </para>
/// </summary>
internal static class ScanModuleValidation
{
    /// <summary>The most refusals, and the most hints, that <see cref="Validate"/> lists, so that the answer to a manifest of any size stays small (public contract).</summary>
    public const int MaxErrors = 20;

    private const string EnabledKey = "enabled";
    private const string ModeKey = "mode";
    private const string RequiredKey = "required";
    private const string OptionsKey = "options";

    private static readonly FrozenSet<string> EntryKeys = new[] { EnabledKey, ModeKey, RequiredKey, OptionsKey }.ToFrozenSet(StringComparer.Ordinal);

    /// <summary>Judges the <c>spec.modules</c> mapping of a manifest against the catalog.</summary>
    /// <param name="catalog">The scan modules, in id order.</param>
    /// <param name="modules">The mapping, by key.</param>
    /// <param name="cellType">The CELL type to resolve for, or <see langword="null"/> to judge the manifest alone.</param>
    public static ScanModuleValidationResult Validate(IReadOnlyList<ScanModuleDetail> catalog, IReadOnlyDictionary<string, JsonElement> modules, string? cellType)
    {
        var byId = catalog.ToDictionary(module => module.Id, StringComparer.Ordinal);
        var ids = catalog.Select(module => module.Id).ToList();
        var known = string.Join(", ", ids);
        var errors = new List<string>();
        var warnings = new List<string>();
        var passThrough = new List<string>();
        var resolved = new SortedDictionary<string, ScanModuleResolved>(StringComparer.Ordinal);

        foreach (var key in modules.Keys.Order(StringComparer.Ordinal))
        {
            var value = modules[key];
            if (byId.TryGetValue(key, out var module))
            {
                if (ResolveEntry(module, value, cellType, errors) is { } entry)
                {
                    resolved[key] = entry;
                }
            }
            else if (LooksLikeScanEntry(value))
            {
                errors.Add($"Unknown scan module '{ScanText.Safe(key)}'. Known: {known}");
            }
            else
            {
                passThrough.Add(key);
                if (TypoHint(key, ids) is { } hint)
                {
                    warnings.Add($"Module key '{ScanText.Safe(key)}' is not a scan module and passes through unchanged; did you mean '{hint}'?");
                }
            }
        }

        return new ScanModuleValidationResult(Bounded(errors, "problem").AsReadOnly(), Bounded(warnings, "hint").AsReadOnly(), passThrough.AsReadOnly(), resolved.ToImmutableSortedDictionary(StringComparer.Ordinal));
    }

    // The first MaxErrors messages in their own order, then one sentence with the number of the others: no raw text, so it is as short as it looks.
    private static List<string> Bounded(List<string> messages, string noun)
    {
        if (messages.Count <= MaxErrors)
        {
            return messages;
        }

        var left = messages.Count - MaxErrors;
        var listed = messages.GetRange(0, MaxErrors);
        listed.Add(left == 1 ? $"And 1 more {noun} is not listed." : FormattableString.Invariant($"And {left:N0} more {noun}s are not listed."));
        return listed;
    }

    /// <summary>The refusals for the scan entries of a manifest's YAML: none when it has no <c>spec.modules</c> mapping.</summary>
    /// <param name="catalog">The scan modules, in id order.</param>
    /// <param name="yaml">The manifest's YAML.</param>
    public static IReadOnlyList<string> ValidateManifest(IReadOnlyList<ScanModuleDetail> catalog, string? yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);
        if (section.Error is not null)
        {
            return [section.Error];
        }

        return section.Modules is null ? [] : Validate(catalog, section.Modules, cellType: null).Errors;
    }

    private static bool LooksLikeScanEntry(JsonElement value) =>
        value.ValueKind == JsonValueKind.Object
        && (value.TryGetProperty(ModeKey, out _) || value.TryGetProperty(RequiredKey, out _) || value.TryGetProperty(OptionsKey, out _));

    private static ScanModuleResolved? ResolveEntry(ScanModuleDetail module, JsonElement entry, string? cellType, List<string> errors)
    {
        var id = module.Id;
        if (entry.ValueKind != JsonValueKind.Object)
        {
            errors.Add($"Module '{id}': entry must be an object");
            return null;
        }

        // The shape first: a bad shape is reported on its own, and the rules are not applied to it.
        var before = errors.Count;
        foreach (var name in entry.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal))
        {
            if (!EntryKeys.Contains(name))
            {
                errors.Add($"Module '{id}': unknown key '{ScanText.Safe(name)}'");
            }
        }

        // A property that is missing leaves enabledValue undefined, which is no boolean either.
        _ = entry.TryGetProperty(EnabledKey, out var enabledValue);
        if (enabledValue.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
        {
            errors.Add($"Module '{id}': enabled must be true or false");
        }

        var hasMode = entry.TryGetProperty(ModeKey, out var modeValue);
        if (hasMode && (modeValue.ValueKind != JsonValueKind.String || !ScanModes.Contains(modeValue.GetString())))
        {
            errors.Add($"Module '{id}': mode must be '{ScanModes.Gate}' or '{ScanModes.Advisory}'");
        }

        var hasRequired = entry.TryGetProperty(RequiredKey, out var requiredValue);
        if (hasRequired && requiredValue.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
        {
            errors.Add($"Module '{id}': required must be true or false");
        }

        var hasOptions = entry.TryGetProperty(OptionsKey, out var optionsValue);
        if (hasOptions && optionsValue.ValueKind != JsonValueKind.Object)
        {
            errors.Add($"Module '{id}': options must be an object");
        }

        if (errors.Count > before)
        {
            return null;
        }

        var enabled = enabledValue.GetBoolean();
        var cell = cellType is null ? null : module.Defaults[cellType];
        var explicitMode = hasMode ? modeValue.GetString() : null;
        bool? explicitRequired = hasRequired ? requiredValue.GetBoolean() : null;

        // enabled:false ignores the rest of the entry, so the default mode and required flag stay: a module that is off but
        // required by default is still visible to the gate as one that was recommended and is not covered.
        IReadOnlyDictionary<string, JsonElement> options;
        string? mode = cell?.Mode;
        bool? required = cell?.Required;
        if (enabled)
        {
            mode = explicitMode ?? mode;
            required = explicitRequired ?? required;
            var refused = false;
            if (ScanModuleClasses.IsAdvisoryOnly(module.Class))
            {
                if (explicitMode == ScanModes.Gate)
                {
                    errors.Add($"Module '{id}': class {module.Class} is advisory only: mode '{ScanModes.Gate}' is not allowed");
                    refused = true;
                }

                if (explicitRequired == true)
                {
                    errors.Add($"Module '{id}': class {module.Class} is advisory only: required:true is not allowed");
                    refused = true;
                }
            }

            if (!refused && required == true && mode is not null && mode != ScanModes.Gate)
            {
                errors.Add($"Module '{id}': required:true needs mode '{ScanModes.Gate}'");
            }

            var check = ScanOptionValidator.Check(module.Options.Schema, module.Options.Defaults, hasOptions ? optionsValue : null);
            errors.AddRange(check.Problems.Select(problem => Describe(id, problem)));
            options = check.Options;
        }
        else
        {
            options = DefaultOptions(module);
        }

        return errors.Count > before || cell is null ? null : new ScanModuleResolved(enabled, mode!, required!.Value, options);
    }

    private static string Describe(string id, ScanOptionProblem problem) => problem.Kind switch
    {
        ScanOptionProblemKind.Unknown => $"Module '{id}': unknown option '{ScanText.Safe(problem.Name)}'",
        ScanOptionProblemKind.Invalid => $"Module '{id}': option '{ScanText.Safe(problem.Name)}' is invalid: {problem.Rule}",
        _ => $"Module '{id}': option '{ScanText.Safe(problem.Name)}' is required",
    };

    private static ImmutableSortedDictionary<string, JsonElement> DefaultOptions(ScanModuleDetail module) =>
        module.Options.Defaults.ValueKind == JsonValueKind.Object
            ? module.Options.Defaults.EnumerateObject().ToImmutableSortedDictionary(option => option.Name, option => option.Value, StringComparer.Ordinal)
            : ImmutableSortedDictionary<string, JsonElement>.Empty.WithComparers(StringComparer.Ordinal);

    // The most edits that still make a key a probable typo of a scan id.
    private const int MaxTypoDistance = 2;

    // The widest id that is compared on the stack: the ids of the catalog are tokens of a few dozen characters.
    private const int StackLimit = 256;

    // The scan id within two edits of the key, the closest first; a tie keeps the first id in order. An id is compared only as far as it can still
    // be the closest one, so a key that is nowhere near an id costs a comparison of lengths, and the manifest of the most keys that the size limit
    // allows costs tens of milliseconds and not hundreds.
    private static string? TypoHint(string name, IReadOnlyList<string> ids)
    {
        string? best = null;
        var bestDistance = MaxTypoDistance + 1;
        foreach (var candidate in ids)
        {
            var distance = EditDistance(name, candidate, bestDistance - 1);
            if (distance < bestDistance)
            {
                best = candidate;
                bestDistance = distance;
            }
        }

        return best;
    }

    // The edit distance of the two strings when it is at most the limit, and limit + 1 when it is more. Strings whose lengths differ by more than the
    // limit are further apart than that, and the table is left as soon as every cell of a row is beyond it (no cell of a later row can be lower).
    private static int EditDistance(string left, string right, int limit)
    {
        if (Math.Abs(left.Length - right.Length) > limit)
        {
            return limit + 1;
        }

        var width = right.Length + 1;
        Span<int> previous = width <= StackLimit ? stackalloc int[width] : new int[width];
        Span<int> current = width <= StackLimit ? stackalloc int[width] : new int[width];
        for (var column = 0; column <= right.Length; column++)
        {
            previous[column] = column;
        }

        for (var row = 1; row <= left.Length; row++)
        {
            current[0] = row;
            var lowest = row;
            for (var column = 1; column <= right.Length; column++)
            {
                var cost = left[row - 1] == right[column - 1] ? 0 : 1;
                var cell = Math.Min(Math.Min(current[column - 1] + 1, previous[column] + 1), previous[column - 1] + cost);
                current[column] = cell;
                lowest = Math.Min(lowest, cell);
            }

            if (lowest > limit)
            {
                return limit + 1;
            }

            var swap = previous;
            previous = current;
            current = swap;
        }

        return Math.Min(previous[right.Length], limit + 1);
    }
}
