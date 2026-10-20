namespace Forge.ControlPlane.Licensing;

/// <summary>What the Licenses page says about one recorded ApexCharts license.</summary>
/// <param name="Edition">The recorded edition.</param>
/// <param name="Label">A short name for the license, in plain English.</param>
/// <param name="Summary">What the recorded license means for this deployment.</param>
public sealed record ChartsLicenseStanding(ChartsLicenseEdition Edition, string Label, string Summary)
{
    /// <summary>Whether a paid license is recorded.</summary>
    public bool IsPaid => Edition != ChartsLicenseEdition.Community;

    /// <summary>Whether the page should offer the upgrade: only while the free license is the one recorded.</summary>
    public bool OffersUpgrade => !IsPaid;
}
