using System.Buffers;
using System.Collections.Frozen;
using System.Globalization;
using System.Numerics;
using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The scan module overrides of the Manifest Designer: the <c>spec.modules</c> block that turns the defaults of a
/// CELL type into the profile on the screen, and the two questions the Designer asks to build it. A setting is written only when
/// it differs from the default, so the block is as small as the manifest needs and says nothing that the defaults already say.
/// What is written reads back: the manifest's own extractor and rules accept it, and resolving it gives the profile that was shown.
/// </summary>
/// <remarks>
/// The snippet is for a person to paste into a manifest, so every piece of text in it is written so that it cannot change the
/// structure around it: a string is plain only when no reader could take it for another kind of value, and is otherwise
/// double-quoted with the characters that cannot be seen (zero-width, separators, controls) spelled out as escapes. Order, numbers
/// and line ends do not depend on the current culture or the platform. Nothing here reads or writes a manifest.
/// </remarks>
public static class ScanOverrideSnippet
{
    // A string is written plain only when it starts with a letter or an underscore and holds nothing but letters, digits, underscores,
    // dots and hyphens: no reader can take that for a number, a tag, an anchor, a comment or a block indicator. These are the words
    // that such a string can still be taken for another kind of value by (a flag or a null, in YAML 1.1 or 1.2).
    private static readonly FrozenSet<string> ReservedWords =
        new[] { "true", "false", "null", "yes", "no", "on", "off", "y", "n" }.ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    /// <summary>The <c>spec.modules</c> block of the settings of <paramref name="current"/> that differ from <paramref name="defaults"/>.</summary>
    /// <param name="defaults">The defaults of the CELL type, which every module of <paramref name="current"/> is compared with.</param>
    /// <param name="current">The profile on the screen, for the same CELL type.</param>
    /// <returns>
    /// YAML with a two-line comment header and the modules in ordinal id order, each with <c>enabled</c> and only the mode,
    /// required flag and options that differ; a disabled module is written as <c>enabled: false</c> and nothing else. When nothing
    /// differs it is one comment line that says so. Lines end with a line feed, the last one too.
    /// </returns>
    /// <exception cref="ArgumentNullException">A profile is <see langword="null"/>.</exception>
    /// <exception cref="ArgumentException">The profiles are for different CELL types, or <paramref name="current"/> has a module the defaults do not.</exception>
    public static string Build(ScanProfileResolution defaults, ScanProfileResolution current)
    {
        ArgumentNullException.ThrowIfNull(defaults);
        ArgumentNullException.ThrowIfNull(current);
        if (!string.Equals(defaults.CellType, current.CellType, StringComparison.Ordinal))
        {
            throw new ArgumentException("The profile and the defaults are for different CELL types.", nameof(current));
        }

        var baselines = new Dictionary<string, ScanProfileEntry>(StringComparer.Ordinal);
        foreach (var entry in defaults.Entries)
        {
            baselines[entry.Id] = entry;
        }

        var changes = new List<(string Id, Change Change)>();
        foreach (var entry in current.Entries.OrderBy(entry => entry.Id, StringComparer.Ordinal))
        {
            if (!baselines.TryGetValue(entry.Id, out var baseline))
            {
                throw new ArgumentException($"The defaults have no module '{ScanText.Safe(entry.Id)}'.", nameof(current));
            }

            var change = ChangeOf(baseline, entry);
            if (change.IsAChange(baseline))
            {
                changes.Add((entry.Id, change));
            }
        }

        var cellType = ScanText.Safe(current.CellType);
        var text = new StringBuilder();
        if (changes.Count == 0)
        {
            return text.Append("# Nothing needs to be added: this profile matches the defaults of CELL type '").Append(cellType).Append("'.\n").ToString();
        }

        text.Append("# Scan module overrides, written against the defaults of CELL type '").Append(cellType).Append("'.\n")
            .Append("# Only the settings that differ from those defaults are listed.\n")
            .Append("spec:\n  modules:\n");
        foreach (var (id, change) in changes)
        {
            WriteEntry(text, id, change);
        }

        return text.ToString();
    }

    /// <summary>Whether <paramref name="entry"/> has to be listed to turn <paramref name="baseline"/> into it.</summary>
    /// <param name="baseline">The module in the defaults of the CELL type.</param>
    /// <param name="entry">The same module, as the profile on the screen has it.</param>
    /// <remarks>A module that is off ignores the rest of its entry, so two modules that are off do not differ whatever else they say.</remarks>
    /// <exception cref="ArgumentNullException">An entry is <see langword="null"/>.</exception>
    public static bool Differs(ScanProfileEntry baseline, ScanProfileEntry entry)
    {
        ArgumentNullException.ThrowIfNull(baseline);
        ArgumentNullException.ThrowIfNull(entry);
        return ChangeOf(baseline, entry).IsAChange(baseline);
    }

