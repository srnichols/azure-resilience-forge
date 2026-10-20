using System.Runtime.CompilerServices;
using Azure.Core;
using Azure.Identity;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>Skips the test when a developer has chosen their own Azure credential chain, or opted in to a test that reaches Azure.</summary>
public sealed class OfflineOnlyFactAttribute : FactAttribute
{
    public OfflineOnlyFactAttribute(
        [CallerFilePath] string? sourceFilePath = null,
        [CallerLineNumber] int sourceLineNumber = -1)
        : base(sourceFilePath, sourceLineNumber)
    {
        if (!AzureCredentialsOffline.Applied)
        {
            Skip = "A real Azure credential chain is in use (AZURE_TOKEN_CREDENTIALS, COSMOS_ENDPOINT or MANIFEST_SEAL_STORAGE_URL is set).";
        }
    }
}

/// <summary>
/// No test can get an Azure token (<see cref="AzureCredentialsOffline"/>). The chain is the one credential that is never
/// available here, so a test host that asks for a token fails at once, instead of starting <c>az</c>, PowerShell or
/// azd, or waiting on the instance metadata endpoint. The failure names each credential the chain tried, so this also
/// fails on a machine with no sign-in when the chain is wider than it should be.
/// </summary>
public sealed class AzureCredentialsOfflineTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [OfflineOnlyFact]
    public async Task TheTestProcess_CantGetAnAzureToken_AndTriesOnlyTheOfflineCredential()
    {
        var credential = new DefaultAzureCredential();

        var refusal = await Assert.ThrowsAnyAsync<AuthenticationFailedException>(
            () => credential.GetTokenAsync(new TokenRequestContext(["https://management.azure.com/.default"]), Ct).AsTask());

        Assert.Contains(AzureCredentialsOffline.Offline, refusal.Message, StringComparison.Ordinal);
        string[] startsAProcessOrWaitsOnANetwork =
        [
            "AzureCliCredential", "AzurePowerShellCredential", "AzureDeveloperCliCredential",
            "ManagedIdentityCredential", "VisualStudioCredential", "InteractiveBrowserCredential",
        ];
        foreach (var credentialName in startsAProcessOrWaitsOnANetwork)
        {
            Assert.DoesNotContain(credentialName, refusal.Message, StringComparison.Ordinal);
        }
    }
}
