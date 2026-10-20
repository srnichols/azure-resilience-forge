namespace Forge.ControlPlane.Licensing;

/// <summary>
/// The ApexCharts license a deployment records for the charts the portal draws (<c>Forge:Licensing:ChartsEdition</c>).
/// Forge doesn't check it: the ApexCharts.js it bundles has no license key, so this is a record for administrators and
/// auditors, and what the Licenses page shows.
/// </summary>
public enum ChartsLicenseEdition
{
    /// <summary>The free Community License, for organizations under the free threshold. The default.</summary>
    Community = 0,

    /// <summary>A paid Commercial license, for organizations at or above the free threshold.</summary>
    Commercial,

    /// <summary>A paid OEM / Redistribution license, for shipping ApexCharts inside a product or platform that other people use.</summary>
    Oem,
}