    /// <summary>The smallest <c>spec.modules</c> entry that turns <paramref name="baseline"/> into <paramref name="entry"/>.</summary>
    /// <param name="baseline">The module in the defaults of the CELL type.</param>
    /// <param name="entry">The same module, as the profile on the screen has it.</param>
    /// <returns>
    /// A JSON object: <c>{"enabled":false}</c> for a module that is off, otherwise <c>enabled</c> and only the <c>mode</c>,
    /// <c>required</c> and <c>options</c> that differ, in that order. It is what the catalog takes as an override, so an entry
    /// that equals the default is <c>{"enabled":true}</c>, an override that changes nothing.
    /// </returns>
    /// <exception cref="ArgumentNullException">An entry is <see langword="null"/>.</exception>
    public static JsonElement OverrideOf(ScanProfileEntry baseline, ScanProfileEntry entry)
    {
        ArgumentNullException.ThrowIfNull(baseline);
        ArgumentNullException.ThrowIfNull(entry);
        var change = ChangeOf(baseline, entry);
        var buffer = new ArrayBufferWriter<byte>();
        using (var writer = new Utf8JsonWriter(buffer))
        {
            writer.WriteStartObject();
            writer.WriteBoolean("enabled", change.Enabled);
            if (change.Mode is not null)
            {
                writer.WriteString("mode", change.Mode);
            }

            if (change.Required is { } required)
            {
                writer.WriteBoolean("required", required);
            }

            if (change.Options.Count > 0)
            {
                writer.WriteStartObject("options");
                foreach (var (name, value) in change.Options)
                {
                    writer.WritePropertyName(name);
                    value.WriteTo(writer);
                }

                writer.WriteEndObject();
            }

            writer.WriteEndObject();
        }

        using var document = JsonDocument.Parse(buffer.WrittenMemory);
        return document.RootElement.Clone();
    }

    /// <summary>What an entry says beyond its baseline: the one place that decides what is written, as text and as JSON.</summary>
    /// <param name="Enabled">Whether the module is on.</param>
    /// <param name="Mode">The mode when it differs from the baseline's, otherwise <see langword="null"/>; always <see langword="null"/> for a module that is off.</param>
    /// <param name="Required">The required flag when it differs from the baseline's, otherwise <see langword="null"/>; always <see langword="null"/> for a module that is off.</param>
    /// <param name="Options">The options whose value differs from the baseline's, in ordinal name order; none for a module that is off.</param>
    private sealed record Change(bool Enabled, string? Mode, bool? Required, IReadOnlyList<KeyValuePair<string, JsonElement>> Options)
    {
        public bool IsAChange(ScanProfileEntry baseline) =>
            Enabled != baseline.Enabled || Mode is not null || Required is not null || Options.Count > 0;
    }

    private static Change ChangeOf(ScanProfileEntry baseline, ScanProfileEntry entry)
    {
        if (!entry.Enabled)
        {
            return new Change(false, null, null, []);
        }

        var options = entry.Options
            .Where(option => !baseline.Options.TryGetValue(option.Key, out var was) || !JsonElement.DeepEquals(was, option.Value))
            .OrderBy(option => option.Key, StringComparer.Ordinal)
            .ToList();
        return new Change(
            true,
            string.Equals(entry.Mode, baseline.Mode, StringComparison.Ordinal) ? null : entry.Mode,
            entry.Required == baseline.Required ? null : entry.Required,
            options);
    }

    private static void WriteEntry(StringBuilder text, string id, Change change)
    {
        text.Append("    ");
        WriteText(text, id, plainAllowed: true);
        text.Append(":\n      enabled: ").Append(Flag(change.Enabled)).Append('\n');
        if (change.Mode is not null)
        {
            text.Append("      mode: ");
            WriteText(text, change.Mode, plainAllowed: true);
            text.Append('\n');
        }

        if (change.Required is { } required)
        {
            text.Append("      required: ").Append(Flag(required)).Append('\n');
        }

        if (change.Options.Count == 0)
        {
            return;
        }

        text.Append("      options:\n");
        foreach (var (name, value) in change.Options)
        {
            text.Append("        ");
            WriteText(text, name, plainAllowed: true);
            text.Append(": ");
            WriteValue(text, value, nested: false);
            text.Append('\n');
        }
    }

    private static string Flag(bool value) => value ? "true" : "false";

    // A value at the top of an option is a plain scalar when that is safe; inside a flow collection every string is quoted, so
    // a comma, a bracket or a colon in a plain scalar can never end the collection early.
    private static void WriteValue(StringBuilder text, JsonElement value, bool nested)
    {
        switch (value.ValueKind)
        {
            case JsonValueKind.String:
                WriteText(text, value.GetString()!, plainAllowed: !nested);
                break;
            case JsonValueKind.Number:
                text.Append(NumberText(value));
                break;
            case JsonValueKind.True:
                text.Append("true");
                break;
            case JsonValueKind.False:
                text.Append("false");
                break;
            case JsonValueKind.Null:
                text.Append("null");
                break;
            case JsonValueKind.Array:
                WriteSequence(text, value);
                break;
            case JsonValueKind.Object:
                WriteMapping(text, value);
                break;
            default:
                throw new ArgumentException("An option has a value that cannot be written.", nameof(value));
        }
    }

