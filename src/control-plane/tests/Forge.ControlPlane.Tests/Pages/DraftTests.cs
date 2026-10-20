using System.Text.Json;
using Forge.ControlPlane.Pages;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The drafts the Manifest Designer and the onboarding wizard keep in [PersistentState] properties, so a
/// paused or evicted circuit resumes with the user's work: they must round-trip through the JSON the
/// framework persists (web defaults).
/// </summary>
public sealed class DraftTests
{
    [Fact]
    public void ManifestDraft_StartsFromTheStarterYaml()
    {
        var draft = new ManifestDraft();

        Assert.Equal(ManifestDraft.StarterYaml, draft.Yaml);
        Assert.Empty(draft.Name);
        Assert.Empty(draft.CustomerId);
    }

    [Fact]
    public void OnboardingDraft_StartsOnTheFirstStepWithNoFrameworksSelected()
    {
        var draft = new OnboardingDraft();

        Assert.Equal(0, draft.Step);
        Assert.Equal("Silver", draft.Tier);
        Assert.Equal(7, draft.Compliance.Count);
        Assert.Empty(draft.SelectedCompliance());
    }

    [Fact]
    public void ManifestDraft_SurvivesThePersistedStateRoundTrip()
    {
        var draft = new ManifestDraft { CustomerId = "cust-001", Name = "Contoso recovery", Yaml = "recovery:\n  mode: full" };

        var restored = JsonSerializer.Deserialize<ManifestDraft>(JsonSerializer.Serialize(draft, JsonSerializerOptions.Web), JsonSerializerOptions.Web);

        Assert.Equivalent(draft, restored, strict: true);
    }

    [Fact]
    public void OnboardingDraft_SurvivesThePersistedStateRoundTrip()
    {
        var draft = new OnboardingDraft { Step = 2, Name = "Contoso", OwnerUpn = "jane@contoso.com", Tier = "Gold", Region = "westeurope" };
        draft.Compliance[1].Selected = true;

        var restored = JsonSerializer.Deserialize<OnboardingDraft>(JsonSerializer.Serialize(draft, JsonSerializerOptions.Web), JsonSerializerOptions.Web);

        Assert.Equivalent(draft, restored, strict: true);
        Assert.Equal(["ISO 27001"], restored!.SelectedCompliance());
    }
}
