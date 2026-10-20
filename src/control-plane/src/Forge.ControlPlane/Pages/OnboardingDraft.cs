using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Pages;

/// <summary>
/// The customer onboarding wizard's answers and current step. The page keeps them in a [PersistentState]
/// property, so a paused or evicted circuit resumes on the same step with the answers intact.
/// </summary>
public sealed class OnboardingDraft
{
    private static readonly string[] ComplianceFrameworks =
        ["SOC 2 Type II", "ISO 27001", "HIPAA", "PCI-DSS", "FedRAMP", "DORA", "NIS2"];

    /// <summary>The wizard step the user is on (FluentWizard's Value).</summary>
    public int Step { get; set; }

    public string Name { get; set; } = string.Empty;

    public string Domain { get; set; } = string.Empty;

    public string OwnerUpn { get; set; } = string.Empty;

    public string DeploymentModel { get; set; } = "saas-managed";

    public string Tier { get; set; } = "Silver";

    public string Region { get; set; } = "eastus2";

    public string DataResidency { get; set; } = "us";

    public string Partner { get; set; } = PartnerKeys.Litware;

    public List<ComplianceChoice> Compliance { get; set; } =
        [.. ComplianceFrameworks.Select(name => new ComplianceChoice { Name = name })];

    public IEnumerable<string> SelectedCompliance() => Compliance.Where(c => c.Selected).Select(c => c.Name);
}

/// <summary>A compliance framework and whether the customer needs it.</summary>
public sealed class ComplianceChoice
{
    public string Name { get; set; } = string.Empty;

    public bool Selected { get; set; }
}
