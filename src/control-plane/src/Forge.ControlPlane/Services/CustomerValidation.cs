namespace Forge.ControlPlane.Services;

/// <summary>Shared input validation for customer records.</summary>
internal static class CustomerValidation
{
    /// <summary>The longest customer name accepted.</summary>
    public const int MaxNameLength = 200;

    /// <summary>Refuses a customer name that is longer than <see cref="MaxNameLength"/>; blank names are refused by the callers.</summary>
    /// <exception cref="ArgumentException">Thrown when the name is too long.</exception>
    public static void ValidateName(string name)
    {
        if (name.Length > MaxNameLength)
            throw new ArgumentException($"Customer name is too long ({name.Length} characters; the most is {MaxNameLength}).", nameof(name));
    }

    /// <summary>
    /// Validates that <paramref name="ownerUpn"/> is a well-formed Entra ID
    /// User Principal Name (email-format login) and returns the trimmed value.
    /// </summary>
    /// <exception cref="ArgumentException">Thrown when the value is missing or not a valid UPN.</exception>
    public static string NormalizeOwnerUpn(string ownerUpn)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(ownerUpn);
        var trimmed = ownerUpn.Trim();
        if (!System.Net.Mail.MailAddress.TryCreate(trimmed, out _))
            throw new ArgumentException(
                $"Invalid owner UPN: '{ownerUpn}'. Must be a valid Entra ID user principal name (e.g. jane.doe@contoso.com).");
        return trimmed;
    }
}
