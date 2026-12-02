using System.Buffers;
using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Diagnostics;
using System.Globalization;
using System.Numerics;
using System.Text.Json;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using YamlDotNet.Core;
using YamlDotNet.Core.Events;
using YamlDotNet.RepresentationModel;

namespace Forge.ControlPlane.Services;

/// <summary>What <see cref="ScanModuleYaml"/> found in a manifest.</summary>
internal sealed record ScanModulesSection
{
    /// <summary>The manifest has no <c>spec.modules</c> mapping: nothing is read and nothing is judged.</summary>
    public static ScanModulesSection None { get; } = new();

    /// <summary>The <c>spec.modules</c> mapping as JSON, by module key in ordinal order; <see langword="null"/> when there is none or it was refused.</summary>
    public IReadOnlyDictionary<string, JsonElement>? Modules { get; init; }

    /// <summary>The fixed message when the manifest was refused; <see langword="null"/> otherwise. It never echoes the YAML.</summary>
    public string? Error { get; init; }
}

/// <summary>What <see cref="ScanModuleYaml.ExtractStageEntries(string?)"/> found in a manifest.</summary>
internal sealed record StageEntriesSection
{
    /// <summary>The manifest has no module entry in any of the three places: nothing is read and nothing is judged.</summary>
    public static StageEntriesSection None { get; } = new();

    /// <summary>The entries of <c>spec.modules</c>, <c>spec.validation.integrity</c> and <c>spec.validation.functional</c>; <see langword="null"/> when there is none or the manifest was refused.</summary>
    public StageEntries? Entries { get; init; }

    /// <summary>The fixed message when the manifest was refused; <see langword="null"/> otherwise. It never echoes the YAML.</summary>
    public string? Error { get; init; }
}

/// <summary>
/// Reads the scan entries of a manifest: the <c>spec.modules</c> mapping of its YAML. The YAML is
/// untrusted text, so it is read with no object binding and no tag, anchor, alias or merge key, in two steps. The first reads
/// only the events of the parser, which needs no recursion, and stops at the first level beyond <see cref="MaxDepth"/>: it finds out how
/// deep the document is, whether it uses an anchor, an alias, a tag or a merge key, and whether it has a <c>spec.modules</c> mapping. Only a
/// document that passes is read into a <see cref="YamlStream"/> tree, which is then at most <see cref="MaxDepth"/> levels deep. Scalars are
/// typed by the YAML 1.2 core schema.
/// <para>
/// A manifest is untouched, and never parsed, unless its text has the key <c>modules</c>: plain (<c>modules:</c>, anywhere on a line, also after
/// <c>{</c> or <c>,</c> in flow style), in single or double quotes, or as a complex key whose scalar follows the question mark (<c>? modules</c>).
/// A spelling that only the parser can decode is not seen, by design: a YAML escape inside double quotes (<c>"m\x6fdules"</c>), and a complex key
/// written as a block scalar (<c>? |-</c>, then <c>modules</c> on the next line) or after an anchor or a tag (<c>? &amp;k modules</c>). The gate is not
/// widened to a plain substring: the generic validation of a manifest is textual, so a wider gate would refuse manifests that have always been
/// accepted. A match inside a comment or a string opens the gate too: the parse decides.
/// A document that passes the gate is read: content beyond <see cref="ManifestService.MaxYamlContentLength"/> is refused first, and a syntax error,
/// a parse that takes longer than the budget and a depth beyond sixteen are refused with fixed messages, whether or not the document has a
/// <c>spec.modules</c> mapping. The other refusals (an anchor, alias, merge key or tag anywhere in the document) apply only if it has one:
/// without one it stays untouched. The answer for a text is remembered (<see cref="ScanModulesMemo"/>), so a manifest that is resolved again
/// is not parsed again; the refusal for a parse that ran out of its time is the one answer that is not, because it depends on the load of the machine.
/// </para>
/// </summary>
internal static partial class ScanModuleYaml
{
    /// <summary>The deepest nesting of mappings and sequences a document may have.</summary>
    public const int MaxDepth = 16;

