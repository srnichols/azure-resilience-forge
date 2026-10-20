using System.Buffers;
using System.Globalization;
using System.Text;

namespace Forge.ControlPlane.Components.Grid;

/// <summary>One CSV column: its header, and how to read a row's value for it.</summary>
/// <param name="Header">The column's header text.</param>
/// <param name="Value">Reads the column's value from a row; <see langword="null"/> writes an empty field.</param>
public sealed record CsvColumn<TItem>(string Header, Func<TItem, string?> Value);

/// <summary>
/// Builds CSV for downloads, as RFC 4180 describes it: comma-separated fields, CRLF line endings, and a field
/// that contains a comma, quote or line break wrapped in quotes, with its quotes doubled.
/// </summary>
public static class CsvExport
{
    // A spreadsheet runs a cell that starts with one of these as a formula, so text from the platform (a customer
    // name, say) could run in the spreadsheet of whoever opens the file: CSV injection (OWASP). Such a value is
    // written with a leading apostrophe, which keeps it text. Numbers such as -5 are left alone: they aren't formulas.
    private static readonly SearchValues<char> FormulaStart = SearchValues.Create("=+-@\t\r");
    private static readonly SearchValues<char> NeedsQuotes = SearchValues.Create(",\"\r\n");

    /// <summary>Returns a header line and one line per row, each ending in CRLF.</summary>
    public static string Build<TItem>(IEnumerable<TItem> rows, IReadOnlyList<CsvColumn<TItem>> columns)
    {
        ArgumentNullException.ThrowIfNull(rows);
        ArgumentNullException.ThrowIfNull(columns);

        var csv = new StringBuilder();
        AppendLine(csv, columns.Select(column => column.Header));
        foreach (var row in rows)
        {
            AppendLine(csv, columns.Select(column => column.Value(row)));
        }

        return csv.ToString();
    }

    /// <summary>Writes one value as a CSV field: guarded against formulas, then quoted if it has to be.</summary>
    public static string Field(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return string.Empty;
        }

        if (FormulaStart.Contains(value[0]) && !double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out _))
        {
            value = "'" + value;
        }

        return value.AsSpan().ContainsAny(NeedsQuotes)
            ? "\"" + value.Replace("\"", "\"\"", StringComparison.Ordinal) + "\""
            : value;
    }

    private static void AppendLine(StringBuilder csv, IEnumerable<string?> values) =>
        csv.AppendJoin(',', values.Select(Field)).Append("\r\n");
}
