using System.Diagnostics;
using System.Text.Json;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The in-house option validator: a closed subset of JSON Schema, evaluated in code, that checks
/// the options of a scan entry against the descriptor's <c>options.schema</c>. Each keyword of the subset has rows that
/// pass and rows that fail, and the failing rows pin the exact rule text, which is the closed list the validation contract defines.
/// </summary>
public sealed class ScanOptionValidatorTests
{
    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    // ----- type -----

    [Theory]
    [InlineData("""{"type":"string"}""", "\"a\"", null)]
    [InlineData("""{"type":"string"}""", "1", "must be of type string")]
    [InlineData("""{"type":"string"}""", "null", "must be of type string")]
    [InlineData("""{"type":"string"}""", "[\"a\"]", "must be of type string")]
    [InlineData("""{"type":"integer"}""", "3", null)]
    [InlineData("""{"type":"integer"}""", "-3", null)]
    [InlineData("""{"type":"integer"}""", "3.0", null)]
    [InlineData("""{"type":"integer"}""", "1e2", null)]
    [InlineData("""{"type":"integer"}""", "99999999999999999999999", null)]
    [InlineData("""{"type":"integer"}""", "3.5", "must be of type integer")]
    [InlineData("""{"type":"integer"}""", "1e-2", "must be of type integer")]
    [InlineData("""{"type":"integer"}""", "\"3\"", "must be of type integer")]
    [InlineData("""{"type":"integer"}""", "true", "must be of type integer")]
    [InlineData("""{"type":"number"}""", "3", null)]
    [InlineData("""{"type":"number"}""", "-0.5", null)]
    [InlineData("""{"type":"number"}""", "1e400", null)]
    [InlineData("""{"type":"number"}""", "\"3\"", "must be of type number")]
    [InlineData("""{"type":"number"}""", "false", "must be of type number")]
    [InlineData("""{"type":"boolean"}""", "true", null)]
    [InlineData("""{"type":"boolean"}""", "false", null)]
    [InlineData("""{"type":"boolean"}""", "\"true\"", "must be of type boolean")]
    [InlineData("""{"type":"boolean"}""", "1", "must be of type boolean")]
    [InlineData("""{"type":"array"}""", "[]", null)]
    [InlineData("""{"type":"array"}""", "{}", "must be of type array")]
    [InlineData("""{"type":"object"}""", "{}", null)]
    [InlineData("""{"type":"object"}""", "[]", "must be of type object")]
    [InlineData("""{}""", "{\"anything\":[1,\"x\",null]}", null)]
    public void Violation_Type(string schema, string value, string? expected) =>
        Assert.Equal(expected, ScanOptionValidator.Violation(Json(schema), Json(value)));

    // ----- enum -----

    [Theory]
    [InlineData("""{"enum":["a","b"]}""", "\"a\"", null)]
    [InlineData("""{"enum":["a","b"]}""", "\"b\"", null)]
    [InlineData("""{"enum":["a","b"]}""", "\"c\"", "must be one of: a, b")]
    [InlineData("""{"enum":["a","b"]}""", "\"A\"", "must be one of: a, b")]
    [InlineData("""{"enum":["a","b"]}""", "1", "must be one of: a, b")]
    [InlineData("""{"enum":[1,2.5]}""", "2.5", null)]
    [InlineData("""{"enum":[1,2.5]}""", "1.0", null)]
    [InlineData("""{"enum":[1,2.5]}""", "\"1\"", "must be one of: 1, 2.5")]
    [InlineData("""{"enum":[true,null]}""", "null", null)]
    [InlineData("""{"enum":[true,null]}""", "false", "must be one of: true, null")]
    [InlineData("""{"type":"string","enum":["a"]}""", "1", "must be of type string")]
    public void Violation_Enum(string schema, string value, string? expected) =>
        Assert.Equal(expected, ScanOptionValidator.Violation(Json(schema), Json(value)));

    // ----- minimum and maximum -----

