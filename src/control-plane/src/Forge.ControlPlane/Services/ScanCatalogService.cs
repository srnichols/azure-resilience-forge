using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Path = System.IO.Path;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The scan catalog, read from the descriptors that ship with the app. The folder is read once, when
/// the service is built, and a descriptor that is not valid stops the app there with the file's name, instead of failing
/// the first call that needs it. Fields a descriptor carries that the control plane does not read are ignored, so a
/// descriptor can grow without a new build of the app. Everything the service holds is immutable, so any thread may call it.
/// </summary>
public sealed class ScanCatalogService : IScanCatalogService
{
    private readonly ReadOnlyCollection<ScanModuleDetail> modules;
    private readonly ReadOnlyCollection<ScanModuleSummary> summaries;
    private readonly FrozenDictionary<string, ScanModuleDetail> byId;
    private readonly FrozenDictionary<string, ImmutableSortedDictionary<string, ScanCellDefault>> defaultsByCellType;
    private readonly FrozenDictionary<string, ScanProfileResolution> defaultProfiles;

    /// <summary>Reads the descriptors in <paramref name="directory"/>.</summary>
    /// <param name="directory">The folder of the descriptors, one <c>.json</c> file for each module.</param>
    /// <exception cref="InvalidOperationException">The folder does not exist or holds no descriptor, or a descriptor is not valid; the message names every file at fault.</exception>
    public ScanCatalogService(string directory)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        var details = ScanDescriptorReader.ReadAll(directory);

        modules = details.AsReadOnly();
        summaries = details.Select(ToSummary).ToList().AsReadOnly();
        byId = details.ToFrozenDictionary(detail => detail.Id, StringComparer.Ordinal);
        defaultsByCellType = ScanCellTypes.All.ToFrozenDictionary(
            cellType => cellType,
            cellType => ImmutableSortedDictionary.CreateRange(StringComparer.Ordinal, details.Select(detail => KeyValuePair.Create(detail.Id, detail.Defaults[cellType]))),
            StringComparer.Ordinal);

