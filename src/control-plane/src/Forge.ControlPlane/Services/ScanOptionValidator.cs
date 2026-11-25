using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Forge.ControlPlane.Services;

/// <summary>What is wrong with one option of a scan entry.</summary>
internal enum ScanOptionProblemKind
{
    /// <summary>The schema is closed and has no such option.</summary>
    Unknown,

    /// <summary>The value breaks a rule of the option's schema.</summary>
    Invalid,

    /// <summary>The schema requires the option and neither the entry nor the defaults give it.</summary>
    Required,
}

/// <summary>One option that is refused.</summary>
/// <param name="Kind">Why.</param>
/// <param name="Name">The option's name, as written.</param>
/// <param name="Rule">For <see cref="ScanOptionProblemKind.Invalid"/>, the rule the value breaks, from the closed list of <see cref="ScanOptionValidator"/>; otherwise <see langword="null"/>.</param>
internal sealed record ScanOptionProblem(ScanOptionProblemKind Kind, string Name, string? Rule);

/// <summary>The options of an entry after the defaults and the overrides are merged, and every problem found on the way.</summary>
/// <param name="Options">The default options with each valid override applied, ordered by name.</param>
/// <param name="Problems">The overrides in ordinal order, then the required options nobody set in ordinal order.</param>
internal sealed record ScanOptionCheck(IReadOnlyDictionary<string, JsonElement> Options, IReadOnlyList<ScanOptionProblem> Problems);

/// <summary>A keyword, or a keyword's value, that a schema uses outside the subset of <see cref="ScanOptionValidator"/>.</summary>
/// <param name="Path">Where the schema that holds it is: empty for the root, <c>properties.name</c> for an option, <c>properties.name.items</c> for the items of an array.</param>
/// <param name="Keyword">The keyword, or for a schema that is not an object the name of the option.</param>
/// <param name="Message">What is wrong with it.</param>
internal sealed record ScanSchemaIssue(string Path, string Keyword, string Message);

/// <summary>
/// Checks the options of a scan entry against the <c>options.schema</c> of its descriptor. It is a closed
/// subset of JSON Schema, evaluated here, so no schema package is needed and no keyword is checked half-way:
/// <list type="bullet">
/// <item>the root of the schema: <c>type</c> (object), <c>properties</c>, <c>required</c> and <c>additionalProperties</c> (a boolean; <see langword="false"/> closes it);</item>
/// <item>the schema of one option, and of the items of an array option: <c>type</c> (object, string, integer, number, boolean, array), <c>enum</c>, <c>minimum</c>, <c>maximum</c>, <c>minLength</c>, <c>maxLength</c>, <c>pattern</c>, <c>items</c>, <c>maxItems</c>.</item>
/// </list>
/// A value breaks at most one rule at a time and the rule is one of a closed list of texts, which is what a caller shows:
/// <c>must be of type &lt;type&gt;</c>, <c>must be one of: &lt;values&gt;</c>, <c>must be at least &lt;n&gt;</c>, <c>must be at most &lt;n&gt;</c>,
/// <c>must be at least &lt;n&gt; characters</c>, <c>must be at most &lt;n&gt; characters</c>, <c>must match the required pattern</c> and
/// <c>must have at most &lt;n&gt; items</c>. A keyword outside the subset is not evaluated; <see cref="UnsupportedKeywords"/> names it, and
/// <c>ScanOptionSchemaSubsetTests</c> fails for a descriptor that uses one, so nothing is silently unchecked.
/// </summary>
internal static class ScanOptionValidator
{
    /// <summary>How long a <c>pattern</c> may take to match one value; a pattern that takes longer refuses the value.</summary>
    public static readonly TimeSpan PatternTimeout = TimeSpan.FromSeconds(1);

    private static readonly FrozenSet<string> ValueTypes = new[] { "object", "string", "integer", "number", "boolean", "array" }.ToFrozenSet(StringComparer.Ordinal);

    private static readonly string ValueTypeNames = string.Join(", ", ValueTypes.Order(StringComparer.Ordinal));

    /// <summary>The rule a value breaks in the schema of one option, or <see langword="null"/> when it satisfies it.</summary>
    /// <param name="schema">The schema of the option (a keyword outside the subset is not evaluated).</param>
    /// <param name="value">The value of the option.</param>
    public static string? Violation(JsonElement schema, JsonElement value)
    {
        if (schema.ValueKind != JsonValueKind.Object)
        {
            return null;
        }

        if (schema.TryGetProperty("type", out var type) && type.ValueKind == JsonValueKind.String && !IsOfType(type.GetString()!, value))
        {
            return $"must be of type {type.GetString()}";
        }

        if (schema.TryGetProperty("enum", out var members) && members.ValueKind == JsonValueKind.Array
            && !members.EnumerateArray().Any(member => JsonEquals(member, value)))
        {
            return "must be one of: " + string.Join(", ", members.EnumerateArray().Select(Show));
        }

        return value.ValueKind switch
        {
            JsonValueKind.Number => NumberViolation(schema, value),
            JsonValueKind.String => StringViolation(schema, value.GetString()!),
            JsonValueKind.Array => ArrayViolation(schema, value),
            _ => null,
        };
    }