    [Theory]
    [InlineData("""{"type":"number","minimum":1}""", "1", null)]
    [InlineData("""{"type":"number","minimum":1}""", "100", null)]
    [InlineData("""{"type":"number","minimum":1}""", "0.99", "must be at least 1")]
    [InlineData("""{"type":"integer","minimum":1}""", "0", "must be at least 1")]
    [InlineData("""{"minimum":-5}""", "-5.1", "must be at least -5")]
    [InlineData("""{"minimum":0.5}""", "0.25", "must be at least 0.5")]
    [InlineData("""{"minimum":1}""", "\"0\"", null)]
    [InlineData("""{"minimum":1}""", "-1e400", "must be at least 1")]
    [InlineData("""{"type":"number","maximum":10}""", "10", null)]
    [InlineData("""{"type":"number","maximum":10}""", "-3", null)]
    [InlineData("""{"type":"number","maximum":10}""", "10.01", "must be at most 10")]
    [InlineData("""{"type":"integer","maximum":480}""", "481", "must be at most 480")]
    [InlineData("""{"maximum":10}""", "1e400", "must be at most 10")]
    [InlineData("""{"maximum":10}""", "\"99\"", null)]
    [InlineData("""{"minimum":1,"maximum":10}""", "0", "must be at least 1")]
    [InlineData("""{"minimum":1,"maximum":10}""", "11", "must be at most 10")]
    [InlineData("""{"minimum":1,"maximum":10}""", "5", null)]
    public void Violation_MinimumAndMaximum(string schema, string value, string? expected) =>
        Assert.Equal(expected, ScanOptionValidator.Violation(Json(schema), Json(value)));

    // ----- minLength and maxLength: counted in characters (code points), not UTF-16 units -----

    [Theory]
    [InlineData("""{"minLength":2}""", "\"ab\"", null)]
    [InlineData("""{"minLength":2}""", "\"a\"", "must be at least 2 characters")]
    [InlineData("""{"minLength":1}""", "\"\"", "must be at least 1 characters")]
    [InlineData("""{"minLength":2}""", "1", null)]
    [InlineData("""{"maxLength":3}""", "\"abc\"", null)]
    [InlineData("""{"maxLength":3}""", "\"abcd\"", "must be at most 3 characters")]
    [InlineData("""{"maxLength":1}""", "\"\\ud83d\\ude00\"", null)]
    [InlineData("""{"maxLength":1}""", "\"\\ud83d\\ude00\\ud83d\\ude00\"", "must be at most 1 characters")]
    [InlineData("""{"minLength":2}""", "\"\\ud83d\\ude00\"", "must be at least 2 characters")]
    public void Violation_Length(string schema, string value, string? expected) =>
        Assert.Equal(expected, ScanOptionValidator.Violation(Json(schema), Json(value)));

    // ----- pattern: strict, like an ECMAScript pattern, whatever .NET would do -----