        var defaultOptions = details.ToFrozenDictionary(detail => detail.Id, detail => OptionsOf(detail.Options.Defaults), StringComparer.Ordinal);
        defaultProfiles = ScanCellTypes.All.ToFrozenDictionary(cellType => cellType, cellType => DefaultProfile(cellType, details, defaultOptions), StringComparer.Ordinal);
    }

    /// <summary>The folder the descriptors are delivered to beside the app: <c>Catalog/scan-engines</c> next to the assembly, in the build output and in the publish output.</summary>
    public static string DefaultDirectory { get; } = Path.Combine(AppContext.BaseDirectory, "Catalog", "scan-engines");

    /// <summary>Reads the descriptors that ship with the app, from <see cref="DefaultDirectory"/>.</summary>
    /// <exception cref="InvalidOperationException">The folder does not exist or holds no descriptor, or a descriptor is not valid.</exception>
    public static ScanCatalogService FromDefaultDirectory() => new(DefaultDirectory);

    /// <inheritdoc />
    public IReadOnlyList<ScanModuleDetail> Modules => modules;

    /// <inheritdoc />
    public Task<IReadOnlyList<ScanModuleSummary>> ListAsync(string? priority = null, string? moduleClass = null, string? status = null, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var wantedPriority = Filter(priority, ScanPriorities.Normalize, nameof(priority));
        var wantedClass = Filter(moduleClass, ScanModuleClasses.Normalize, nameof(moduleClass));
        var wantedStatus = Filter(status, ScanModuleStatuses.Normalize, nameof(status));
        if (wantedPriority is null && wantedClass is null && wantedStatus is null)
        {
            return Task.FromResult<IReadOnlyList<ScanModuleSummary>>(summaries);
        }

        var matching = summaries.Where(module =>
            (wantedPriority is null || string.Equals(module.Priority, wantedPriority, StringComparison.Ordinal))
            && (wantedClass is null || string.Equals(module.Class, wantedClass, StringComparison.Ordinal))
            && (wantedStatus is null || string.Equals(module.Status, wantedStatus, StringComparison.Ordinal)));
        return Task.FromResult<IReadOnlyList<ScanModuleSummary>>(matching.ToList().AsReadOnly());
    }

    /// <inheritdoc />
    public Task<ScanModuleDetail> GetAsync(string scanModuleId, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        ArgumentException.ThrowIfNullOrWhiteSpace(scanModuleId);
        return byId.TryGetValue(scanModuleId, out var detail)
            ? Task.FromResult(detail)
            : throw new NotFoundException($"Scan module '{ScanText.Safe(scanModuleId)}' not found.");
    }

    /// <inheritdoc />
    public IReadOnlyDictionary<string, ScanCellDefault> GetDefaults(string cellType) =>
        defaultsByCellType[ScanCellTypes.Normalize(cellType)];

    /// <inheritdoc />
    /// <remarks>
    /// With overrides every entry is judged by <see cref="ScanModuleValidation"/> for the CELL type, and an override that
    /// breaks a rule refuses the whole profile with one <see cref="ArgumentException"/> that carries every message, joined by
    /// <c>; </c>, so a caller can show them all and none is left for the next try.
    /// </remarks>
    /// <exception cref="ArgumentException">The CELL type is blank or isn't one of the CELL types, or the overrides break a rule.</exception>
    public ScanProfileResolution ResolveProfile(string cellType, IReadOnlyDictionary<string, JsonElement>? moduleOverrides = null)
    {
        var normalized = ScanCellTypes.Normalize(cellType);
        if (moduleOverrides is not { Count: > 0 })
        {
            return defaultProfiles[normalized];
        }

        var judged = ScanModuleValidation.Validate(modules, moduleOverrides, normalized);
        if (judged.Errors.Count > 0)
        {
            throw new ArgumentException(string.Join("; ", judged.Errors), nameof(moduleOverrides));
        }

        return new ScanProfileResolution
        {
            CellType = normalized,
            Source = ScanProfileSources.Overrides,
            Entries = defaultProfiles[normalized].Entries
                .Select(entry => judged.Resolved.TryGetValue(entry.Id, out var resolved) ? OverriddenEntry(byId[entry.Id], resolved) : entry)
                .ToList()
                .AsReadOnly(),
            PassThroughKeys = judged.PassThroughKeys,
            Warnings = judged.Warnings,
        };
    }

    private static ScanProfileEntry OverriddenEntry(ScanModuleDetail module, ScanModuleResolved resolved)
    {
        var (willRun, skipReason) = Outcome(resolved.Enabled, module);
        return new()
        {
            Id = module.Id,
            Enabled = resolved.Enabled,
            Mode = resolved.Mode,
            Required = resolved.Required,
            Options = resolved.Options,
            Source = ScanEntrySources.Override,
            WillRun = willRun,
            SkipReason = skipReason,
        };
    }

    // Whether a module will run, and if not why: it is switched on and its descriptor names an implementation script.
    // Being switched off is the first reason, so it wins when both apply. The script file and live prerequisites are checked when
    // a drill runs; profile resolution never claims that they were verified.
    private static (bool WillRun, string? SkipReason) Outcome(bool enabled, ScanModuleDetail module) =>
        !enabled ? (false, ScanSkipReasons.Disabled)
        : !module.DeclaresImplementation ? (false, ScanSkipReasons.NotImplemented)
        : (true, null);

    private static string? Filter(string? value, Func<string?, string, string> normalize, string paramName) =>
        string.IsNullOrWhiteSpace(value) ? null : normalize(value, paramName);

    private static ScanModuleSummary ToSummary(ScanModuleDetail detail) => new()
    {
        Id = detail.Id,
        DisplayName = detail.DisplayName,
        Priority = detail.Priority,
        Group = detail.Group,
        Status = detail.Status,
        Class = detail.Class,
        AppliesTo = detail.AppliesTo,
        Defaults = detail.Defaults,
        BillingModel = detail.BillingModel,
        PrerequisiteKinds = detail.PrerequisiteKinds,
    };

    private static ImmutableSortedDictionary<string, JsonElement> OptionsOf(JsonElement defaults) =>
        ImmutableSortedDictionary.CreateRange(StringComparer.Ordinal, defaults.EnumerateObject().Select(option => KeyValuePair.Create(option.Name, option.Value)));

    private static ScanProfileResolution DefaultProfile(
        string cellType,
        IReadOnlyList<ScanModuleDetail> details,
        FrozenDictionary<string, ImmutableSortedDictionary<string, JsonElement>> options) => new()
    {
        CellType = cellType,
        Source = ScanProfileSources.Defaults,
        Entries = details.Select(detail =>
        {
            var cellDefault = detail.Defaults[cellType];
            var (willRun, skipReason) = Outcome(cellDefault.Enabled, detail);
            return new ScanProfileEntry
            {
                Id = detail.Id,
                Enabled = cellDefault.Enabled,
                Mode = cellDefault.Mode,
                Required = cellDefault.Required,
                Options = options[detail.Id],
                Source = ScanEntrySources.Default,
                WillRun = willRun,
                SkipReason = skipReason,
            };
        }).ToList().AsReadOnly(),
        PassThroughKeys = ReadOnlyCollection<string>.Empty,
        Warnings = ReadOnlyCollection<string>.Empty,
    };
}

