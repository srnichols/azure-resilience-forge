using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Path = System.IO.Path;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The stage-module catalog, read from the descriptors that ship with the app and from the scan catalog.
/// The folder is read once, when the service is built, and a descriptor that is not valid stops the app there with the file's name, instead of failing
/// the first call that needs it. A scan module is a module of stage scan: it gets the four members that the PowerShell catalog adds to a scan
/// descriptor (the stage, the maturity <c>ga</c> when its status is available and <c>planned</c> otherwise, the tier of its priority, and native)
/// and no other change. Fields a descriptor carries that the control plane does not read are ignored, so a descriptor can grow without a new build of
/// the app. Everything the service holds is immutable, so any thread may call it.
/// </summary>
public sealed class StageModuleCatalogService : IStageModuleCatalogService
{
    private readonly ReadOnlyCollection<StageModuleDetail> modules;
    private readonly ReadOnlyCollection<StageModuleSummary> summaries;
    private readonly FrozenDictionary<string, StageModuleDetail> byId;

    /// <summary>Reads the descriptors in <paramref name="directory"/> and adds the modules of <paramref name="scanCatalog"/>.</summary>
    /// <param name="directory">The folder of the descriptors: one folder for each stage but scan, each with one <c>.json</c> file for each module. A file beside the folders is not read.</param>
    /// <param name="scanCatalog">The scan catalog, whose modules are the modules of stage scan.</param>
    /// <exception cref="ArgumentNullException"><paramref name="scanCatalog"/> is <see langword="null"/>.</exception>
    /// <exception cref="InvalidOperationException">The folder does not exist or holds no descriptor, or a descriptor is not valid; the message names every file at fault.</exception>
    public StageModuleCatalogService(string directory, IScanCatalogService scanCatalog)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        ArgumentNullException.ThrowIfNull(scanCatalog);
        var details = StageDescriptorReader.ReadAll(directory, scanCatalog.Modules.Select(module => module.Id));
        details.AddRange(scanCatalog.Modules.Select(FromScan));
        details.Sort((left, right) => string.CompareOrdinal(left.Id, right.Id));

