namespace Forge.ControlPlane.Services;

/// <summary>
/// Offline directory validator used when no Entra ID credential is available
/// (local development, the seeder CLI, unit tests). Performs no directory
/// lookup — the UPN has already passed format validation via
/// <see cref="CustomerValidation.NormalizeOwnerUpn"/> — and assumes it is valid.
/// </summary>
public sealed class PermissiveDirectoryValidator : IDirectoryValidator
{
    public Task<bool> UserExistsAsync(string userPrincipalName, CancellationToken ct = default)
        => Task.FromResult(true);
}
