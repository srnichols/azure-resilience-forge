using System.Collections.Frozen;
using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using Path = System.IO.Path;

namespace Forge.ControlPlane.Services;

/// <summary>The identifier rule that every id argument of the stage and scenario surfaces is held to: the pattern of the results reader.</summary>
internal static class StageSurfaceIds
{
    /// <summary>Returns the id when it is an identifier, and refuses it by the name of its argument otherwise.</summary>
    /// <param name="id">The id as the caller wrote it.</param>
    /// <param name="paramName">The name of the caller's argument, for the message and the exception.</param>
    /// <exception cref="ArgumentException">The id is blank or does not follow the rule.</exception>
    public static string Require(string? id, string paramName) =>
        ScanResultsQueryBuilder.IsValidId(id)
            ? id!
            : throw new ArgumentException($"{paramName} must be 1 to 128 characters: letters, digits and . _ : -, starting with a letter or digit.", paramName);
}

/// <summary>
/// Reads what one recorded run holds for the surfaces (the MCP tool and the GraphQL field), so each says the same about the same drill: an unknown
/// operation is not found, a drill that has not succeeded has no evidence to read, and a succeeded drill that the results source holds no stage results for
/// answers with what is known of it and a message, never with an error.
/// </summary>
internal static class StageSurfaceEvidence
{
    /// <summary>The run of a drill, or what is known of a succeeded drill the results source holds nothing for.</summary>
    /// <param name="drService">Knows the drills, recorded by the control plane or by the pipeline.</param>
    /// <param name="results">Holds the stage results of the recorded drills.</param>
    /// <param name="operationId">The operation id as the caller wrote it.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="operationId"/> is not an identifier.</exception>
    /// <exception cref="NotFoundException">No operation has the id.</exception>
    /// <exception cref="BusinessRuleException">The operation has not succeeded.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    public static async Task<DrRunEvidenceView> ReadAsync(IDrValidationService drService, IStageResultsService results, string operationId, CancellationToken ct)
    {
        var id = StageSurfaceIds.Require(operationId, nameof(operationId));
        var operation = await drService.GetStatusAsync(id, ct)
            ?? throw new NotFoundException($"Operation '{ScanText.Safe(id)}' not found.");
        if (operation.Status != OperationStatus.Succeeded)
        {
            throw new BusinessRuleException(
                $"Operation '{ScanText.Safe(id)}' has no run evidence: evidence exists once the operation has succeeded, and its status is {operation.Status}.");
        }

        return await results.GetRunEvidenceAsync(id, ct) is { } evidence
            ? DrRunEvidenceView.Of(evidence)
            : DrRunEvidenceView.WithoutStageResults(id, operation.CellId, results.Source);
    }
}

/// <summary>
/// The scenario templates that ship with the app, and the resolutions that need a stored manifest. The folder is read once,
/// when the service is built, and a template that breaks a rule of the schema or of the stage-module catalog stops the app there with the file's name,
/// instead of failing the first call that needs it. A manifest is read through the manifest service, which the control plane keeps its own, and is never
/// written; nothing here reaches Azure. Everything the service holds is immutable, so any thread may call it.
/// </summary>
public sealed class ScenarioService : IScenarioService
{
    private readonly ReadOnlyCollection<ScenarioSummary> summaries;
    private readonly FrozenDictionary<string, ScenarioTemplate> byId;
    private readonly FrozenSet<string> scanModuleIds;
    private readonly ScenarioResolver resolver;
    private readonly StageProfileResolver profiles;
    private readonly Func<IManifestService> manifests;