        modules = details.AsReadOnly();
        summaries = details.Select(ToSummary).ToList().AsReadOnly();
        byId = details.ToFrozenDictionary(detail => detail.Id, StringComparer.Ordinal);
    }

    /// <summary>The folder the descriptors are delivered to beside the app: <c>Catalog/stage-modules</c> next to the assembly, in the build output and in the publish output.</summary>
    public static string DefaultDirectory { get; } = Path.Combine(AppContext.BaseDirectory, "Catalog", "stage-modules");

    /// <summary>Reads the descriptors that ship with the app, from <see cref="DefaultDirectory"/>.</summary>
    /// <param name="scanCatalog">The scan catalog, whose modules are the modules of stage scan.</param>
    /// <exception cref="InvalidOperationException">The folder does not exist or holds no descriptor, or a descriptor is not valid.</exception>
    public static StageModuleCatalogService FromDefaultDirectory(IScanCatalogService scanCatalog) => new(DefaultDirectory, scanCatalog);

    /// <inheritdoc />
    public IReadOnlyList<StageModuleDetail> Modules => modules;

    /// <inheritdoc />
    public Task<IReadOnlyList<StageModuleSummary>> ListAsync(string? stage = null, string? maturity = null, string? tier = null, string? status = null, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var wantedStage = Filter(stage, StageNames.Normalize, nameof(stage));
        var wantedMaturity = Filter(maturity, StageMaturities.Normalize, nameof(maturity));
        var wantedTier = Filter(tier, StageTiers.Normalize, nameof(tier));
        var wantedStatus = Filter(status, ScanModuleStatuses.Normalize, nameof(status));
        if (wantedStage is null && wantedMaturity is null && wantedTier is null && wantedStatus is null)
        {
            return Task.FromResult<IReadOnlyList<StageModuleSummary>>(summaries);
        }

        var matching = summaries.Where(module =>
            (wantedStage is null || string.Equals(module.Stage, wantedStage, StringComparison.Ordinal))
            && (wantedMaturity is null || string.Equals(module.Maturity, wantedMaturity, StringComparison.Ordinal))
            && (wantedTier is null || string.Equals(module.Tier, wantedTier, StringComparison.Ordinal))
            && (wantedStatus is null || string.Equals(module.Status, wantedStatus, StringComparison.Ordinal)));
        return Task.FromResult<IReadOnlyList<StageModuleSummary>>(matching.ToList().AsReadOnly());
    }

    /// <inheritdoc />
    public Task<StageModuleDetail> GetAsync(string moduleId, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        ArgumentException.ThrowIfNullOrWhiteSpace(moduleId);
        return byId.TryGetValue(moduleId, out var detail)
            ? Task.FromResult(detail)
            : throw new NotFoundException($"Stage module '{ScanText.Safe(moduleId)}' not found.");
    }

    private static string? Filter(string? value, Func<string?, string, string> normalize, string paramName) =>
        string.IsNullOrWhiteSpace(value) ? null : normalize(value, paramName);

    private static StageModuleSummary ToSummary(StageModuleDetail detail) => new()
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
    };

    // The four members that the PowerShell catalog adds to a scan descriptor: stage scan, maturity (ga when the status is available, else planned),
    // tier (the priority) and native; everything else of the scan module is shown as the scan catalog holds it.
    private static StageModuleDetail FromScan(ScanModuleDetail scan) => new()
    {
        Id = scan.Id,
        DisplayName = scan.DisplayName,
        Stage = ScoreStages.Scan,
        Class = scan.Class,
        Maturity = string.Equals(scan.Status, ScanModuleStatuses.Available, StringComparison.Ordinal) ? StageMaturities.Ga : StageMaturities.Planned,
        Tier = scan.Priority,
        Group = scan.Group,
        Status = scan.Status,
        Native = true,
        AppliesTo = scan.AppliesTo,
        Defaults = scan.Defaults,
        BillingModel = scan.BillingModel,
        PrerequisiteKinds = scan.PrerequisiteKinds,
        VerdictSource = scan.VerdictSource,
        Weight = scan.Weight,
        Billing = scan.Billing,
        Options = scan.Options,
        Prerequisites = scan.Prerequisites,
        Egress = scan.Egress,
        IdentityRoles = scan.IdentityRoles,
        Docs = scan.Docs,
    };
}

/// <summary>Reads and checks the descriptor files of the stage folders of a catalog.</summary>
internal static class StageDescriptorReader
{
    private static readonly JsonDocumentOptions ReadOptions = new() { CommentHandling = JsonCommentHandling.Disallow, AllowTrailingCommas = false, MaxDepth = 32 };

    // The folders of the catalog: scan is not one of them, because the scan modules live in the scan catalog.
    private static readonly FrozenSet<string> StageFolders = ScoreStages.All.Where(stage => !string.Equals(stage, ScoreStages.Scan, StringComparison.Ordinal)).ToFrozenSet(StringComparer.Ordinal);

    private static ReadOnlySpan<byte> Utf8Bom => [0xEF, 0xBB, 0xBF];

    /// <summary>Every descriptor of the stage folders under <paramref name="directory"/>, checked, in no particular order.</summary>
    /// <param name="directory">The catalog folder.</param>
    /// <param name="scanIds">The ids of the scan modules, which no stage descriptor may repeat.</param>
    /// <exception cref="InvalidOperationException">The folder does not exist, a folder names no stage or holds no descriptor, or a descriptor is not valid.</exception>
    public static List<StageModuleDetail> ReadAll(string directory, IEnumerable<string> scanIds)
    {
        if (!Directory.Exists(directory))
        {
            throw new InvalidOperationException($"The stage-module catalog can't be loaded: the folder '{directory}' does not exist.");
        }

        var reading = new Reading(scanIds.ToDictionary(id => id, id => $"scan-engines/{id}.json", StringComparer.Ordinal));
        var folders = Directory.EnumerateDirectories(directory).Select(folder => Path.GetFileName(folder)).OrderBy(folder => folder, StringComparer.Ordinal).ToList();
        foreach (var folder in folders)
        {
            if (!StageFolders.Contains(folder))
            {
                reading.Problems.Add($"Unknown stage folder '{ScanText.Safe(folder)}' in stage-modules");
                continue;
            }

            ReadFolder(Path.Combine(directory, folder), folder, reading);
        }

        if (reading.Problems.Count > 0)
        {
            throw new InvalidOperationException("The stage-module catalog can't be loaded: " + string.Join("; ", reading.Problems) + ".");
        }

        return reading.Details.Count == 0
            ? throw new InvalidOperationException($"The stage-module catalog can't be loaded: the folder '{directory}' holds no stage folder with a descriptor.")
            : reading.Details;
    }