    [Theory]
    [InlineData("""{"pattern":"^[a-z]+$"}""", "\"abc\"", null)]
    [InlineData("""{"pattern":"^[a-z]+$"}""", "\"ab1\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^[a-z]+$"}""", "\"ABC\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^[a-z]+$"}""", "\"abc\\n\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^[a-z]+\\z"}""", "\"abc\\n\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^\\d+$"}""", "\"123\"", null)]
    [InlineData("""{"pattern":"^\\d+$"}""", "\"\\u0661\\u0662\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^[0-9]+$"}""", "\"\\u0661\"", "must match the required pattern")]
    [InlineData("""{"pattern":"abc"}""", "\"xxabcxx\"", null)]
    [InlineData("""{"pattern":"abc"}""", "\"xxabxcxx\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^a\\$"}""", "\"a$\"", null)]
    [InlineData("""{"pattern":"^[$]+"}""", "\"$$\"", null)]
    [InlineData("""{"pattern":"^a$"}""", "\"a\\nb\"", "must match the required pattern")]
    [InlineData("""{"pattern":"^a$"}""", "1", null)]
    [InlineData("""{"pattern":"("}""", "\"a\"", "must match the required pattern")]
    public void Violation_Pattern(string schema, string value, string? expected) =>
        Assert.Equal(expected, ScanOptionValidator.Violation(Json(schema), Json(value)));

    [Fact]
    public void Violation_PatternThatBacktracksCatastrophically_IsRefusedWithinTheTimeoutInsteadOfHanging()
    {
        var schema = Json("""{"pattern":"^(a+)+$"}""");
        var value = Json("\"" + new string('a', 60) + "!\"");

        var clock = Stopwatch.StartNew();
        var rule = ScanOptionValidator.Violation(schema, value);
        clock.Stop();

        Assert.Equal("must match the required pattern", rule);
        Assert.True(clock.Elapsed < TimeSpan.FromSeconds(10), $"The match took {clock.Elapsed.TotalSeconds:N1} s; the timeout is {ScanOptionValidator.PatternTimeout.TotalSeconds:N0} s.");
    }

    [Fact]
    public void PatternTimeout_IsOneSecond() =>
        Assert.Equal(TimeSpan.FromSeconds(1), ScanOptionValidator.PatternTimeout);

    // ----- items and maxItems -----

    [Theory]
    [InlineData("""{"type":"array","items":{"type":"string"}}""", "[\"a\",\"b\"]", null)]
    [InlineData("""{"type":"array","items":{"type":"string"}}""", "[]", null)]
    [InlineData("""{"type":"array","items":{"type":"string"}}""", "[\"a\",1]", "must be of type string")]
    [InlineData("""{"items":{"type":"integer","minimum":1}}""", "[1,0]", "must be at least 1")]
    [InlineData("""{"items":{"enum":["x","y"]}}""", "[\"x\",\"z\"]", "must be one of: x, y")]
    [InlineData("""{"items":{"type":"string"}}""", "\"not an array\"", null)]
    [InlineData("""{"items":{"items":{"type":"integer"}}}""", "[[1],[\"a\"]]", "must be of type integer")]
    [InlineData("""{"maxItems":2}""", "[1,2]", null)]
    [InlineData("""{"maxItems":2}""", "[]", null)]
    [InlineData("""{"maxItems":2}""", "[1,2,3]", "must have at most 2 items")]
    [InlineData("""{"maxItems":2}""", "\"abc\"", null)]
    [InlineData("""{"maxItems":1,"items":{"type":"string"}}""", "[1,2]", "must have at most 1 items")]
    public void Violation_Items(string schema, string value, string? expected) =>
        Assert.Equal(expected, ScanOptionValidator.Violation(Json(schema), Json(value)));

    [Fact]
    public void Violation_ReportsOneRulePerValue_InTheOrderTypeEnumRangeLengthPatternItems()
    {
        var schema = Json("""{"type":"integer","enum":[5],"minimum":10,"maximum":0}""");

        Assert.Equal("must be of type integer", ScanOptionValidator.Violation(schema, Json("\"x\"")));
        Assert.Equal("must be one of: 5", ScanOptionValidator.Violation(schema, Json("6")));
        Assert.Equal("must be at least 10", ScanOptionValidator.Violation(schema, Json("5")));
    }

    // ----- the options of an entry: properties, required, additionalProperties:false -----

    private const string StorageSchema = """
        {"type":"object","additionalProperties":false,"required":["timeoutMinutes"],"properties":{
          "maxScanGb":{"type":"number","minimum":1,"maximum":10000},
          "remediation":{"enum":["none"]},
          "timeoutMinutes":{"type":"integer","minimum":1,"maximum":480}}}
        """;

    private const string StorageDefaults = """{"maxScanGb":500,"remediation":"none","timeoutMinutes":30}""";

    private static ScanOptionCheck Check(string schema, string defaults, string? overrides) =>
        ScanOptionValidator.Check(Json(schema), Json(defaults), overrides is null ? null : Json(overrides));

    [Fact]
    public void Check_NoOverrides_ReturnsTheDefaultsInOrdinalOrder()
    {
        var check = Check(StorageSchema, StorageDefaults, null);

        Assert.Empty(check.Problems);
        Assert.Equal(["maxScanGb", "remediation", "timeoutMinutes"], check.Options.Keys);
        Assert.Equal(500, check.Options["maxScanGb"].GetInt32());
    }

    [Fact]
    public void Check_ValidOverrides_ReplaceTheDefaultsAndKeepTheOthers()
    {
        var check = Check(StorageSchema, StorageDefaults, """{"timeoutMinutes":45,"maxScanGb":100.5}""");

        Assert.Empty(check.Problems);
        Assert.Equal(45, check.Options["timeoutMinutes"].GetInt32());
        Assert.Equal(100.5, check.Options["maxScanGb"].GetDouble());
        Assert.Equal("none", check.Options["remediation"].GetString());
    }

    [Fact]
    public void Check_AnUnknownOption_IsRefusedWhenTheSchemaIsClosed()
    {
        var check = Check(StorageSchema, StorageDefaults, """{"nope":1}""");

        var problem = Assert.Single(check.Problems);
        Assert.Equal((ScanOptionProblemKind.Unknown, "nope", (string?)null), (problem.Kind, problem.Name, problem.Rule));
        Assert.False(check.Options.ContainsKey("nope"));
    }

    [Theory]
    [InlineData("""{"type":"object","properties":{"a":{"type":"integer"}}}""")]
    [InlineData("""{"type":"object","additionalProperties":true,"properties":{"a":{"type":"integer"}}}""")]
    public void Check_AnUnknownOption_IsKeptWhenTheSchemaIsOpen(string schema)
    {
        var check = Check(schema, """{"a":1}""", """{"other":"x"}""");

        Assert.Empty(check.Problems);
        Assert.Equal("x", check.Options["other"].GetString());
    }

    [Fact]
    public void Check_WithoutProperties_AClosedSchemaRefusesEveryOption()
    {
        var check = Check("""{"type":"object","additionalProperties":false}""", "{}", """{"a":1,"b":2}""");

        Assert.Equal(["a", "b"], check.Problems.Select(problem => problem.Name));
        Assert.All(check.Problems, problem => Assert.Equal(ScanOptionProblemKind.Unknown, problem.Kind));
    }

    [Fact]
    public void Check_AnInvalidValue_IsReportedWithItsRuleAndIsNotMerged()
    {
        var check = Check(StorageSchema, StorageDefaults, """{"maxScanGb":0}""");

        var problem = Assert.Single(check.Problems);
        Assert.Equal((ScanOptionProblemKind.Invalid, "maxScanGb", "must be at least 1"), (problem.Kind, problem.Name, problem.Rule));
        Assert.Equal(500, check.Options["maxScanGb"].GetInt32());
    }

    [Fact]
    public void Check_ARequiredOptionNobodySet_IsReported_AndADefaultSatisfiesIt()
    {
        var withoutDefault = Check(StorageSchema, """{"maxScanGb":500}""", null);
        var problem = Assert.Single(withoutDefault.Problems);
        Assert.Equal((ScanOptionProblemKind.Required, "timeoutMinutes", (string?)null), (problem.Kind, problem.Name, problem.Rule));

        Assert.Empty(Check(StorageSchema, StorageDefaults, null).Problems);
    }

    [Fact]
    public void Check_AnInvalidOverrideOfARequiredOption_FallsBackToItsDefaultAndReportsOnlyTheInvalidValue()
    {
        var check = Check(StorageSchema, StorageDefaults, """{"timeoutMinutes":0}""");

        var problem = Assert.Single(check.Problems);
        Assert.Equal(ScanOptionProblemKind.Invalid, problem.Kind);
        Assert.Equal(30, check.Options["timeoutMinutes"].GetInt32());
    }

    [Fact]
    public void Check_ReportsTheOverridesInOrdinalOrder()
    {
        const string schema = """
            {"type":"object","additionalProperties":false,"properties":{"mid":{"type":"integer"}}}
            """;

        var check = Check(schema, "{}", """{"mid":"x","unknown2":1,"Unknown1":1}""");

        Assert.Equal(
            [("Unknown1", ScanOptionProblemKind.Unknown), ("mid", ScanOptionProblemKind.Invalid), ("unknown2", ScanOptionProblemKind.Unknown)],
            check.Problems.Select(problem => (problem.Name, problem.Kind)));
    }

    [Fact]
    public void Check_ReportsTheRequiredOptionsInOrdinalOrder_AfterTheOverrides()
    {
        const string schema = """
            {"type":"object","additionalProperties":false,"required":["zeta","Alpha","alpha"],"properties":{
              "Alpha":{"type":"integer"},"alpha":{"type":"integer"},"zeta":{"type":"integer"},"mid":{"type":"integer"}}}
            """;

        var check = Check(schema, "{}", """{"mid":"x"}""");

        Assert.Equal(
            [("mid", ScanOptionProblemKind.Invalid), ("Alpha", ScanOptionProblemKind.Required), ("alpha", ScanOptionProblemKind.Required), ("zeta", ScanOptionProblemKind.Required)],
            check.Problems.Select(problem => (problem.Name, problem.Kind)));
    }

    [Fact]
    public void Check_OptionNamesAreMatchedExactly()
    {
        var check = Check(StorageSchema, StorageDefaults, """{"MaxScanGb":5,"maxscangb":5}""");

        Assert.Equal(["MaxScanGb", "maxscangb"], check.Problems.Select(problem => problem.Name));
        Assert.All(check.Problems, problem => Assert.Equal(ScanOptionProblemKind.Unknown, problem.Kind));
    }

    // ----- the subset itself -----

    [Theory]
    [InlineData("""{"type":"object","additionalProperties":false,"required":["a"],"properties":{"a":{"type":"string","enum":["x"],"minLength":1,"maxLength":5,"pattern":"^x$"}}}""")]
    [InlineData("""{"type":"object","properties":{"n":{"type":"number","minimum":1,"maximum":9},"i":{"type":"integer"},"b":{"type":"boolean"},"o":{"type":"object"}}}""")]
    [InlineData("""{"type":"object","properties":{"l":{"type":"array","maxItems":3,"items":{"type":"string","maxLength":4,"items":{"type":"integer"}}}}}""")]
    [InlineData("""{"type":"object","additionalProperties":true}""")]
    [InlineData("""{}""")]
    public void UnsupportedKeywords_ASchemaWithinTheSubset_HasNone(string schema) =>
        Assert.Empty(ScanOptionValidator.UnsupportedKeywords(Json(schema)));

    [Theory]
    [InlineData("""{"type":"object","description":"x"}""", "", "description")]
    [InlineData("""{"type":"object","$schema":"https://json-schema.org/draft/2020-12/schema"}""", "", "$schema")]
    [InlineData("""{"type":"object","anyOf":[{}]}""", "", "anyOf")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"string","format":"uri"}}}""", "properties.a", "format")]
    [InlineData("""{"type":"object","properties":{"a":{"$ref":"#/$defs/x"}}}""", "properties.a", "$ref")]
    [InlineData("""{"type":"object","properties":{"a":{"const":1}}}""", "properties.a", "const")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"string","default":"x"}}}""", "properties.a", "default")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"string","allOf":[]}}}""", "properties.a", "allOf")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"object","properties":{"b":{"type":"string"}}}}}""", "properties.a", "properties")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"object","required":["b"]}}}""", "properties.a", "required")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"object","additionalProperties":false}}}""", "properties.a", "additionalProperties")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"array","items":{"type":"string","format":"uri"}}}}""", "properties.a.items", "format")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"integer","exclusiveMinimum":0}}}""", "properties.a", "exclusiveMinimum")]
    public void UnsupportedKeywords_AKeywordOutsideTheSubset_IsNamedWithItsPath(string schema, string path, string keyword)
    {
        var issue = Assert.Single(ScanOptionValidator.UnsupportedKeywords(Json(schema)));

        Assert.Equal((path, keyword), (issue.Path, issue.Keyword));
    }

    [Theory]
    [InlineData("""{"type":"array"}""", "type")]
    [InlineData("""{"type":"object","additionalProperties":{"type":"string"}}""", "additionalProperties")]
    [InlineData("""{"type":"object","required":"a"}""", "required")]
    [InlineData("""{"type":"object","required":[1]}""", "required")]
    [InlineData("""{"type":"object","properties":{"a":{"type":["string","null"]}}}""", "type")]
    [InlineData("""{"type":"object","properties":{"a":{"type":"date"}}}""", "type")]
    [InlineData("""{"type":"object","properties":{"a":{"minimum":"1"}}}""", "minimum")]
    [InlineData("""{"type":"object","properties":{"a":{"maximum":null}}}""", "maximum")]
    [InlineData("""{"type":"object","properties":{"a":{"minLength":-1}}}""", "minLength")]
    [InlineData("""{"type":"object","properties":{"a":{"maxLength":1.5}}}""", "maxLength")]
    [InlineData("""{"type":"object","properties":{"a":{"maxItems":"2"}}}""", "maxItems")]
    [InlineData("""{"type":"object","properties":{"a":{"pattern":1}}}""", "pattern")]
    [InlineData("""{"type":"object","properties":{"a":{"enum":"x"}}}""", "enum")]
    [InlineData("""{"type":"object","properties":{"a":{"items":[]}}}""", "items")]
    [InlineData("""{"type":"object","properties":["a"]}""", "properties")]
    [InlineData("""{"type":"object","properties":{"a":true}}""", "properties.a")]
    public void UnsupportedKeywords_AValueOutsideTheSubset_IsNamedByItsKeyword(string schema, string keyword)
    {
        var issue = Assert.Single(ScanOptionValidator.UnsupportedKeywords(Json(schema)));

        Assert.EndsWith(keyword, issue.Path.Length == 0 ? issue.Keyword : $"{issue.Path}.{issue.Keyword}", StringComparison.Ordinal);
        Assert.False(string.IsNullOrWhiteSpace(issue.Message));
    }

    [Fact]
    public void UnsupportedKeywords_AllIssuesAreListed_NotOnlyTheFirst()
    {
        var issues = ScanOptionValidator.UnsupportedKeywords(Json("""{"type":"object","title":"t","properties":{"a":{"format":"x","default":1}}}"""));

        Assert.Equal(["default", "format", "title"], issues.Select(issue => issue.Keyword).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void UnsupportedKeywords_ASchemaThatIsNotAnObject_IsOneIssue()
    {
        var issue = Assert.Single(ScanOptionValidator.UnsupportedKeywords(Json("[1]")));

        Assert.Equal(string.Empty, issue.Path);
    }
}