    /// <summary>Reads the templates in <paramref name="directory"/> and checks them against <paramref name="catalog"/>.</summary>
    /// <param name="directory">The folder of the templates: one <c>.json</c> file for each scenario, named by its id. A file of another kind is not read.</param>
    /// <param name="catalog">The stage-module catalog the templates are checked against.</param>
    /// <param name="resolver">Resolves a scenario against a manifest.</param>
    /// <param name="profiles">Resolves the profile of one stage.</param>
    /// <param name="manifests">Finds the manifest service when a manifest is needed (not before, so a host that never resolves against a manifest never asks for it).</param>
    /// <exception cref="InvalidOperationException">The folder does not exist or a template is not valid; the message names every file at fault.</exception>
    public ScenarioService(string directory, IStageModuleCatalogService catalog, ScenarioResolver resolver, StageProfileResolver profiles, Func<IManifestService> manifests)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        ArgumentNullException.ThrowIfNull(catalog);
        ArgumentNullException.ThrowIfNull(resolver);
        ArgumentNullException.ThrowIfNull(profiles);
        ArgumentNullException.ThrowIfNull(manifests);
        var templates = ScenarioTemplateReader.ReadAll(directory, catalog.Modules);
        templates.Sort((left, right) => string.CompareOrdinal(left.Id, right.Id));

        summaries = templates.Select(Summarize).ToList().AsReadOnly();
        byId = templates.ToFrozenDictionary(template => template.Id, StringComparer.Ordinal);
        scanModuleIds = catalog.Modules.Where(module => string.Equals(module.Stage, ScoreStages.Scan, StringComparison.Ordinal)).Select(module => module.Id).ToFrozenSet(StringComparer.Ordinal);
        this.resolver = resolver;
        this.profiles = profiles;
        this.manifests = manifests;
    }

    /// <summary>The folder the templates are delivered to beside the app: <c>Catalog/scenarios</c> next to the assembly, in the build output and in the publish output.</summary>
    public static string DefaultDirectory { get; } = Path.Combine(AppContext.BaseDirectory, "Catalog", "scenarios");

    /// <summary>Reads the templates that ship with the app, from <see cref="DefaultDirectory"/>.</summary>
    /// <param name="catalog">The stage-module catalog the templates are checked against.</param>
    /// <param name="resolver">Resolves a scenario against a manifest.</param>
    /// <param name="profiles">Resolves the profile of one stage.</param>
    /// <param name="manifests">Finds the manifest service when a manifest is needed.</param>
    /// <exception cref="InvalidOperationException">The folder does not exist or a template is not valid.</exception>
    public static ScenarioService FromDefaultDirectory(IStageModuleCatalogService catalog, ScenarioResolver resolver, StageProfileResolver profiles, Func<IManifestService> manifests) =>
        new(DefaultDirectory, catalog, resolver, profiles, manifests);

    /// <inheritdoc />
    public Task<IReadOnlyList<ScenarioSummary>> ListAsync(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult<IReadOnlyList<ScenarioSummary>>(summaries);
    }

    /// <inheritdoc />
    public Task<ScenarioTemplate> GetAsync(string scenarioId, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(Find(StageSurfaceIds.Require(scenarioId, nameof(scenarioId))));
    }

    /// <inheritdoc />
    public async Task<ScenarioResolution> ResolveAsync(string scenarioId, string cellType, string? manifestId = null, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var id = StageSurfaceIds.Require(scenarioId, nameof(scenarioId));
        var cell = ScanCellTypes.Normalize(cellType, nameof(cellType));
        var wantedManifest = string.IsNullOrWhiteSpace(manifestId) ? null : StageSurfaceIds.Require(manifestId, nameof(manifestId));
        var template = Find(id);
        var entries = wantedManifest is null ? null : await ReadEntriesAsync(wantedManifest, ct);
        return resolver.Resolve(template, cell, entries);
    }

    /// <inheritdoc />
    public async Task<IReadOnlyList<StageProfileRow>> ResolveStageProfileAsync(string cellType, string stage, string? manifestId = null, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var cell = ScanCellTypes.Normalize(cellType, nameof(cellType));
        var wanted = StageNames.Normalize(stage, nameof(stage));
        var wantedManifest = string.IsNullOrWhiteSpace(manifestId) ? null : StageSurfaceIds.Require(manifestId, nameof(manifestId));
        var entries = wantedManifest is null ? null : await ReadEntriesAsync(wantedManifest, ct);
        return string.Equals(wanted, ScoreStages.Scan, StringComparison.Ordinal)
            ? profiles.Resolve(cell, wanted, null, entries is null ? null : entries with { Modules = ScanEntries(entries.Modules) })
            : profiles.Resolve(cell, wanted, entries);
    }

    private static ScenarioSummary Summarize(ScenarioTemplate template) => new()
    {
        Id = template.Id,
        Title = template.Title,
        Purpose = template.Purpose,
        AppliesTo = template.AppliesTo,
        Stages = [.. template.Entries.Select(entry => entry.Stage).Distinct(StringComparer.Ordinal)],
        ModuleCount = template.Entries.Count,
    };

    private ScenarioTemplate Find(string id) =>
        byId.TryGetValue(id, out var template) ? template : throw new NotFoundException($"Scenario '{ScanText.Safe(id)}' not found.");

    // The entries of a stored manifest: the three places that hold them, read from its YAML the way the scan profile reads spec.modules.
    private async Task<StageEntries?> ReadEntriesAsync(string manifestId, CancellationToken ct)
    {
        var manifest = await manifests().GetByIdAsync(manifestId, ct)
            ?? throw new NotFoundException($"Manifest '{ScanText.Safe(manifestId)}' not found.");
        var section = ScanModuleYaml.ExtractStageEntries(manifest.YamlContent);
        return section.Error is null ? section.Entries : throw new ArgumentException(section.Error, nameof(manifestId));
    }

    // spec.modules holds the entries of every stage; the scan profile is the entries of the scan modules among them, as the PowerShell resolver reads it.
    private Dictionary<string, JsonElement> ScanEntries(IReadOnlyDictionary<string, JsonElement> modules) =>
        modules.Where(pair => scanModuleIds.Contains(pair.Key)).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
}