    // What a read of the catalog has found so far: the descriptors, the ids taken (each with the file that holds it) and the problems.
    private sealed class Reading(Dictionary<string, string> seen)
    {
        public List<StageModuleDetail> Details { get; } = [];

        public List<string> Problems { get; } = [];

        public Dictionary<string, string> Seen { get; } = seen;
    }

    private static void ReadFolder(string path, string folder, Reading reading)
    {
        var files = Directory.EnumerateFiles(path)
            .Where(file => file.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
            .OrderBy(file => Path.GetFileName(file), StringComparer.Ordinal)
            .ToList();
        if (files.Count == 0)
        {
            reading.Problems.Add($"Stage folder '{ScanText.Safe(folder)}' holds no descriptor (*.json)");
            return;
        }

        foreach (var file in files)
        {
            var name = ScanText.Safe($"{folder}/{Path.GetFileName(file)}");
            if (ReadOne(file, name, folder, reading.Problems) is not { } detail)
            {
                continue;
            }

            if (reading.Seen.TryGetValue(detail.Id, out var first))
            {
                reading.Problems.Add($"Descriptor '{name}' repeats the id '{detail.Id}' of '{first}'");
                continue;
            }

            reading.Seen.Add(detail.Id, name);
            reading.Details.Add(detail);
        }
    }

    private static StageModuleDetail? ReadOne(string file, string name, string folder, List<string> problems)
    {
        byte[] bytes;
        try
        {
            bytes = File.ReadAllBytes(file);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            problems.Add($"Descriptor '{name}' cannot be read");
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
            problems.Add($"Descriptor '{name}' is not valid JSON");
            return null;
        }

        using (document)
        {
            if (document.RootElement.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"Descriptor '{name}' must be a JSON object");
                return null;
            }

            var checker = new Checker();
            var detail = checker.Read(document.RootElement);
            var failed = checker.Problems.Count > 0;
            if (failed)
            {
                problems.Add($"Descriptor '{name}' is invalid: {string.Join(", ", checker.Problems)}");
            }

            if (checker.Id is { } id && !string.Equals(id, Path.GetFileNameWithoutExtension(file), StringComparison.Ordinal))
            {
                problems.Add($"Descriptor '{name}' has the id '{ScanText.Safe(id)}', which must equal its file name");
                failed = true;
            }

            if (checker.Stage is { } stage && !string.Equals(stage, folder, StringComparison.Ordinal))
            {
                problems.Add($"Descriptor '{name}' has the stage '{ScanText.Safe(stage)}', which must equal its folder");
                failed = true;
            }

            return failed ? null : detail;
        }
    }

    /// <summary>Reads one descriptor, noting every problem with it by its path instead of stopping at the first.</summary>
    private sealed class Checker
    {
        private readonly List<string> problems = [];

        public List<string> Problems => problems;

        public string? Id { get; private set; }

        public string? Stage { get; private set; }

