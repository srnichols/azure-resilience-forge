namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The exceptions the framework's own guard clauses throw, made by calling those guard clauses. A test of how a
/// refusal reads then uses the framework's real wording and parameter name, not a copy of them that could drift.
/// </summary>
internal static class FrameworkGuards
{
    /// <summary>What <c>ArgumentNullException.ThrowIfNull</c> throws for a null argument called <paramref name="name"/>.</summary>
    public static ArgumentNullException Null(string name) =>
        Thrown<ArgumentNullException>(() => ArgumentNullException.ThrowIfNull((object?)null, name));

    /// <summary>What <c>ArgumentException.ThrowIfNullOrWhiteSpace</c> throws for text that is only spaces.</summary>
    public static ArgumentException Blank(string name) =>
        Thrown<ArgumentException>(() => ArgumentException.ThrowIfNullOrWhiteSpace("  ", name));

    /// <summary>What <c>ArgumentException.ThrowIfNullOrWhiteSpace</c> throws for a null argument: a null-argument exception.</summary>
    public static ArgumentException BlankButNull(string name) =>
        Thrown<ArgumentException>(() => ArgumentException.ThrowIfNullOrWhiteSpace(null, name));

    /// <summary>What <c>ArgumentException.ThrowIfNullOrEmpty</c> throws for an empty string.</summary>
    public static ArgumentException Empty(string name) =>
        Thrown<ArgumentException>(() => ArgumentException.ThrowIfNullOrEmpty(string.Empty, name));

    /// <summary>What <c>ArgumentOutOfRangeException.ThrowIfZero</c> throws for zero: a message that names the argument and the value.</summary>
    public static ArgumentOutOfRangeException Zero(string name) =>
        Thrown<ArgumentOutOfRangeException>(() => ArgumentOutOfRangeException.ThrowIfZero(0, name));

    /// <summary>What <c>ArgumentOutOfRangeException.ThrowIfGreaterThan</c> throws for a value over the limit.</summary>
    public static ArgumentOutOfRangeException TooBig(string name, int value, int limit) =>
        Thrown<ArgumentOutOfRangeException>(() => ArgumentOutOfRangeException.ThrowIfGreaterThan(value, limit, name));

    private static T Thrown<T>(Action guard)
        where T : Exception
    {
        try
        {
            guard();
        }
        catch (T exception)
        {
            return exception;
        }

        throw new InvalidOperationException($"The framework's guard clause didn't throw a {typeof(T).Name}.");
    }
}
