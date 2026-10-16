namespace Forge.ControlPlane.Services;

/// <summary>
/// Validates that an owner principal exists in the Entra ID directory before it
/// can be assigned ownership of a customer — mirroring Azure RBAC, which only
/// permits role assignment to a principal that resolves in the directory.
/// </summary>
public interface IDirectoryValidator
{
    /// <summary>
    /// Returns <c>true</c> if a user with the given UPN exists in the tenant.
    /// </summary>
    /// <param name="userPrincipalName">Entra ID user principal name (login).</param>
    /// <param name="ct">Cancellation token.</param>
    Task<bool> UserExistsAsync(string userPrincipalName, CancellationToken ct = default);
}