        public StageModuleDetail? Read(JsonElement root)
        {
            Id = Token(root, "id", "id");
            var displayName = Text(root, "displayName", "displayName");
            var tier = OneOf(root, "tier", "tier", StageTiers.Names, StageTiers.Contains);
            var group = Text(root, "group", "group");
            var status = OneOf(root, "status", "status", ScanModuleStatuses.Names, ScanModuleStatuses.Contains);
            Stage = OneOf(root, "stage", "stage", StageNames.Names, StageNames.Contains);
            var moduleClass = Token(root, "class", "class");
            var maturity = OneOf(root, "maturity", "maturity", StageMaturities.Names, StageMaturities.Contains);
            var native = Flag(root, "native", "native");
            var appliesTo = Strings(root, "appliesTo");
            var verdictSource = Text(root, "verdictSource", "verdictSource");
            var weight = Weight(root, "weight");
            var prerequisites = Prerequisites(root, "prerequisites");
            var defaults = CellDefaults(root);
            var options = Options(root);
            var billing = Billing(root);
            var egress = Strings(root, "egress");
            var identityRoles = IdentityRoles(root, "identityRoles");
            var docs = Strings(root, "docs");
            var replaces = Optional(root, "replaces", TextOf);
            var parity = Optional(root, "parity", StringItems);
            var reasons = Optional(root, "reasons", StringItems);
            var licence = Licence(root);

            if (problems.Count > 0
                || Id is null || displayName is null || tier is null || group is null || status is null || Stage is null || moduleClass is null
                || maturity is null || native is null || appliesTo is null || verdictSource is null || weight is null || prerequisites is null
                || defaults is null || options is null || billing is null || egress is null || identityRoles is null || docs is null)
            {
                return null;
            }

            return new StageModuleDetail
            {
                Id = Id,
                DisplayName = displayName,
                Stage = Stage,
                Class = moduleClass,
                Maturity = maturity,
                Tier = tier,
                Group = group,
                Status = status,
                Native = native.Value,
                AppliesTo = appliesTo,
                Defaults = defaults,
                BillingModel = billing.Model,
                PrerequisiteKinds = prerequisites.Select(prerequisite => prerequisite.Kind).Distinct(StringComparer.Ordinal).ToList().AsReadOnly(),
                VerdictSource = verdictSource,
                Weight = weight.Value,
                Billing = billing,
                Options = options,
                Prerequisites = prerequisites,
                Egress = egress,
                IdentityRoles = identityRoles,
                Docs = docs,
                Replaces = replaces?.Item,
                Parity = parity?.Item ?? ReadOnlyCollection<string>.Empty,
                Reasons = reasons?.Item ?? ReadOnlyCollection<string>.Empty,
                Licence = licence,
            };
        }

        private static string Join(string parent, string name) => parent.Length == 0 ? name : $"{parent}.{name}";

        private bool TryGet(JsonElement parent, string name, string path, out JsonElement value)
        {
            if (parent.TryGetProperty(name, out value))
            {
                return true;
            }

            problems.Add($"{path} is missing");
            return false;
        }

        private string? Text(JsonElement parent, string name, string path)
        {
            if (!TryGet(parent, name, path, out var value))
            {
                return null;
            }

            return TextOf(value, path);
        }

        private string? TextOf(JsonElement value, string path)
        {
            if (value.ValueKind == JsonValueKind.String && value.GetString() is { Length: > 0 } text)
            {
                return text;
            }

            problems.Add($"{path} must be a non-empty string");
            return null;
        }

        private string? Token(JsonElement parent, string name, string path)
        {
            var text = Text(parent, name, path);
            if (text is not null && !ScanTokens.Pattern().IsMatch(text))
            {
                problems.Add($"{path} must be a lower-case token");
                return null;
            }

            return text;
        }

        private string? OneOf(JsonElement parent, string name, string path, string names, Func<string?, bool> contains)
        {
            if (!TryGet(parent, name, path, out var value))
            {
                return null;
            }

            if (value.ValueKind == JsonValueKind.String && value.GetString() is { } text && contains(text))
            {
                return text;
            }

            problems.Add($"{path} must be one of: {names}");
            return null;
        }

        private bool? Flag(JsonElement parent, string name, string path)
        {
            if (!TryGet(parent, name, path, out var value))
            {
                return null;
            }

            if (value.ValueKind is JsonValueKind.True or JsonValueKind.False)
            {
                return value.GetBoolean();
            }

            problems.Add($"{path} must be a boolean");
            return null;
        }