    // A number is written the way the manifest reader will spell it when it reads it back, so that writing a profile that was read
    // from the snippet gives the snippet again: an integer as the integer, anything else as the shortest double that has its value.
    // A number that is too large for a double is left as it is.
    private static string NumberText(JsonElement number)
    {
        var text = number.GetRawText();
        if (!IsInteger(text) && number.TryGetDouble(out var value) && double.IsFinite(value))
        {
            var buffer = new ArrayBufferWriter<byte>();
            using (var writer = new Utf8JsonWriter(buffer))
            {
                writer.WriteNumberValue(value);
            }

            text = Encoding.UTF8.GetString(buffer.WrittenSpan);
        }

        return IsInteger(text) ? BigInteger.Parse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture).ToString(CultureInfo.InvariantCulture) : text;
    }

    private static bool IsInteger(string text)
    {
        var digits = text.StartsWith('-') ? text.AsSpan(1) : text.AsSpan();
        return !digits.IsEmpty && !digits.ContainsAnyExceptInRange('0', '9');
    }

    private static void WriteSequence(StringBuilder text, JsonElement array)
    {
        if (array.GetArrayLength() == 0)
        {
            text.Append("[]");
            return;
        }

        text.Append("[ ");
        var first = true;
        foreach (var item in array.EnumerateArray())
        {
            if (!first)
            {
                text.Append(", ");
            }

            first = false;
            WriteValue(text, item, nested: true);
        }

        text.Append(" ]");
    }

    private static void WriteMapping(StringBuilder text, JsonElement mapping)
    {
        var properties = mapping.EnumerateObject().ToList();
        if (properties.Count == 0)
        {
            text.Append("{}");
            return;
        }

        text.Append("{ ");
        var first = true;
        foreach (var property in properties)
        {
            if (!first)
            {
                text.Append(", ");
            }

            first = false;
            WriteQuoted(text, property.Name);
            text.Append(": ");
            WriteValue(text, property.Value, nested: true);
        }

        text.Append(" }");
    }

    private static void WriteText(StringBuilder text, string value, bool plainAllowed)
    {
        if (plainAllowed && IsPlain(value))
        {
            text.Append(value);
        }
        else
        {
            WriteQuoted(text, value);
        }
    }

    private static bool IsPlain(string value)
    {
        if (value.Length == 0 || !(char.IsAsciiLetter(value[0]) || value[0] == '_'))
        {
            return false;
        }

        foreach (var c in value)
        {
            if (!(char.IsAsciiLetterOrDigit(c) || c is '_' or '.' or '-'))
            {
                return false;
            }
        }

        return !ReservedWords.Contains(value);
    }

    private static void WriteQuoted(StringBuilder text, string value)
    {
        text.Append('"');
        for (var i = 0; i < value.Length; i++)
        {
            var c = value[i];
            if (char.IsHighSurrogate(c) && i + 1 < value.Length && char.IsLowSurrogate(value[i + 1]))
            {
                var codePoint = char.ConvertToUtf32(c, value[i + 1]);
                if (CanBeSeen(CharUnicodeInfo.GetUnicodeCategory(codePoint)))
                {
                    text.Append(c).Append(value[i + 1]);
                }
                else
                {
                    text.Append("\\U").Append(codePoint.ToString("X8", CultureInfo.InvariantCulture));
                }

                i++;
                continue;
            }

            switch (c)
            {
                case '"':
                    text.Append("\\\"");
                    break;
                case '\\':
                    text.Append("\\\\");
                    break;
                case '\n':
                    text.Append("\\n");
                    break;
                case '\r':
                    text.Append("\\r");
                    break;
                case '\t':
                    text.Append("\\t");
                    break;
                default:
                    WriteCharacter(text, c);
                    break;
            }
        }

        text.Append('"');
    }

    private static void WriteCharacter(StringBuilder text, char c)
    {
        // A space is the one space separator that can be seen for what it is; every other one looks like it and is not.
        if (c == ' ' || CanBeSeen(char.GetUnicodeCategory(c)))
        {
            text.Append(c);
        }
        else if (c < 0x100)
        {
            text.Append("\\x").Append(((int)c).ToString("X2", CultureInfo.InvariantCulture));
        }
        else
        {
            text.Append("\\u").Append(((int)c).ToString("X4", CultureInfo.InvariantCulture));
        }
    }

    // Letters, marks, numbers, punctuation and symbols are what a reader sees. A space separator, a control, a format character
    // (zero-width, soft hyphen, byte order mark), a line or paragraph separator, a private-use or unassigned code point, or half
    // of a surrogate pair can look like nothing or like something else, so it is spelled out.
    private static bool CanBeSeen(UnicodeCategory category) => category is not (
        UnicodeCategory.Control
        or UnicodeCategory.Format
        or UnicodeCategory.Surrogate
        or UnicodeCategory.PrivateUse
        or UnicodeCategory.OtherNotAssigned
        or UnicodeCategory.LineSeparator
        or UnicodeCategory.ParagraphSeparator
        or UnicodeCategory.SpaceSeparator);
}
