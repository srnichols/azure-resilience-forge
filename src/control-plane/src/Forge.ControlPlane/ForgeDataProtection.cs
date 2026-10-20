using Azure.Core;
using Microsoft.AspNetCore.DataProtection;

namespace Forge.ControlPlane;

/// <summary>
/// The Data Protection key ring, which protects antiforgery tokens, sign-in cookies, OIDC
/// correlation and the state Blazor persists for prerendering and paused circuits.
/// </summary>
/// <remarks>
/// With <see cref="ForgeDataProtectionOptions.BlobUri"/> and <see cref="ForgeDataProtectionOptions.KeyUri"/>
/// set, every replica and revision shares one key ring in Blob Storage, wrapped by a Key Vault key.
/// Without them the keys live and die with the container, so protected data doesn't survive a restart
/// or a deployment, and needs sticky sessions to work across replicas. The deployed demo runs that way:
/// its storage account and Key Vault are private, and the Container Apps environment has no VNet yet.
/// </remarks>
public static class ForgeDataProtection
{
    /// <summary>Fixed, so a deployment path change can't silently start a second key ring.</summary>
    public const string ApplicationName = "Forge.ControlPlane";

    public static IDataProtectionBuilder AddForgeDataProtection(
        this IServiceCollection services, IConfiguration configuration, TokenCredential credential)
    {
        ArgumentNullException.ThrowIfNull(configuration);
        ArgumentNullException.ThrowIfNull(credential);

        var options = configuration.GetSection(ForgeDataProtectionOptions.SectionName).Get<ForgeDataProtectionOptions>()
            ?? new ForgeDataProtectionOptions();
        options.Validate();

        var builder = services.AddDataProtection().SetApplicationName(ApplicationName);
        if (options.PersistsKeys)
        {
            builder.PersistKeysToAzureBlobStorage(options.BlobUri!, credential)
                .ProtectKeysWithAzureKeyVault(options.KeyUri!, credential);
        }

        return builder;
    }
}

/// <summary>Where the shared key ring lives (configuration section <c>DataProtection</c>).</summary>
public sealed class ForgeDataProtectionOptions
{
    public const string SectionName = "DataProtection";

    /// <summary>The key ring blob, for example <c>https://{account}.blob.core.windows.net/dataprotection-keys/keys.xml</c>.</summary>
    public Uri? BlobUri { get; set; }

    /// <summary>The Key Vault key that wraps the key ring, for example <c>https://{vault}.vault.azure.net/keys/dataprotection</c>.</summary>
    public Uri? KeyUri { get; set; }

    public bool PersistsKeys => BlobUri is not null && KeyUri is not null;

    /// <summary>Both settings or neither: a key ring in Blob Storage is always wrapped by Key Vault.</summary>
    public void Validate()
    {
        if ((BlobUri is null) != (KeyUri is null))
        {
            throw new InvalidOperationException(
                $"Set both {SectionName}:BlobUri and {SectionName}:KeyUri to share the Data Protection key ring, or neither to keep keys with each instance.");
        }

        EnsureAbsoluteHttps(nameof(BlobUri), BlobUri);
        EnsureAbsoluteHttps(nameof(KeyUri), KeyUri);

        static void EnsureAbsoluteHttps(string name, Uri? uri)
        {
            if (uri is not null && (!uri.IsAbsoluteUri || uri.Scheme != Uri.UriSchemeHttps))
            {
                throw new InvalidOperationException($"{SectionName}:{name} must be an absolute https URI.");
            }
        }
    }
}