    /// <summary>The refusal for an anchor, an alias, a merge key or a tag.</summary>
    public const string AnchorsRefused = "YAML anchors, aliases and tags are not allowed in a manifest.";

    /// <summary>The refusal for a document that cannot be parsed, or reads in a way this reader does not support.</summary>
    public const string Unparsable = "Manifest YAML can't be parsed.";

    /// <summary>The refusal for a document nested deeper than <see cref="MaxDepth"/>.</summary>
    public static readonly string TooDeep = $"Manifest YAML is nested too deeply (the most is {MaxDepth} levels).";

    /// <summary>The longest plain scalar that is read as a number: a longer one stays text, and the option validator refuses it as the wrong type.</summary>
    public const int MaxNumberLength = 64;

    /// <summary>
    /// The most time the first pass over the YAML of a manifest may take. A backstop: the scanner of YamlDotNet is third-party
    /// code fed untrusted text, and not every cost of it is known. It is five seconds because the first parse in a cold replica pays the JIT of
    /// the parser on a small container, and a manifest near the length cap is parsed twice; the clock is read between parser events, so this is
    /// wall time and not an event count. A test pins the value.
    /// </summary>
    internal static readonly TimeSpan ParseBudget = TimeSpan.FromSeconds(5);

    private const string SpecKey = "spec";
    private const string ModulesKey = "modules";
    private const string MergeKey = "<<";
    private const string ValidationKey = "validation";

    private static readonly FrozenSet<string> NullWords = new[] { "~", "null", "Null", "NULL" }.ToFrozenSet(StringComparer.Ordinal);
    private static readonly FrozenSet<string> TrueWords = new[] { "true", "True", "TRUE" }.ToFrozenSet(StringComparer.Ordinal);
    private static readonly FrozenSet<string> FalseWords = new[] { "false", "False", "FALSE" }.ToFrozenSet(StringComparer.Ordinal);

