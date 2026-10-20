namespace Forge.ControlPlane.Models;

/// <summary>
/// Parses an enum value a caller wrote by its name. <see cref="Enum.TryParse{TEnum}(string?, bool, out TEnum)"/>
/// also accepts a number, including one that names no member (<c>"99"</c>), a leading space, and a comma-separated
/// list (<c>"Bronze,Silver"</c> is the value 1, which is <c>Silver</c>), so a value from a caller needs this instead.
/// </summary>
public static class EnumNames
{
    /// <summary>Parses <paramref name="value"/> as the name of a member of <typeparamref name="TEnum"/>, ignoring case.</summary>
    /// <returns><see langword="true"/> when the value names a member.</returns>
    public static bool TryParse<TEnum>(string? value, out TEnum result)
        where TEnum : struct, Enum
    {
        // A name starts with a letter and holds no comma, so what Enum.TryParse accepts from here can only be one
        // member's name: not a number, and not a combination of values.
        result = default;
        return !string.IsNullOrEmpty(value)
            && char.IsLetter(value[0])
            && !value.Contains(',', StringComparison.Ordinal)
            && Enum.TryParse(value, ignoreCase: true, out result);
    }
}