    /// <summary>
    /// Merges the default options with the options of an entry and checks the entry's options against the schema of the descriptor:
    /// an option the schema does not list is refused when the schema is closed (<c>additionalProperties: false</c>) and kept
    /// as it is when it is open; a listed option must satisfy its own schema, or it is reported and not merged; an option the
    /// schema requires must be set by the defaults or the entry.
    /// </summary>
    /// <param name="schema">The <c>options.schema</c> of the descriptor.</param>
    /// <param name="defaults">The <c>options.defaults</c> of the descriptor.</param>
    /// <param name="overrides">The <c>options</c> of the entry, or <see langword="null"/> when it has none.</param>
    public static ScanOptionCheck Check(JsonElement schema, JsonElement defaults, JsonElement? overrides)
    {
        var merged = new SortedDictionary<string, JsonElement>(StringComparer.Ordinal);
        if (defaults.ValueKind == JsonValueKind.Object)
        {
            foreach (var option in defaults.EnumerateObject())
            {
                merged[option.Name] = option.Value;
            }
        }

        var properties = schema.ValueKind == JsonValueKind.Object && schema.TryGetProperty("properties", out var listed) && listed.ValueKind == JsonValueKind.Object
            ? listed
            : (JsonElement?)null;
        var closed = schema.ValueKind == JsonValueKind.Object && schema.TryGetProperty("additionalProperties", out var additional) && additional.ValueKind == JsonValueKind.False;
        var problems = new List<ScanOptionProblem>();

        if (overrides is { ValueKind: JsonValueKind.Object } given)
        {
            foreach (var name in given.EnumerateObject().Select(option => option.Name).Order(StringComparer.Ordinal))
            {
                var value = given.GetProperty(name);
                if (properties is { } known && known.TryGetProperty(name, out var optionSchema))
                {
                    var rule = Violation(optionSchema, value);
                    if (rule is null)
                    {
                        merged[name] = value;
                    }
                    else
                    {
                        problems.Add(new ScanOptionProblem(ScanOptionProblemKind.Invalid, name, rule));
                    }
                }
                else if (closed)
                {
                    problems.Add(new ScanOptionProblem(ScanOptionProblemKind.Unknown, name, null));
                }
                else
                {
                    merged[name] = value;
                }
            }
        }

        if (schema.ValueKind == JsonValueKind.Object && schema.TryGetProperty("required", out var required) && required.ValueKind == JsonValueKind.Array)
        {
            foreach (var name in required.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.String).Select(item => item.GetString()!).Order(StringComparer.Ordinal))
            {
                if (!merged.ContainsKey(name))
                {
                    problems.Add(new ScanOptionProblem(ScanOptionProblemKind.Required, name, null));
                }
            }
        }