/// <summary>
/// Reads and checks the scenario templates of a folder: the rules of <c>scenario-template.schema.json</c> (a closed, bounded shape), then the rules of
/// the scenario validator against the stage-module catalog (a module that the catalog places in another stage, a preview module that is required, a module
/// in two stages and more than 60 entries in all). A module that the catalog has no descriptor for is allowed: it is planned, and a resolution says so.
/// </summary>
internal static partial class ScenarioTemplateReader
{
    private const int MaxText = 256;
    private const int MaxPurpose = 1024;
    private const int MinLink = 13;
    private const int MaxLink = 500;
    private const int MaxDocs = 20;
    private const int MaxCellTypes = 5;
    private const int MaxOptions = 32;
    private const int MaxStageEntries = 30;
    private const int MaxEntries = 60;

    private static readonly JsonDocumentOptions ReadOptions = new() { CommentHandling = JsonCommentHandling.Disallow, AllowTrailingCommas = false, MaxDepth = 32 };

    private static ReadOnlySpan<byte> Utf8Bom => [0xEF, 0xBB, 0xBF];

    // A scenario id: a lowercase letter, then lowercase letters, digits and hyphens, 2 to 63 characters. \z and not $: a trailing line feed must not pass.
    [GeneratedRegex(@"^[a-z][a-z0-9-]{1,62}\z", RegexOptions.CultureInvariant)]
    private static partial Regex ScenarioIdPattern();

    // A text has no control character and no separator at either end.
    [GeneratedRegex(@"^[^\p{C}\p{Z}](?:[^\p{C}]*[^\p{C}\p{Z}])?\z", RegexOptions.CultureInvariant)]
    private static partial Regex TextPattern();

