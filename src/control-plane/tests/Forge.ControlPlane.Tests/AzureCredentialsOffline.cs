using System.Runtime.CompilerServices;

namespace Forge.ControlPlane.Tests;

/// <summary>
/// Keeps the test process away from Azure. The app builds one <c>DefaultAzureCredential</c>, and each Azure client it
/// creates (Cosmos, Key Vault, Blob, Graph) asks it for a token the first time the client is used. On a developer machine
/// signed in to <c>az</c>, the chain's CLI step starts <c>az account get-access-token</c>, its PowerShell and azd steps
/// start those tools, and its managed-identity step probes the metadata endpoint. So a test host that touches an Azure
/// client can start processes and wait on a network; killed test hosts have left such processes spinning for hours. CI has
/// no sign-in, so it never showed there.
/// <para>
/// <c>AZURE_TOKEN_CREDENTIALS</c> narrows the chain to the one credential it names. <c>WorkloadIdentityCredential</c> needs
/// a federated token file that neither a developer machine nor a CI runner has, so a token request fails at once, with no
/// process started and no network call. The integration tests that are meant to reach Azure turn on with their variable
/// (<c>COSMOS_ENDPOINT</c>, <c>MANIFEST_SEAL_STORAGE_URL</c>), and a developer who sets <c>AZURE_TOKEN_CREDENTIALS</c>
/// themselves chose a chain; in both cases it is left alone.
/// </para>
/// </summary>
internal static class AzureCredentialsOffline
{
    internal const string Variable = "AZURE_TOKEN_CREDENTIALS";

    internal const string Offline = "WorkloadIdentityCredential";

    private static readonly string[] OptIns = ["COSMOS_ENDPOINT", "MANIFEST_SEAL_STORAGE_URL"];

    /// <summary>True when this process was restricted to the offline credential, false when a developer opted out.</summary>
    internal static bool Applied { get; private set; }

    [ModuleInitializer]
    internal static void Initialize()
    {
        var chosenByTheDeveloper = Environment.GetEnvironmentVariable(Variable) is { Length: > 0 };
        var wantsAzure = OptIns.Any(name => !string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable(name)));
        if (chosenByTheDeveloper || wantsAzure)
        {
            return;
        }

        Environment.SetEnvironmentVariable(Variable, Offline);
        Applied = true;
    }
}