        return new ScanOptionCheck(merged.ToImmutableSortedDictionary(StringComparer.Ordinal), problems.AsReadOnly());
    }

    /// <summary>Every place where a schema uses a keyword, or a value of a keyword, that is outside the subset; empty when it is within it.</summary>
    /// <param name="schema">The <c>options.schema</c> of a descriptor.</param>
    public static IReadOnlyList<ScanSchemaIssue> UnsupportedKeywords(JsonElement schema)
    {
        var issues = new List<ScanSchemaIssue>();
        if (schema.ValueKind != JsonValueKind.Object)
        {
            issues.Add(new ScanSchemaIssue(string.Empty, "(schema)", "the schema is not a JSON object"));
            return issues;
        }

        foreach (var keyword in schema.EnumerateObject())
        {
            switch (keyword.Name)
            {
                case "type":
                    if (keyword.Value.ValueKind != JsonValueKind.String || !string.Equals(keyword.Value.GetString(), "object", StringComparison.Ordinal))
                    {
                        issues.Add(ValueIssue(string.Empty, keyword.Name, "the root must be of type object"));
                    }

                    break;
                case "properties":
                    CheckProperties(keyword.Value, issues);
                    break;
                case "required":
                    if (keyword.Value.ValueKind != JsonValueKind.Array || keyword.Value.EnumerateArray().Any(item => item.ValueKind != JsonValueKind.String))
                    {
                        issues.Add(ValueIssue(string.Empty, keyword.Name, "it must be an array of option names"));
                    }

                    break;
                case "additionalProperties":
                    if (keyword.Value.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                    {
                        issues.Add(ValueIssue(string.Empty, keyword.Name, "only true or false is supported"));
                    }

                    break;
                default:
                    issues.Add(OutsideIssue(string.Empty, keyword.Name));
                    break;
            }
        }

        return issues;
    }

    private static void CheckProperties(JsonElement properties, List<ScanSchemaIssue> issues)
    {
        if (properties.ValueKind != JsonValueKind.Object)
        {
            issues.Add(ValueIssue(string.Empty, "properties", "it must be an object that maps option names to schemas"));
            return;
        }

        foreach (var option in properties.EnumerateObject())
        {
            if (option.Value.ValueKind != JsonValueKind.Object)
            {
                issues.Add(ValueIssue("properties", option.Name, "the schema of an option must be a JSON object"));
                continue;
            }

            CheckOptionSchema(option.Value, "properties." + option.Name, issues);
        }
    }

    private static void CheckOptionSchema(JsonElement schema, string path, List<ScanSchemaIssue> issues)
    {
        foreach (var keyword in schema.EnumerateObject())
        {
            var value = keyword.Value;
            switch (keyword.Name)
            {
                case "type":
                    if (value.ValueKind != JsonValueKind.String || !ValueTypes.Contains(value.GetString()!))
                    {
                        issues.Add(ValueIssue(path, keyword.Name, $"it must be one of: {ValueTypeNames}"));
                    }

                    break;
                case "enum":
                    if (value.ValueKind != JsonValueKind.Array)
                    {
                        issues.Add(ValueIssue(path, keyword.Name, "it must be an array"));
                    }

                    break;
                case "minimum":
                case "maximum":
                    if (value.ValueKind != JsonValueKind.Number)
                    {
                        issues.Add(ValueIssue(path, keyword.Name, "it must be a number"));
                    }

                    break;
                case "minLength":
                case "maxLength":
                case "maxItems":
                    if (value.ValueKind != JsonValueKind.Number || !value.TryGetInt64(out var count) || count < 0)
                    {
                        issues.Add(ValueIssue(path, keyword.Name, "it must be a whole number of at least 0"));
                    }

                    break;
                case "pattern":
                    if (value.ValueKind != JsonValueKind.String)
                    {
                        issues.Add(ValueIssue(path, keyword.Name, "it must be a string"));
                    }

                    break;
                case "items":
                    if (value.ValueKind == JsonValueKind.Object)
                    {
                        CheckOptionSchema(value, path + ".items", issues);
                    }
                    else
                    {
                        issues.Add(ValueIssue(path, keyword.Name, "it must be a JSON object"));
                    }

                    break;
                default:
                    issues.Add(OutsideIssue(path, keyword.Name));
                    break;
            }
        }
    }

    private static ScanSchemaIssue OutsideIssue(string path, string keyword) =>
        new(path, keyword, "the keyword is outside the supported subset");

    private static ScanSchemaIssue ValueIssue(string path, string keyword, string reason) =>
        new(path, keyword, $"the value of the keyword is outside the supported subset: {reason}");

    private static bool IsOfType(string type, JsonElement value) => type switch
    {
        "object" => value.ValueKind == JsonValueKind.Object,
        "string" => value.ValueKind == JsonValueKind.String,
        "boolean" => value.ValueKind is JsonValueKind.True or JsonValueKind.False,
        "array" => value.ValueKind == JsonValueKind.Array,
        "number" => value.ValueKind == JsonValueKind.Number,
        "integer" => value.ValueKind == JsonValueKind.Number && IsWhole(value),
        _ => true,
    };

    // A number with no fraction is an integer, however it is written: 3, 3.0 and 1e2 are, 3.5 is not.
    private static bool IsWhole(JsonElement number)
    {
        if (number.TryGetInt64(out _))
        {
            return true;
        }

        if (number.TryGetDecimal(out var exact))
        {
            return decimal.Truncate(exact) == exact;
        }

        return number.TryGetDouble(out var approximate) && double.IsFinite(approximate) && Math.Floor(approximate) == approximate;
    }

    private static string? NumberViolation(JsonElement schema, JsonElement value)
    {
        if (schema.TryGetProperty("minimum", out var minimum) && minimum.ValueKind == JsonValueKind.Number && Compare(value, minimum) < 0)
        {
            return $"must be at least {minimum.GetRawText()}";
        }

        if (schema.TryGetProperty("maximum", out var maximum) && maximum.ValueKind == JsonValueKind.Number && Compare(value, maximum) > 0)
        {
            return $"must be at most {maximum.GetRawText()}";
        }

        return null;
    }

    private static string? StringViolation(JsonElement schema, string text)
    {
        if (schema.TryGetProperty("minLength", out var minLength) && minLength.TryGetInt64(out var least) && CountCharacters(text) < least)
        {
            return $"must be at least {minLength.GetRawText()} characters";
        }

        if (schema.TryGetProperty("maxLength", out var maxLength) && maxLength.TryGetInt64(out var most) && CountCharacters(text) > most)
        {
            return $"must be at most {maxLength.GetRawText()} characters";
        }

        if (schema.TryGetProperty("pattern", out var pattern) && pattern.ValueKind == JsonValueKind.String && !Matches(pattern.GetString()!, text))
        {
            return "must match the required pattern";
        }

        return null;
    }

    private static string? ArrayViolation(JsonElement schema, JsonElement items)
    {
        if (schema.TryGetProperty("maxItems", out var maxItems) && maxItems.TryGetInt64(out var most) && items.GetArrayLength() > most)
        {
            return $"must have at most {maxItems.GetRawText()} items";
        }

        if (schema.TryGetProperty("items", out var itemSchema) && itemSchema.ValueKind == JsonValueKind.Object)
        {
            foreach (var item in items.EnumerateArray())
            {
                if (Violation(itemSchema, item) is { } rule)
                {
                    return rule;
                }
            }
        }

        return null;
    }

    // Characters are Unicode code points, as JSON Schema counts them, and not UTF-16 units.
    private static int CountCharacters(string text)
    {
        var count = 0;
        foreach (var _ in text.EnumerateRunes())
        {
            count++;
        }

        return count;
    }

    private static string Show(JsonElement member) =>
        member.ValueKind == JsonValueKind.String ? member.GetString()! : member.GetRawText();

    private static double AsDouble(JsonElement number) =>
        number.TryGetDouble(out var value)
            ? value
            : number.GetRawText().StartsWith('-') ? double.NegativeInfinity : double.PositiveInfinity;

    private static int Compare(JsonElement left, JsonElement right) =>
        left.TryGetDecimal(out var leftExact) && right.TryGetDecimal(out var rightExact)
            ? leftExact.CompareTo(rightExact)
            : AsDouble(left).CompareTo(AsDouble(right));

    private static bool JsonEquals(JsonElement left, JsonElement right)
    {
        if (left.ValueKind != right.ValueKind)
        {
            return false;
        }

        return left.ValueKind switch
        {
            JsonValueKind.String => string.Equals(left.GetString(), right.GetString(), StringComparison.Ordinal),
            JsonValueKind.Number => Compare(left, right) == 0,
            JsonValueKind.Array => left.GetArrayLength() == right.GetArrayLength() && left.EnumerateArray().Zip(right.EnumerateArray()).All(pair => JsonEquals(pair.First, pair.Second)),
            JsonValueKind.Object => left.EnumerateObject().Count() == right.EnumerateObject().Count()
                && left.EnumerateObject().All(property => right.TryGetProperty(property.Name, out var other) && JsonEquals(property.Value, other)),
            _ => true,
        };
    }

    /// <summary>
    /// A match as an ECMAScript pattern would make it, which is what JSON Schema means: the digit and word classes are ASCII,
    /// the match is case sensitive, and <c>$</c> is the end of the text and not also the place before a final line feed. A
    /// pattern that is not valid, or that takes longer than <see cref="PatternTimeout"/>, matches nothing.
    /// </summary>
    private static bool Matches(string pattern, string text)
    {
        try
        {
            return Regex.IsMatch(text, EndOfTextAnchors(pattern), RegexOptions.ECMAScript, PatternTimeout);
        }
        catch (RegexMatchTimeoutException)
        {
            return false;
        }
        catch (ArgumentException)
        {
            return false;
        }
    }

    // .NET's $ also matches before a final line feed; \z does not. Only a $ outside a character class and not escaped is the anchor.
    private static string EndOfTextAnchors(string pattern)
    {
        var builder = new StringBuilder(pattern.Length + 2);
        var inClass = false;
        for (var index = 0; index < pattern.Length; index++)
        {
            var character = pattern[index];
            if (character == '\\' && index + 1 < pattern.Length)
            {
                builder.Append(character).Append(pattern[++index]);
            }
            else if (inClass)
            {
                inClass = character != ']';
                builder.Append(character);
            }
            else if (character == '[')
            {
                inClass = true;
                builder.Append(character);
            }
            else if (character == '$')
            {
                builder.Append("\\z");
            }
            else
            {
                builder.Append(character);
            }
        }

        return builder.ToString();
    }
}