/// <summary>Reads and checks the descriptor files of a folder.</summary>
internal static class ScanDescriptorReader
{
    private static readonly JsonDocumentOptions ReadOptions = new() { CommentHandling = JsonCommentHandling.Disallow, AllowTrailingCommas = false, MaxDepth = 32 };

    private static ReadOnlySpan<byte> Utf8Bom => [0xEF, 0xBB, 0xBF];

    public static List<ScanModuleDetail> ReadAll(string directory)
    {
        if (!Directory.Exists(directory))
        {
            throw new InvalidOperationException($"The scan catalog can't be loaded: the folder '{directory}' does not exist.");
        }

        var files = Directory.EnumerateFiles(directory)
            .Where(file => file.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
            .OrderBy(file => Path.GetFileName(file), StringComparer.Ordinal)
            .ToList();
        if (files.Count == 0)
        {
            throw new InvalidOperationException($"The scan catalog can't be loaded: the folder '{directory}' holds no descriptor (*.json).");
        }

        var details = new List<ScanModuleDetail>();
        var problems = new List<string>();
        foreach (var file in files)
        {
            if (ReadOne(file, problems) is { } detail)
            {
                details.Add(detail);
            }
        }

        if (problems.Count > 0)
        {
            throw new InvalidOperationException("The scan catalog can't be loaded: " + string.Join("; ", problems) + ".");
        }

        details.Sort((left, right) => string.CompareOrdinal(left.Id, right.Id));
        return details;
    }

    private static ScanModuleDetail? ReadOne(string file, List<string> problems)
    {
        var name = Path.GetFileName(file);
        var shown = ScanText.Safe(name);
        byte[] bytes;
        try
        {
            bytes = File.ReadAllBytes(file);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            problems.Add($"Descriptor '{shown}' cannot be read");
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
            problems.Add($"Descriptor '{shown}' is not valid JSON");
            return null;
        }

        using (document)
        {
            if (document.RootElement.ValueKind != JsonValueKind.Object)
            {
                problems.Add($"Descriptor '{shown}' must be a JSON object");
                return null;
            }

            var checker = new Checker();
            var detail = checker.Read(document.RootElement);
            var failed = checker.Problems.Count > 0;
            if (failed)
            {
                problems.Add($"Descriptor '{shown}' is invalid: {string.Join(", ", checker.Problems)}");
            }

            if (checker.Id is { } id && !string.Equals(id, Path.GetFileNameWithoutExtension(name), StringComparison.Ordinal))
            {
                problems.Add($"Descriptor '{shown}' has the id '{ScanText.Safe(id)}', which must equal its file name");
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

        public ScanModuleDetail? Read(JsonElement root)
        {
            Id = Token(root, "id", "id");
            var displayName = Text(root, "displayName", "displayName");
            var priority = OneOf(root, "priority", "priority", ScanPriorities.Names, ScanPriorities.Contains);
            var group = Text(root, "group", "group");
            var status = OneOf(root, "status", "status", ScanModuleStatuses.Names, ScanModuleStatuses.Contains);
            var moduleClass = OneOf(root, "class", "class", ScanModuleClasses.Names, ScanModuleClasses.Contains);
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
            var implementationScript = ImplementationScript(root);

            if (problems.Count > 0
                || Id is null || displayName is null || priority is null || group is null || status is null || moduleClass is null
                || appliesTo is null || verdictSource is null || weight is null || prerequisites is null || defaults is null
                || options is null || billing is null || egress is null || identityRoles is null || docs is null)
            {
                return null;
            }

            return new ScanModuleDetail
            {
                Id = Id,
                DisplayName = displayName,
                Priority = priority,
                Group = group,
                Status = status,
                Class = moduleClass,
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
                ImplementationScript = implementationScript,
            };
        }

        // The optional implementation member of the schema: only its script is read, to say whether the module declares one. Missing,
        // malformed, blank, or non-string script values mean that no implementation is declared. Descriptor validation and drill
        // resolution therefore keep the same not-implemented answer without claiming an implementation ran.
        private static string? ImplementationScript(JsonElement root) =>
            root.TryGetProperty("implementation", out var implementation)
            && implementation.ValueKind == JsonValueKind.Object
            && implementation.TryGetProperty("script", out var script)
            && script.ValueKind == JsonValueKind.String
                ? script.GetString()
                : null;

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
    }
}