    [GeneratedRegex(@"^https://[^\s]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex LinkPattern();

    /// <summary>Every template of the folder, checked, in no particular order.</summary>
    /// <param name="directory">The folder of the templates.</param>
    /// <param name="modules">The stage-module catalog the templates are checked against.</param>
    /// <exception cref="InvalidOperationException">The folder does not exist or a template is not valid; the message names every file at fault.</exception>
    public static List<ScenarioTemplate> ReadAll(string directory, IReadOnlyList<StageModuleDetail> modules)
    {
        if (!Directory.Exists(directory))
        {
            throw new InvalidOperationException($"The scenario catalog can't be loaded: the folder '{directory}' does not exist.");
        }

        var descriptors = modules.ToDictionary(module => module.Id, StringComparer.Ordinal);
        var templates = new List<ScenarioTemplate>();
        var problems = new List<string>();
        var files = Directory.EnumerateFiles(directory)
            .Where(file => file.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
            .OrderBy(file => Path.GetFileName(file), StringComparer.Ordinal);
        foreach (var file in files)
        {
            if (ReadOne(file, descriptors, problems) is { } template)
            {
                templates.Add(template);
            }
        }

        return problems.Count > 0
            ? throw new InvalidOperationException("The scenario catalog can't be loaded: " + string.Join("; ", problems) + ".")
            : templates;
    }

    private static ScenarioTemplate? ReadOne(string file, Dictionary<string, StageModuleDetail> descriptors, List<string> problems)
    {
        var name = ScanText.Safe(Path.GetFileName(file));
        byte[] bytes;
        try
        {
            bytes = File.ReadAllBytes(file);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            problems.Add($"Scenario '{name}' cannot be read");
            return null;
        }

        var content = bytes.AsMemory();
        if (content.Span.StartsWith(Utf8Bom))
        {
            content = content[Utf8Bom.Length..];
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(content, ReadOptions);
        }
        catch (JsonException)
        {
            problems.Add($"Scenario '{name}' is not valid JSON");
            return null;
        }

        using (document)
        {
            if (document.RootElement.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"Scenario '{name}' must be a JSON object");
                return null;
            }

            var checker = new Checker(descriptors);
            var template = checker.Read(document.RootElement);
            var failed = checker.Problems.Count > 0;
            if (failed)
            {
                problems.Add($"Scenario '{name}' is invalid: {string.Join(", ", checker.Problems)}");
            }

            if (checker.Id is { } id && !string.Equals(id, Path.GetFileNameWithoutExtension(file), StringComparison.Ordinal))
            {
                problems.Add($"Scenario '{name}' has the id '{ScanText.Safe(id)}', which must equal its file name");
                failed = true;
            }

            return failed ? null : template;
        }
    }

    /// <summary>Reads one template, noting every problem with it by its path instead of stopping at the first.</summary>
    private sealed class Checker(Dictionary<string, StageModuleDetail> descriptors)
    {
        private const string AppliesToRule = "appliesTo must list 1 to 5 distinct CELL types";
        private const string DocsRule = "docs must be an array of at most 20 distinct links";

        private static readonly FrozenSet<string> RootKeys = new[] { "id", "title", "purpose", "appliesTo", "stages", "defaults", "docs" }.ToFrozenSet(StringComparer.Ordinal);
        private static readonly FrozenSet<string> EntryKeys = new[] { "enabled", "mode", "required", "options" }.ToFrozenSet(StringComparer.Ordinal);
        private static readonly FrozenSet<string> ModulesKey = new[] { "modules" }.ToFrozenSet(StringComparer.Ordinal);
        private static readonly FrozenSet<string> DefaultsKeys = new[] { "schedule", "restore" }.ToFrozenSet(StringComparer.Ordinal);
        private static readonly FrozenSet<string> FrequencyKey = new[] { "frequency" }.ToFrozenSet(StringComparer.Ordinal);
        private static readonly FrozenSet<string> RecoveryPointKey = new[] { "recoveryPoint" }.ToFrozenSet(StringComparer.Ordinal);
        private static readonly FrozenSet<string> TierKey = new[] { "tierPreference" }.ToFrozenSet(StringComparer.Ordinal);

        private readonly List<string> problems = [];

        public List<string> Problems => problems;

        public string? Id { get; private set; }

        public ScenarioTemplate? Read(JsonElement root)
        {
            ClosedMembers(root, string.Empty, RootKeys);
            Id = ReadId(root);
            var title = ReadText(root, "title", MaxText);
            var purpose = ReadText(root, "purpose", MaxPurpose);
            var appliesTo = ReadAppliesTo(root);
            var entries = ReadStages(root);
            var defaults = ReadDefaults(root);
            var docs = ReadDocs(root);
            if (problems.Count > 0 || Id is null || title is null || purpose is null || appliesTo is null || entries is null || defaults is null || docs is null)
            {
                return null;
            }

            return new ScenarioTemplate { Id = Id, Title = title, Purpose = purpose, AppliesTo = appliesTo, Entries = entries, Defaults = defaults, Docs = docs };
        }

        private static string At(string path, string name) => path.Length == 0 ? name : $"{path}.{name}";

        // A member that the shape does not name is refused: every object of a template is closed.
        private void ClosedMembers(JsonElement element, string path, FrozenSet<string> allowed)
        {
            foreach (var name in element.EnumerateObject().Select(member => member.Name).Order(StringComparer.Ordinal).Where(name => !allowed.Contains(name)))
            {
                problems.Add(path.Length == 0 ? $"unknown member '{ScanText.Safe(name)}'" : $"{path}: unknown member '{ScanText.Safe(name)}'");
            }
        }

        private bool Member(JsonElement parent, string name, string path, out JsonElement value)
        {
            if (parent.TryGetProperty(name, out value))
            {
                return true;
            }

            problems.Add($"{At(path, name)} is required");
            return false;
        }

        // The member is an object; false (with a problem noted) when it is another kind of value.
        private bool ObjectMember(JsonElement parent, string name, string path, string rule, out JsonElement value)
        {
            if (!Member(parent, name, path, out value))
            {
                return false;
            }

            if (value.ValueKind == JsonValueKind.Object)
            {
                return true;
            }

            problems.Add($"{At(path, name)} {rule}");
            return false;
        }

        private string? ReadId(JsonElement root)
        {
            if (!Member(root, "id", string.Empty, out var id))
            {
                return null;
            }

            if (id.ValueKind == JsonValueKind.String && ScenarioIdPattern().IsMatch(id.GetString()!))
            {
                return id.GetString();
            }

            problems.Add("id must be 2 to 63 characters: a lowercase letter, then lowercase letters, digits and hyphens");
            return null;
        }

        private string? ReadText(JsonElement root, string name, int maxLength)
        {
            if (!Member(root, name, string.Empty, out var element))
            {
                return null;
            }

            if (element.ValueKind == JsonValueKind.String && element.GetString() is { } text && IsText(text, maxLength))
            {
                return text;
            }

            problems.Add($"{name} must be text of 1 to {maxLength} characters with no control character and no space at either end");
            return null;
        }

        private static bool IsText(string text, int maxLength)
        {
            var length = text.EnumerateRunes().Count();
            return length >= 1 && length <= maxLength && TextPattern().IsMatch(text);
        }

        private List<string>? ReadAppliesTo(JsonElement root)
        {
            if (!Member(root, "appliesTo", string.Empty, out var list))
            {
                return null;
            }

            if (list.ValueKind != JsonValueKind.Array || list.GetArrayLength() is < 1 or > MaxCellTypes)
            {
                problems.Add(AppliesToRule);
                return null;
            }

            var types = new List<string>();
            var index = 0;
            foreach (var item in list.EnumerateArray())
            {
                var value = item.ValueKind == JsonValueKind.String ? item.GetString() : null;
                if (value is not null && ScanCellTypes.Contains(value))
                {
                    types.Add(value);
                }
                else
                {
                    problems.Add($"appliesTo[{index}] '{ScanText.Safe(value ?? item.GetRawText())}' is not a CELL type. Valid values: {ScanCellTypes.Names}");
                }

                index++;
            }

            if (types.Distinct(StringComparer.Ordinal).Count() != types.Count)
            {
                problems.Add(AppliesToRule);
            }

            return types.Count == index ? types : null;
        }

        private List<ScenarioEntry>? ReadStages(JsonElement root)
        {
            if (!ObjectMember(root, "stages", string.Empty, "must be an object", out var stages))
            {
                return null;
            }

            var count = stages.EnumerateObject().Count();
            if (count is < 1 or > 8)
            {
                problems.Add("stages must have 1 to 8 stages");
                return null;
            }

            var entries = new List<ScenarioEntry>();
            var before = problems.Count;
            foreach (var stage in stages.EnumerateObject().OrderBy(stage => stage.Name, StringComparer.Ordinal))
            {
                if (!StageNames.Contains(stage.Name))
                {
                    problems.Add($"unknown stage '{ScanText.Safe(stage.Name)}'. Valid values: {StageNames.Names}");
                    continue;
                }

                ReadStage(stage.Value, stage.Name, entries);
            }

            entries.Sort((left, right) => StageNames.OrderOf(left.Stage) != StageNames.OrderOf(right.Stage)
                ? StageNames.OrderOf(left.Stage).CompareTo(StageNames.OrderOf(right.Stage))
                : string.CompareOrdinal(left.Id, right.Id));
            CheckTotals(entries);
            return problems.Count == before ? entries : null;
        }

        private void ReadStage(JsonElement value, string stage, List<ScenarioEntry> entries)
        {
            var path = At("stages", stage);
            if (value.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"{path} must be an object with the member 'modules'");
                return;
            }

            ClosedMembers(value, path, ModulesKey);
            if (!ObjectMember(value, "modules", path, "must be an object of module entries", out var modules))
            {
                return;
            }

            var seen = new HashSet<string>(StringComparer.Ordinal);
            var count = 0;
            foreach (var module in modules.EnumerateObject())
            {
                count++;
                if (!seen.Add(module.Name))
                {
                    problems.Add($"{At(path, "modules")} repeats the module '{ScanText.Safe(module.Name)}'");
                    continue;
                }

                if (!ScanTokens.Pattern().IsMatch(module.Name))
                {
                    problems.Add($"{At(path, "modules")}: '{ScanText.Safe(module.Name)}' is not a module id");
                    continue;
                }

                if (ReadEntry(module.Value, At(At(path, "modules"), module.Name)))
                {
                    entries.Add(new ScenarioEntry(stage, module.Name, module.Value.Clone()));
                }
            }

            if (count > MaxStageEntries)
            {
                problems.Add($"stage '{stage}' has {count} module entries, more than {MaxStageEntries}");
            }
        }

        // A scenario entry: enabled, and optionally mode, required and options; required: true is a gate.
        private bool ReadEntry(JsonElement entry, string path)
        {
            if (entry.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"{path} must be an object");
                return false;
            }

            var before = problems.Count;
            ClosedMembers(entry, path, EntryKeys);
            if (Member(entry, "enabled", path, out var enabled) && enabled.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
            {
                problems.Add($"{path}.enabled must be true or false");
            }

            var gate = false;
            var namesMode = entry.TryGetProperty("mode", out var mode);
            if (namesMode)
            {
                gate = mode.ValueKind == JsonValueKind.String && string.Equals(mode.GetString(), ScanModes.Gate, StringComparison.Ordinal);
                if (!gate && !(mode.ValueKind == JsonValueKind.String && ScanModes.Contains(mode.GetString())))
                {
                    problems.Add($"{path}.mode must be '{ScanModes.Gate}' or '{ScanModes.Advisory}'");
                }
            }

            if (entry.TryGetProperty("required", out var required))
            {
                if (required.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                {
                    problems.Add($"{path}.required must be true or false");
                }
                else if (required.GetBoolean() && !gate)
                {
                    problems.Add($"{path}: required:true needs mode '{ScanModes.Gate}'");
                }
            }

            if (entry.TryGetProperty("options", out var options) && (options.ValueKind != JsonValueKind.Object || options.EnumerateObject().Count() > MaxOptions))
            {
                problems.Add($"{path}.options must be an object of at most {MaxOptions} options");
            }

            return problems.Count == before;
        }

        // The rules that span entries: the total, a module in two stages, and the catalog's say about each module it knows.
        private void CheckTotals(List<ScenarioEntry> entries)
        {
            if (entries.Count > MaxEntries)
            {
                problems.Add($"the scenario has {entries.Count} module entries, more than {MaxEntries} in all");
            }

            foreach (var repeated in entries.GroupBy(entry => entry.Id, StringComparer.Ordinal).Where(group => group.Count() > 1).Select(group => group.Key).Order(StringComparer.Ordinal))
            {
                problems.Add($"module '{repeated}' appears in more than one stage");
            }

            foreach (var entry in entries.Where(candidate => descriptors.ContainsKey(candidate.Id)))
            {
                var descriptor = descriptors[entry.Id];
                if (!string.Equals(descriptor.Stage, entry.Stage, StringComparison.Ordinal))
                {
                    problems.Add($"module '{entry.Id}' belongs to the stage '{descriptor.Stage}', not '{entry.Stage}'");
                }

                if (string.Equals(descriptor.Maturity, StageMaturities.Preview, StringComparison.Ordinal)
                    && entry.Entry.TryGetProperty("required", out var required) && required.ValueKind == JsonValueKind.True)
                {
                    problems.Add($"module '{entry.Id}' is a preview module and cannot be required");
                }
            }
        }

        private ScenarioDefaults? ReadDefaults(JsonElement root)
        {
            if (!ObjectMember(root, "defaults", string.Empty, "must be an object", out var defaults))
            {
                return null;
            }

            var before = problems.Count;
            ClosedMembers(defaults, "defaults", DefaultsKeys);
            string? frequency = null;
            string? tier = null;
            if (defaults.TryGetProperty("schedule", out var schedule))
            {
                frequency = ReadChoice(schedule, "defaults.schedule", FrequencyKey, "frequency", ScenarioFrequencies.Contains, ScenarioFrequencies.Names);
            }

            if (defaults.TryGetProperty("restore", out var restore) && ReadSection(restore, "defaults.restore", RecoveryPointKey, "recoveryPoint") is { } recoveryPoint)
            {
                tier = ReadChoice(recoveryPoint, "defaults.restore.recoveryPoint", TierKey, "tierPreference", ScenarioTierPreferences.Contains, ScenarioTierPreferences.Names);
            }

            return problems.Count == before ? new ScenarioDefaults(frequency, tier) : null;
        }

        // A closed object whose one member is itself an object: the object under that member, or null (with a problem noted).
        private JsonElement? ReadSection(JsonElement section, string path, FrozenSet<string> allowed, string name)
        {
            if (section.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"{path} must be an object");
                return null;
            }

            ClosedMembers(section, path, allowed);
            return ObjectMember(section, name, path, "must be an object", out var inner) ? inner : null;
        }

        // A closed object whose one required member is one of a closed set of texts: that text, or null (with a problem noted).
        private string? ReadChoice(JsonElement section, string path, FrozenSet<string> allowed, string name, Func<string?, bool> contains, string names)
        {
            if (section.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"{path} must be an object");
                return null;
            }

            ClosedMembers(section, path, allowed);
            if (!Member(section, name, path, out var element))
            {
                return null;
            }

            if (element.ValueKind == JsonValueKind.String && contains(element.GetString()))
            {
                return element.GetString();
            }

            problems.Add($"{At(path, name)} must be one of: {names}");
            return null;
        }

        private List<string>? ReadDocs(JsonElement root)
        {
            if (!Member(root, "docs", string.Empty, out var list))
            {
                return null;
            }

            if (list.ValueKind != JsonValueKind.Array || list.GetArrayLength() > MaxDocs)
            {
                problems.Add(DocsRule);
                return null;
            }

            var links = new List<string>();
            var index = 0;
            foreach (var item in list.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String && item.GetString() is { Length: >= MinLink and <= MaxLink } link && LinkPattern().IsMatch(link))
                {
                    links.Add(link);
                }
                else
                {
                    problems.Add($"docs[{index}] must be an https link of {MinLink} to {MaxLink} characters with no space");
                }

                index++;
            }

            if (links.Distinct(StringComparer.Ordinal).Count() != links.Count)
            {
                problems.Add(DocsRule);
            }

            return links.Count == index ? links : null;
        }
    }
}