    [GeneratedRegex(@"^[-+]?[0-9]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex DecimalInteger();

    [GeneratedRegex(@"^0o[0-7]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex OctalInteger();

    [GeneratedRegex(@"^0x[0-9a-fA-F]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex HexInteger();

    [GeneratedRegex(@"^[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?\z", RegexOptions.CultureInvariant)]
    private static partial Regex Float();

    /// <summary>
    /// Raised with the text each time a manifest's text is really read, that is each time the memo had no answer for it. A test counts the readings
    /// of a text of its own with it; nothing in the app listens.
    /// </summary>
    internal static event Action<string>? Extracting;

    /// <summary>Reads the <c>spec.modules</c> mapping of a manifest, or says why it was refused.</summary>
    /// <param name="yaml">The manifest's YAML; <see langword="null"/> or blank has no scan section.</param>
    public static ScanModulesSection Extract(string? yaml) => Extract(yaml, ParseBudget);

    /// <summary>Reads the <c>spec.modules</c> mapping of a manifest, or says why it was refused; the first pass over the YAML may take <paramref name="budget"/> at most.</summary>
    /// <param name="yaml">The manifest's YAML; <see langword="null"/> or blank has no scan section.</param>
    /// <param name="budget">The most time the first pass may take; past it the document is refused as unparsable. A test passes a short one to reach that refusal without a slow document.</param>
    internal static ScanModulesSection Extract(string? yaml, TimeSpan budget) => Extract(yaml, budget, ScanModulesMemo.Shared);

    /// <summary>
    /// Reads the <c>spec.modules</c> mapping of a manifest, or says why it was refused, through a memo: a text that was read before is not read again.
    /// Only a document that reaches the parse is looked up, so a manifest without the key <c>modules</c> costs what it always did.
    /// </summary>
    /// <param name="yaml">The manifest's YAML; <see langword="null"/> or blank has no scan section.</param>
    /// <param name="budget">The most time the first pass may take, as above; an answer that it cut short is never kept.</param>
    /// <param name="memo">The memo to read through. A test passes its own so that no other test can have filled it.</param>
    internal static ScanModulesSection Extract(string? yaml, TimeSpan budget, ScanModulesMemo memo)
    {
        if (string.IsNullOrWhiteSpace(yaml) || !HasModulesKey(yaml))
        {
            return ScanModulesSection.None;
        }

        if (yaml.Length > ManifestService.MaxYamlContentLength)
        {
            return Refused(ManifestService.ContentTooLong(yaml.Length));
        }

        return memo.GetOrExtract(yaml, () => ReadFresh(yaml, budget));
    }

    private static ScanExtraction ReadFresh(string yaml, TimeSpan budget)
    {
        Extracting?.Invoke(yaml);

        Survey survey;
        try
        {
            survey = Survey.Of(yaml, budget);
        }
        catch (UnreadableYamlException exception)
        {
            // Only a text that the parser cannot read is refused for good: running out of time says something about the machine, not about the text.
            return new ScanExtraction(Refused(Unparsable), Deterministic: !exception.OverBudget);
        }

        if (survey.ExceededDepth)
        {
            return Decided(Refused(TooDeep));
        }

        if (!survey.HasModules)
        {
            return Decided(ScanModulesSection.None);
        }

        if (survey.Unsafe)
        {
            return Decided(Refused(AnchorsRefused));
        }

        try
        {
            return Decided(Read(yaml));
        }
        catch (UnreadableYamlException)
        {
            return Decided(Refused(Unparsable));
        }
    }

    private static ScanExtraction Decided(ScanModulesSection section) => new(section, Deterministic: true);

    private static ScanModulesSection Refused(string message) => new() { Error = message };

    /// <summary>
    /// Reads the module entries of a manifest in the three places that hold them: <c>spec.modules</c>, <c>spec.validation.integrity</c> and
    /// <c>spec.validation.functional</c>, or says why it was refused. It reads the YAML the way <see cref="Extract(string?)"/> does, in
    /// the same two steps and with the same refusals (an anchor, an alias, a merge key or a tag; a syntax error; a document nested deeper than
    /// <see cref="MaxDepth"/>), and the gate is the same, with the keys <c>integrity</c> and <c>functional</c> beside <c>modules</c>. Anchors and tags are
    /// refused only when the manifest has an entry section, and it is not remembered, because a profile resolves it once.
    /// </summary>
    /// <param name="yaml">The manifest's YAML; <see langword="null"/> or blank has no entry.</param>
    public static StageEntriesSection ExtractStageEntries(string? yaml) => ExtractStageEntries(yaml, ParseBudget);

    /// <summary>Reads the module entries of a manifest, or says why it was refused; the first pass over the YAML may take <paramref name="budget"/> at most.</summary>
    /// <param name="yaml">The manifest's YAML; <see langword="null"/> or blank has no entry.</param>
    /// <param name="budget">The most time the first pass may take; past it the document is refused as unparsable.</param>
    internal static StageEntriesSection ExtractStageEntries(string? yaml, TimeSpan budget)
    {
        if (string.IsNullOrWhiteSpace(yaml) || !HasStageKey(yaml))
        {
            return StageEntriesSection.None;
        }

        if (yaml.Length > ManifestService.MaxYamlContentLength)
        {
            return StageRefused(ManifestService.ContentTooLong(yaml.Length));
        }

        Survey survey;
        try
        {
            survey = Survey.Of(yaml, budget);
        }
        catch (UnreadableYamlException)
        {
            return StageRefused(Unparsable);
        }

        if (survey.ExceededDepth)
        {
            return StageRefused(TooDeep);
        }

        if (!survey.HasModules && !survey.HasStageSection)
        {
            return StageEntriesSection.None;
        }

        if (survey.Unsafe)
        {
            return StageRefused(AnchorsRefused);
        }

        try
        {
            return ReadStage(yaml);
        }
        catch (UnreadableYamlException)
        {
            return StageRefused(Unparsable);
        }
    }

    private static StageEntriesSection StageRefused(string message) => new() { Error = message };

    // The gate of Extract for each of the three keys that can hold an entry section.
    private static bool HasStageKey(string yaml) =>
        HasKey(yaml, ModulesKey) || HasKey(yaml, ScoreStages.Integrity) || HasKey(yaml, ScoreStages.Functional);

    private static bool HasKey(string yaml, string key)
    {
        for (var at = yaml.IndexOf(key, StringComparison.Ordinal); at >= 0; at = yaml.IndexOf(key, at + key.Length, StringComparison.Ordinal))
        {
            if (IsKeyAt(yaml, at, key.Length))
            {
                return true;
            }
        }

        return false;
    }

    // IsKeyAt for a key of any length: the same judgement by the neighbours of the word, so the cost stays linear in the text.
    private static bool IsKeyAt(string yaml, int at, int length)
    {
        var end = at + length;
        var before = at > 0 ? yaml[at - 1] : '\n';
        var after = end < yaml.Length ? yaml[end] : '\n';
        var quoted = before is '"' or '\'' && after == before;
        var keyStart = quoted ? at - 1 : at;
        var keyEnd = quoted ? end + 1 : end;
        var startsAKey = quoted || IsBlankOrBreak(before) || before is '{' or ',';
        return IsComplexKey(yaml, keyStart) || (startsAKey && IsFollowedByColon(yaml, keyEnd));
    }

    private static StageEntriesSection ReadStage(string yaml)
    {
        var stream = new YamlStream();
        try
        {
            stream.Load(new StringReader(yaml));
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            // The reader is third-party code fed untrusted text, and it does not keep to YamlException (see Survey.Advance).
            throw new UnreadableYamlException(exception);
        }

        if (stream.Documents.Count == 0
            || stream.Documents[0].RootNode is not YamlMappingNode root
            || Child(root, SpecKey) is not YamlMappingNode spec)
        {
            return StageEntriesSection.None;
        }

        var validation = Child(spec, ValidationKey) as YamlMappingNode;
        var entries = new StageEntries(
            EntriesOf(Child(spec, ModulesKey)),
            EntriesOf(validation is null ? null : Child(validation, ScoreStages.Integrity)),
            EntriesOf(validation is null ? null : Child(validation, ScoreStages.Functional)),
            []);
        return entries.Modules.Count + entries.Integrity.Count + entries.Functional.Count == 0
            ? StageEntriesSection.None
            : new StageEntriesSection { Entries = entries };
    }

    // A section that is a mapping, as JSON by key in ordinal order; one that is missing or is not a mapping holds no entry.
    private static ImmutableSortedDictionary<string, JsonElement> EntriesOf(YamlNode? node)
    {
        if (node is not YamlMappingNode mapping)
        {
            return ImmutableSortedDictionary.Create<string, JsonElement>(StringComparer.Ordinal);
        }

        var buffer = new ArrayBufferWriter<byte>();
        using (var writer = new Utf8JsonWriter(buffer))
        {
            WriteNode(writer, mapping);
        }

        using var document = JsonDocument.Parse(buffer.WrittenMemory);
        return document.RootElement.EnumerateObject().ToImmutableSortedDictionary(entry => entry.Name, entry => entry.Value.Clone(), StringComparer.Ordinal);
    }

    // An ordinal scan of the text, with no parse: is the key "modules" written in a spelling that needs no decoding? Each occurrence of the word
    // is judged by its neighbours only, so the cost is linear in the text. A match in a comment or a string passes too: the parse decides.
    private static bool HasModulesKey(string yaml)
    {
        for (var at = yaml.IndexOf(ModulesKey, StringComparison.Ordinal); at >= 0; at = yaml.IndexOf(ModulesKey, at + ModulesKey.Length, StringComparison.Ordinal))
        {
            if (IsKeyAt(yaml, at))
            {
                return true;
            }
        }

        return false;
    }

    private static bool IsKeyAt(string yaml, int at)
    {
        var end = at + ModulesKey.Length;

        // The start and the end of the text count as line breaks.
        var before = at > 0 ? yaml[at - 1] : '\n';
        var after = end < yaml.Length ? yaml[end] : '\n';
        var quoted = before is '"' or '\'' && after == before;
        var keyStart = quoted ? at - 1 : at;
        var keyEnd = quoted ? end + 1 : end;

        // A plain key starts where a plain scalar can: after a blank or a line break, or after "{" or ",".
        var startsAKey = quoted || IsBlankOrBreak(before) || before is '{' or ',';
        return IsComplexKey(yaml, keyStart) || (startsAKey && IsFollowedByColon(yaml, keyEnd));
    }

    // "? modules": the indicator of a complex key, one or more blanks or line breaks, then the key.
    private static bool IsComplexKey(string yaml, int keyStart)
    {
        var index = keyStart - 1;
        while (index >= 0 && IsBlankOrBreak(yaml[index]))
        {
            index--;
        }

        return index >= 0 && index < keyStart - 1 && yaml[index] == '?';
    }

    private static bool IsFollowedByColon(string yaml, int from)
    {
        var index = from;
        while (index < yaml.Length && yaml[index] is ' ' or '\t')
        {
            index++;
        }

        return index < yaml.Length && yaml[index] == ':';
    }

    // The breaks are the ones the parser knows (LF, CR, NEL, LS, PS), so the gate sees every line the parser sees.
    private static bool IsBlankOrBreak(char character) => character is ' ' or '\t' or '\n' or '\r' or '\u0085' or '\u2028' or '\u2029';

    private static ScanModulesSection Read(string yaml)
    {
        var stream = new YamlStream();
        try
        {
            stream.Load(new StringReader(yaml));
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            // The reader is third-party code fed untrusted text, and it does not keep to YamlException (see Survey.Advance).
            throw new UnreadableYamlException(exception);
        }

        if (stream.Documents.Count == 0
            || stream.Documents[0].RootNode is not YamlMappingNode root
            || Child(root, SpecKey) is not YamlMappingNode spec
            || Child(spec, ModulesKey) is not YamlMappingNode modules)
        {
            return ScanModulesSection.None;
        }

        var buffer = new ArrayBufferWriter<byte>();
        using (var writer = new Utf8JsonWriter(buffer))
        {
            WriteNode(writer, modules);
        }

        using var document = JsonDocument.Parse(buffer.WrittenMemory);
        var entries = document.RootElement.EnumerateObject().ToImmutableSortedDictionary(entry => entry.Name, entry => entry.Value.Clone(), StringComparer.Ordinal);
        return new ScanModulesSection { Modules = entries };
    }

    private static YamlNode? Child(YamlMappingNode mapping, string key)
    {
        foreach (var entry in mapping.Children)
        {
            if (entry.Key is YamlScalarNode scalar && string.Equals(scalar.Value, key, StringComparison.Ordinal))
            {
                return entry.Value;
            }
        }

        return null;
    }

    private static void WriteNode(Utf8JsonWriter writer, YamlNode node)
    {
        switch (node)
        {
            case YamlScalarNode scalar:
                WriteScalar(writer, scalar);
                break;
            case YamlSequenceNode sequence:
                writer.WriteStartArray();
                foreach (var item in sequence.Children)
                {
                    WriteNode(writer, item);
                }

                writer.WriteEndArray();
                break;
            case YamlMappingNode mapping:
                writer.WriteStartObject();
                foreach (var entry in mapping.Children)
                {
                    // A key that is not text cannot be a JSON name. A duplicate key never gets here: loading the stream refuses it.
                    if (entry.Key is not YamlScalarNode key)
                    {
                        throw new UnreadableYamlException();
                    }

                    writer.WritePropertyName(key.Value ?? string.Empty);
                    WriteNode(writer, entry.Value);
                }

                writer.WriteEndObject();
                break;
            default:
                throw new UnreadableYamlException();
        }
    }

    // The YAML 1.2 core schema: only a plain scalar can be null, a boolean or a number; any quoted or block scalar is a string. So is a plain
    // scalar longer than MaxNumberLength: converting a number that long takes seconds (the conversion is quadratic), and no option is that long.
    private static void WriteScalar(Utf8JsonWriter writer, YamlScalarNode scalar)
    {
        var text = scalar.Value ?? string.Empty;
        if (scalar.Style != ScalarStyle.Plain)
        {
            writer.WriteStringValue(text);
        }
        else if (text.Length == 0 || NullWords.Contains(text))
        {
            writer.WriteNullValue();
        }
        else if (TrueWords.Contains(text))
        {
            writer.WriteBooleanValue(true);
        }
        else if (FalseWords.Contains(text))
        {
            writer.WriteBooleanValue(false);
        }
        else if (text.Length > MaxNumberLength)
        {
            writer.WriteStringValue(text);
        }
        else if (DecimalInteger().IsMatch(text))
        {
            writer.WriteRawValue(BigInteger.Parse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture).ToString(CultureInfo.InvariantCulture));
        }
        else if (OctalInteger().IsMatch(text))
        {
            writer.WriteRawValue(text.AsSpan(2).ToArray().Aggregate(BigInteger.Zero, (total, digit) => (total * 8) + (digit - '0')).ToString(CultureInfo.InvariantCulture));
        }
        else if (HexInteger().IsMatch(text))
        {
            writer.WriteRawValue(BigInteger.Parse("0" + text[2..], NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture).ToString(CultureInfo.InvariantCulture));
        }
        else if (Float().IsMatch(text) && double.Parse(text, NumberStyles.Float, CultureInfo.InvariantCulture) is var number && double.IsFinite(number))
        {
            writer.WriteNumberValue(number);
        }
        else
        {
            // Also .inf and .nan, and a number too large for a double: JSON has no such number, so an option that wants one is refused.
            writer.WriteStringValue(text);
        }
    }

    /// <summary>The text cannot be read: it is not valid YAML, or it reads in a way this reader does not support, or the first pass ran out of its time.</summary>
    /// <param name="inner">What the parser threw, if it threw.</param>
    /// <param name="overBudget">The first pass took longer than its budget: that depends on the machine, and the same text may be read next time.</param>
    private sealed class UnreadableYamlException(Exception? inner = null, bool overBudget = false) : Exception(null, inner)
    {
        public bool OverBudget { get; } = overBudget;
    }

    private enum Role
    {
        Other,
        Root,
        Spec,
        Modules,
        Validation,
        Section,
    }

    private sealed class Frame(bool isMapping, Role role)
    {
        public bool IsMapping { get; } = isMapping;

        public Role Role { get; } = role;

        public bool ExpectKey { get; set; } = true;

        public string? Key { get; set; }
    }

    /// <summary>What the events of a document say, read without building a tree.</summary>
    private sealed class Survey
    {
        private readonly Stack<Frame> frames = new();
        private int documents;
        private int depth;

        public bool HasModules { get; private set; }

        /// <summary>The document has a mapping at <c>spec.validation.integrity</c> or <c>spec.validation.functional</c>.</summary>
        public bool HasStageSection { get; private set; }

        public bool Unsafe { get; private set; }

        /// <summary>A mapping or sequence opened beyond <see cref="ScanModuleYaml.MaxDepth"/> levels: the survey stops there.</summary>
        public bool ExceededDepth { get; private set; }

        public static Survey Of(string yaml, TimeSpan budget)
        {
            var survey = new Survey();
            var clock = Stopwatch.StartNew();
            var parser = new Parser(new StringReader(yaml));
            while (!survey.ExceededDepth && Advance(parser))
            {
                if (clock.Elapsed >= budget)
                {
                    throw new UnreadableYamlException(overBudget: true);
                }

                survey.Take(parser.Current!);
            }

            return survey;
        }

        // The parser is third-party code fed untrusted text, and it does not keep to YamlException: the scanner of YamlDotNet 18.1.0
        // throws InvalidOperationException on some malformed flow sequences. Whatever it throws, the text cannot be read; only the
        // calls into the library are covered, so a fault in this reader still shows up as an exception.
        private static bool Advance(Parser parser)
        {
            try
            {
                return parser.MoveNext();
            }
            catch (Exception exception) when (exception is not OutOfMemoryException)
            {
                throw new UnreadableYamlException(exception);
            }
        }

        private void Take(ParsingEvent parsed)
        {
            switch (parsed)
            {
                case DocumentStart:
                    documents++;
                    break;
                case Scalar scalar:
                    TakeScalar(scalar);
                    break;
                case AnchorAlias:
                    Unsafe = true;
                    Completed();
                    break;
                case MappingStart mapping:
                    Open(isMapping: true, mapping);
                    break;
                case SequenceStart sequence:
                    Open(isMapping: false, sequence);
                    break;
                case MappingEnd or SequenceEnd:
                    frames.Pop();
                    depth--;
                    Completed();
                    break;
                default:
                    break;
            }
        }

        private void TakeScalar(Scalar scalar)
        {
            if (!scalar.Anchor.IsEmpty || !scalar.Tag.IsEmpty)
            {
                Unsafe = true;
            }

            if (frames.TryPeek(out var parent) && parent.IsMapping && parent.ExpectKey)
            {
                parent.Key = scalar.Value;
                if (scalar.Style == ScalarStyle.Plain && string.Equals(scalar.Value, MergeKey, StringComparison.Ordinal))
                {
                    Unsafe = true;
                }
            }

            Completed();
        }

        private void Open(bool isMapping, NodeEvent node)
        {
            if (!node.Anchor.IsEmpty || !node.Tag.IsEmpty)
            {
                Unsafe = true;
            }

            var role = Role.Other;
            if (frames.TryPeek(out var parent))
            {
                if (parent.IsMapping && parent.ExpectKey)
                {
                    parent.Key = null;
                }
                else if (isMapping && documents == 1 && parent.IsMapping)
                {
                    if (parent.Role == Role.Root && string.Equals(parent.Key, SpecKey, StringComparison.Ordinal))
                    {
                        role = Role.Spec;
                    }
                    else if (parent.Role == Role.Spec && string.Equals(parent.Key, ModulesKey, StringComparison.Ordinal))
                    {
                        role = Role.Modules;
                        HasModules = true;
                    }
                    else if (parent.Role == Role.Spec && string.Equals(parent.Key, ValidationKey, StringComparison.Ordinal))
                    {
                        role = Role.Validation;
                    }
                    else if (parent.Role == Role.Validation
                        && (string.Equals(parent.Key, ScoreStages.Integrity, StringComparison.Ordinal) || string.Equals(parent.Key, ScoreStages.Functional, StringComparison.Ordinal)))
                    {
                        role = Role.Section;
                        HasStageSection = true;
                    }
                }
            }
            else if (isMapping && documents == 1)
            {
                role = Role.Root;
            }

            frames.Push(new Frame(isMapping, role));
            depth++;
            if (depth > ScanModuleYaml.MaxDepth)
            {
                ExceededDepth = true;
            }
        }

        // A key or a value is complete: the mapping that holds it now expects the other.
        private void Completed()
        {
            if (frames.TryPeek(out var parent) && parent.IsMapping)
            {
                parent.ExpectKey = !parent.ExpectKey;
            }
        }
    }
}