        private double? Weight(JsonElement parent, string name)
        {
            if (!TryGet(parent, name, name, out var value))
            {
                return null;
            }

            if (value.ValueKind != JsonValueKind.Number || !value.TryGetDouble(out var weight))
            {
                problems.Add($"{name} must be a number");
                return null;
            }

            if (weight < 0)
            {
                problems.Add($"{name} must be a number of at least 0");
                return null;
            }

            return weight;
        }

        private ReadOnlyCollection<string>? Strings(JsonElement parent, string name) =>
            TryGet(parent, name, name, out var array) ? StringItems(array, name) : null;

        private ReadOnlyCollection<string>? StringItems(JsonElement array, string path)
        {
            if (array.ValueKind != JsonValueKind.Array)
            {
                problems.Add($"{path} must be an array");
                return null;
            }

            var items = new List<string>();
            var valid = true;
            var index = 0;
            foreach (var item in array.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String)
                {
                    items.Add(item.GetString()!);
                }
                else
                {
                    problems.Add($"{path}[{index}] must be a string");
                    valid = false;
                }

                index++;
            }

            return valid ? items.AsReadOnly() : null;
        }

        // A member that a descriptor may leave out: absent reads as nothing, and one that is there must satisfy its rule. The box tells "absent" from "present
        // but wrong", whose problem the rule has already noted.
        private Box<T>? Optional<T>(JsonElement parent, string name, Func<JsonElement, string, T?> read)
            where T : class
        {
            if (!parent.TryGetProperty(name, out var value))
            {
                return null;
            }

            var before = problems.Count;
            var item = read(value, name);
            return problems.Count == before ? new Box<T>(item) : null;
        }

        private JsonElement? Object(JsonElement parent, string name, string path)
        {
            if (!TryGet(parent, name, path, out var value))
            {
                return null;
            }

            if (value.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"{path} must be an object");
                return null;
            }

