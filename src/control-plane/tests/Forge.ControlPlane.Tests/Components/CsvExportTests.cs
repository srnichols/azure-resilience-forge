using Forge.ControlPlane.Components.Grid;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// CSV downloads follow RFC 4180 (CRLF lines; a field with a comma, quote or line break quoted, its quotes
/// doubled) and never hand a spreadsheet a formula: a value that starts like one is written as text.
/// </summary>
public sealed class CsvExportTests
{
    private sealed record Row(string Name, string? Note);

    private static readonly IReadOnlyList<CsvColumn<Row>> Columns = [new("Name", r => r.Name), new("Note", r => r.Note)];

    [Fact]
    public void Build_WritesAHeaderAndACrlfLinePerRow()
    {
        var csv = CsvExport.Build([new Row("Contoso", "gold"), new Row("Fabrikam", null)], Columns);

        Assert.Equal("Name,Note\r\nContoso,gold\r\nFabrikam,\r\n", csv);
    }

    [Fact]
    public void Build_WithNoRows_WritesTheHeaderOnly() =>
        Assert.Equal("Name,Note\r\n", CsvExport.Build([], Columns));

    [Theory]
    [InlineData("Contoso, Ltd", "\"Contoso, Ltd\"")]
    [InlineData("the \"gold\" tier", "\"the \"\"gold\"\" tier\"")]
    [InlineData("line one\nline two", "\"line one\nline two\"")]
    [InlineData("carriage\rreturn", "\"carriage\rreturn\"")]
    public void Field_QuotesAValueThatNeedsIt(string value, string expected) =>
        Assert.Equal(expected, CsvExport.Field(value));

    [Theory]
    [InlineData("=HYPERLINK(\"http://example.invalid\")", "\"'=HYPERLINK(\"\"http://example.invalid\"\")\"")]
    [InlineData("+1-555-0100", "'+1-555-0100")]
    [InlineData("-2+3", "'-2+3")]
    [InlineData("@SUM(A1)", "'@SUM(A1)")]
    [InlineData("\t=1+1", "'\t=1+1")]
    [InlineData("\r=1+1", "\"'\r=1+1\"")]
    public void Field_WritesAFormulaAsText(string value, string expected) =>
        Assert.Equal(expected, CsvExport.Field(value));

    [Theory]
    [InlineData("-5")]
    [InlineData("-12.5")]
    [InlineData("+3")]
    public void Field_LeavesANumberAlone(string value) =>
        Assert.Equal(value, CsvExport.Field(value));

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    public void Field_WritesNothingForNoValue(string? value) =>
        Assert.Equal(string.Empty, CsvExport.Field(value));
}
