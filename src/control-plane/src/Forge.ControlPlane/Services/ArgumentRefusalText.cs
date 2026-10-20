namespace Forge.ControlPlane.Services;

/// <summary>
/// What a caller reads of an <see cref="ArgumentException"/>: the service's own words, without what the framework adds
/// for a developer. <see cref="ServiceErrors.MessageOf"/> is the way in.
/// </summary>
/// <remarks>
/// <para>
/// When the exception has a parameter name the framework appends <c> (Parameter 'size')</c> to its message, and an
/// <see cref="ArgumentOutOfRangeException"/> with an actual value adds a second line, <c>Actual value was 0.</c>, written
/// in the current culture. Both are removed, and only from the end where the framework put them, so a message that
/// happens to contain the same words elsewhere is left alone. A service's message must therefore say what is wrong
/// with which value itself; the suffix is never shown.
/// </para>
/// <para>
/// The framework's own generic wording for a guard clause says that a value is wrong but not which one: the suffix
/// did that. Without it the text would say nothing useful, so it names the argument instead (<c>name is required.</c>).
/// </para>
/// </remarks>
internal static class ArgumentRefusalText
{
    // The framework's wording when a guard clause (ThrowIfNull, ThrowIfNullOrEmpty, ThrowIfNullOrWhiteSpace) or an
    // exception built without a message of its own refuses a value. The tests call the real guard clauses, so a change
    // in the wording fails them rather than reaching a caller.
    private const string NullText = "Value cannot be null.";
    private const string EmptyText = "The value cannot be an empty string.";
    private const string BlankText = "The value cannot be an empty string or composed entirely of whitespace.";
    private const string OutOfRangeText = "Specified argument was out of the range of valid values.";

    public static string Of(ArgumentException exception)
    {
        var text = exception.Message;
        if (exception is ArgumentOutOfRangeException { ActualValue: { } actual })
        {
            text = WithoutEnding(text, Environment.NewLine + "Actual value was " + actual + ".");
        }

        if (exception.ParamName is not { Length: > 0 } parameter)
        {
            return text;
        }

        text = WithoutEnding(text, $" (Parameter '{parameter}')");
        return text switch
        {
            NullText or EmptyText or BlankText => $"{parameter} is required.",
            OutOfRangeText => $"{parameter} is out of range.",
            _ => text,
        };
    }

    private static string WithoutEnding(string text, string ending) =>
        text.EndsWith(ending, StringComparison.Ordinal) ? text[..^ending.Length] : text;
}
