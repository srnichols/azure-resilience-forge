using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using YamlDotNet.RepresentationModel;

namespace Forge.ControlPlane.Services;

/// <summary>Builds the copy-only manifest snippet for a resolved scenario template.</summary>
public static class ScenarioSnippet
{
    /// <summary>Whether the resolution has a row that can be copied into a manifest.</summary>
    /// <param name="resolution">The resolved scenario.</param>
    public static bool HasChanges(ScenarioResolution resolution)
    {
        ArgumentNullException.ThrowIfNull(resolution);
        return resolution.Diff.Any(IsCopyable);
    }

    /// <summary>
    /// Builds a manifest snippet containing the scenario reference and every added, changed or disabled row. Conflict and not-applied rows are
    /// excluded. Integrity and functional entries use <c>spec.validation</c>; every other stage uses <c>spec.modules</c>.
    /// </summary>
    /// <param name="resolution">The resolved scenario.</param>
    public static string Build(ScenarioResolution resolution)
    {
        ArgumentNullException.ThrowIfNull(resolution);

        var spec = new YamlMappingNode
        {
            { "scenario", new YamlMappingNode { { "id", new YamlScalarNode(resolution.Scenario.Id) } } },
        };
        var copyable = resolution.Diff
            .Where(IsCopyable)
            .OrderBy(row => StageNames.OrderOf(row.Stage))
            .ThenBy(row => row.Module, StringComparer.Ordinal)
            .ToList();

        var modules = copyable.Where(row => row.Stage != ScoreStages.Integrity && row.Stage != ScoreStages.Functional).ToList();
        if (modules.Count > 0)
        {
            spec.Add("modules", EntriesOf(modules));
        }

        var validation = new YamlMappingNode();
        var integrity = copyable.Where(row => row.Stage == ScoreStages.Integrity).ToList();
        if (integrity.Count > 0)
        {
            validation.Add(ScoreStages.Integrity, EntriesOf(integrity));
        }

        var functional = copyable.Where(row => row.Stage == ScoreStages.Functional).ToList();
        if (functional.Count > 0)
        {
            validation.Add(ScoreStages.Functional, EntriesOf(functional));
        }

        if (validation.Children.Count > 0)
        {
            spec.Add("validation", validation);
        }

        var document = new YamlDocument(new YamlMappingNode { { "spec", spec } });
        using var writer = new StringWriter(new StringBuilder());
        new YamlStream(document).Save(writer, assignAnchors: false);
        return writer.ToString().Replace("\r\n", "\n", StringComparison.Ordinal);
    }

    private static bool IsCopyable(ScenarioDiffRow row) =>
        row.Change is ScenarioChanges.Added or ScenarioChanges.Changed or ScenarioChanges.Disabled;

    private static YamlMappingNode EntriesOf(IReadOnlyList<ScenarioDiffRow> rows)
    {
        var entries = new YamlMappingNode();
        foreach (var row in rows)
        {
            entries.Add(row.Module, EntryOf(row.After));
        }

        return entries;
    }

    private static YamlMappingNode EntryOf(ScenarioRowState state)
    {
        var entry = new YamlMappingNode { { "enabled", Scalar(state.Enabled) } };
        if (!state.Enabled)
        {
            return entry;
        }

        if (state.Mode is not null)
        {
            entry.Add("mode", new YamlScalarNode(state.Mode));
        }

        entry.Add("required", Scalar(state.Required));
        if (state.Options.Count > 0)
        {
            var options = new YamlMappingNode();
            foreach (var option in state.Options.OrderBy(pair => pair.Key, StringComparer.Ordinal))
            {
                options.Add(option.Key, ToYaml(option.Value));
            }

            entry.Add("options", options);
        }

        return entry;
    }

    private static YamlNode ToYaml(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.Object => ToYamlMapping(value),
        JsonValueKind.Array => ToYamlSequence(value),
        JsonValueKind.String => new YamlScalarNode(value.GetString()),
        JsonValueKind.Number => new YamlScalarNode(value.GetRawText()) { Style = YamlDotNet.Core.ScalarStyle.Plain },
        JsonValueKind.True => Scalar(true),
        JsonValueKind.False => Scalar(false),
        JsonValueKind.Null => new YamlScalarNode("null") { Style = YamlDotNet.Core.ScalarStyle.Plain },
        _ => throw new ArgumentException("A scenario option has a value that cannot be written.", nameof(value)),
    };

    private static YamlMappingNode ToYamlMapping(JsonElement value)
    {
        var mapping = new YamlMappingNode();
        foreach (var property in value.EnumerateObject())
        {
            mapping.Add(property.Name, ToYaml(property.Value));
        }

        return mapping;
    }

    private static YamlSequenceNode ToYamlSequence(JsonElement value)
    {
        var sequence = new YamlSequenceNode();
        foreach (var item in value.EnumerateArray())
        {
            sequence.Add(ToYaml(item));
        }

        return sequence;
    }

    private static YamlScalarNode Scalar(bool value) => new(value ? "true" : "false") { Style = YamlDotNet.Core.ScalarStyle.Plain };
}
