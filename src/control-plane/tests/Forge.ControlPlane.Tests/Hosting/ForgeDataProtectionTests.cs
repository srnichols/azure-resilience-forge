using Azure.Core;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.AspNetCore.DataProtection.KeyManagement;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// The Data Protection key ring (ForgeDataProtection): one application name always; Blob Storage wrapped by
/// Key Vault when both settings are present; keys with the instance when neither is; a half or non-https
/// configuration stops the app at startup instead of silently keeping keys local.
/// </summary>
public sealed class ForgeDataProtectionTests
{
    private const string BlobUri = "https://stforgetest.blob.core.windows.net/dataprotection-keys/keys.xml";
    private const string KeyUri = "https://kv-forge-test.vault.azure.net/keys/dataprotection";

    [Fact]
    public void WithoutSettings_KeysStayWithTheInstance()
    {
        using var provider = Build([]);

        var keys = provider.GetRequiredService<IOptions<KeyManagementOptions>>().Value;
        Assert.Null(keys.XmlRepository);
        Assert.Null(keys.XmlEncryptor);
        Assert.Equal(ForgeDataProtection.ApplicationName,
            provider.GetRequiredService<IOptions<DataProtectionOptions>>().Value.ApplicationDiscriminator);
    }

    [Fact]
    public void WithBothSettings_KeysLiveInBlobStorage_WrappedByKeyVault()
    {
        using var provider = Build(new() { ["DataProtection:BlobUri"] = BlobUri, ["DataProtection:KeyUri"] = KeyUri });

        var keys = provider.GetRequiredService<IOptions<KeyManagementOptions>>().Value;
        Assert.Equal("AzureBlobXmlRepository", keys.XmlRepository?.GetType().Name);
        Assert.Equal("AzureKeyVaultXmlEncryptor", keys.XmlEncryptor?.GetType().Name);
    }

    [Theory]
    [InlineData("DataProtection:BlobUri", BlobUri)]
    [InlineData("DataProtection:KeyUri", KeyUri)]
    public void OneSettingWithoutTheOther_StopsStartup(string setting, string value)
    {
        var error = Assert.Throws<InvalidOperationException>(() => Build(new() { [setting] = value }));

        Assert.Contains("Set both DataProtection:BlobUri and DataProtection:KeyUri", error.Message);
    }

    [Fact]
    public void PlainHttpUri_StopsStartup()
    {
        var error = Assert.Throws<InvalidOperationException>(() =>
            Build(new() { ["DataProtection:BlobUri"] = BlobUri.Replace("https:", "http:", StringComparison.Ordinal), ["DataProtection:KeyUri"] = KeyUri }));

        Assert.Contains("DataProtection:BlobUri must be an absolute https URI", error.Message);
    }

    private static ServiceProvider Build(Dictionary<string, string?> settings)
    {
        var configuration = new ConfigurationBuilder().AddInMemoryCollection(settings).Build();
        var services = new ServiceCollection();
        services.AddLogging();
        services.AddForgeDataProtection(configuration, new UnusedCredential());
        return services.BuildServiceProvider();
    }

    // Registration and options mustn't contact Azure: the key ring is read on first use.
    private sealed class UnusedCredential : TokenCredential
    {
        public override AccessToken GetToken(TokenRequestContext requestContext, CancellationToken cancellationToken) =>
            throw new InvalidOperationException("No Azure call expected.");

        public override ValueTask<AccessToken> GetTokenAsync(TokenRequestContext requestContext, CancellationToken cancellationToken) =>
            throw new InvalidOperationException("No Azure call expected.");
    }
}