            return value.Clone();
        }

        private ReadOnlyCollection<ScanPrerequisite>? Prerequisites(JsonElement parent, string name)
        {
            if (!TryGet(parent, name, name, out var array))
            {
                return null;
            }

            if (array.ValueKind != JsonValueKind.Array)
            {
                problems.Add($"{name} must be an array");
                return null;
            }

            var before = problems.Count;
            var items = new List<ScanPrerequisite>();
            var index = 0;
            foreach (var element in array.EnumerateArray())
            {
                var path = $"{name}[{index++}]";
                if (element.ValueKind != JsonValueKind.Object)
                {
                    problems.Add($"{path} must be an object");
                    continue;
                }

                var id = Token(element, "id", Join(path, "id"));
                var kind = Text(element, "kind", Join(path, "kind"));
                var description = Text(element, "description", Join(path, "description"));
                var values = element.TryGetProperty("values", out var valuesElement) ? StringItems(valuesElement, Join(path, "values")) : null;
                if (id is not null && kind is not null && description is not null)
                {
                    items.Add(new ScanPrerequisite(id, kind, description, values));
                }
            }

            return problems.Count == before ? items.AsReadOnly() : null;
        }

        private ReadOnlyCollection<ScanIdentityRole>? IdentityRoles(JsonElement parent, string name)
        {
            if (!TryGet(parent, name, name, out var array))
            {
                return null;
            }

            if (array.ValueKind != JsonValueKind.Array)
            {
                problems.Add($"{name} must be an array");
                return null;
            }

            var before = problems.Count;
            var items = new List<ScanIdentityRole>();
            var index = 0;
            foreach (var element in array.EnumerateArray())
            {
                var path = $"{name}[{index++}]";
                if (element.ValueKind != JsonValueKind.Object)
                {
                    problems.Add($"{path} must be an object");
                    continue;
                }

                var kind = Text(element, "kind", Join(path, "kind"));
                var roleName = Text(element, "name", Join(path, "name"));
                var scope = Text(element, "scope", Join(path, "scope"));
                var reason = Text(element, "reason", Join(path, "reason"));
                var actions = element.TryGetProperty("actions", out var actionsElement) ? StringItems(actionsElement, Join(path, "actions")) : null;
                if (kind is not null && roleName is not null && scope is not null && reason is not null)
                {
                    items.Add(new ScanIdentityRole(kind, roleName, scope, actions, reason));
                }
            }

            return problems.Count == before ? items.AsReadOnly() : null;
        }

        private ImmutableSortedDictionary<string, ScanCellDefault>? CellDefaults(JsonElement root)
        {
            if (!TryGet(root, "defaults", "defaults", out var defaults))
            {
                return null;
            }

            if (defaults.ValueKind != JsonValueKind.Object)
            {
                problems.Add("defaults must be an object");
                return null;
            }

            if (!TryGet(defaults, "byCellType", "defaults.byCellType", out var byCellType))
            {
                return null;
            }

            if (byCellType.ValueKind != JsonValueKind.Object)
            {
                problems.Add("defaults.byCellType must be an object");
                return null;
            }

            var before = problems.Count;
            var map = ImmutableSortedDictionary.CreateBuilder<string, ScanCellDefault>(StringComparer.Ordinal);
            foreach (var cellType in ScanCellTypes.All)
            {
                var path = $"defaults.byCellType.{cellType}";
                if (!TryGet(byCellType, cellType, path, out var entry))
                {
                    continue;
                }

                if (entry.ValueKind != JsonValueKind.Object)
                {
                    problems.Add($"{path} must be an object");
                    continue;
                }

                var enabled = Flag(entry, "enabled", Join(path, "enabled"));
                var mode = OneOf(entry, "mode", Join(path, "mode"), ScanModes.Names, ScanModes.Contains);
                var required = Flag(entry, "required", Join(path, "required"));
                if (enabled is not null && mode is not null && required is not null)
                {
                    map[cellType] = new ScanCellDefault(enabled.Value, mode, required.Value);
                }
            }

            return problems.Count == before ? map.ToImmutable() : null;
        }

        private ScanModuleOptions? Options(JsonElement root)
        {
            if (!TryGet(root, "options", "options", out var options))
            {
                return null;
            }

            if (options.ValueKind != JsonValueKind.Object)
            {
                problems.Add("options must be an object");
                return null;
            }

            var before = problems.Count;
            var defaults = Object(options, "defaults", "options.defaults");
            var schema = Object(options, "schema", "options.schema");
            return problems.Count == before && defaults is { } defaultValues && schema is { } schemaValue
                ? new ScanModuleOptions(defaultValues, schemaValue)
                : null;
        }

        private ScanBilling? Billing(JsonElement root)
        {
            if (!TryGet(root, "billing", "billing", out var billing))
            {
                return null;
            }

            if (billing.ValueKind != JsonValueKind.Object)
            {
                problems.Add("billing must be an object");
                return null;
            }

            var model = Text(billing, "model", "billing.model");
            var unit = Text(billing, "unit", "billing.unit");
            var notes = Text(billing, "notes", "billing.notes");
            return model is not null && unit is not null && notes is not null ? new ScanBilling(model, unit, notes) : null;
        }

        // The licence of an open-source module; a descriptor of any other module has none.
        private StageModuleLicence? Licence(JsonElement root)
        {
            if (!root.TryGetProperty("licence", out var licence))
            {
                return null;
            }

            if (licence.ValueKind != JsonValueKind.Object)
            {
                problems.Add("licence must be an object");
                return null;
            }

            var spdx = Text(licence, "spdx", "licence.spdx");
            var licenceClass = OneOf(licence, "class", "licence.class", StageLicenceClasses.Names, StageLicenceClasses.Contains);
            var invocation = Text(licence, "invocation", "licence.invocation");
            return spdx is not null && licenceClass is not null && invocation is not null ? new StageModuleLicence(spdx, licenceClass, invocation) : null;
        }

        private sealed record Box<T>(T? Item)
            where T : class;
    }
}
