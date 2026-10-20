using System.Globalization;

namespace Forge.ControlPlane.Licensing;

/// <summary>
/// What the Licenses page says about the portal's charts library, in one place: which library and version Forge ships,
/// the license it is used under, how an administrator records a paid license, and where to buy one.
/// The summary reflects the terms at apexcharts.com/license as read on <see cref="TermsCheckedOn"/>, and ApexCharts can
/// change them. ApexCharts.js 4.x was MIT; 5.x and later are dual-licensed, so the summary is tied to the versions below:
/// ChartsLicenseTests fails when Blazor-ApexCharts or its bundled ApexCharts.js moves, until someone has re-read the
/// terms and updated these values.
/// </summary>
public static class ChartsLicense
{
    /// <summary>The charts library the portal draws with.</summary>
    public const string Library = "ApexCharts.js";

    /// <summary>The NuGet package (MIT) that brings the library into the app.</summary>
    public const string WrapperPackage = "Blazor-ApexCharts";

    /// <summary>The <see cref="WrapperPackage"/> version the summary was written for.</summary>
    public const string ReviewedWrapperVersion = "6.1.0";

    /// <summary>The <see cref="Library"/> version that <see cref="ReviewedWrapperVersion"/> bundles.</summary>
    public const string BundledVersion = "5.3.6";

    /// <summary>The revenue, budget or funding level at and above which ApexCharts requires a paid license, written the way ApexCharts writes it.</summary>
    public const string FreeThreshold = "$2 million USD";

    /// <summary>
    /// Who the free Community License is for. The Licenses page and the documentation use this phrase word for word, and
    /// ChartsLicenseTests keeps them in step. ApexCharts counts the whole group (the organization, its parent company,
    /// affiliates and entities under common control) and applies the same limit to non-profits and schools, which count
    /// their operating budget.
    /// </summary>
    public const string FreeEligibility =
        "organizations that, together with their parent company, affiliates and any entity under common control, are under "
        + FreeThreshold + " in annual revenue, operating budget, funding or equivalent financial resources (non-profits and schools included)";

    /// <summary>The configuration key that records the license (<c>Forge:Licensing:ChartsEdition</c>).</summary>
    public const string Setting = ForgeOptions.SectionName + ":Licensing:" + nameof(ForgeLicensingOptions.ChartsEdition);

    /// <summary>The same setting as the environment variable the Container App sets.</summary>
    public const string SettingEnvironmentVariable = ForgeOptions.SectionName + "__Licensing__" + nameof(ForgeLicensingOptions.ChartsEdition);

    /// <summary>The parameter of <c>control-plane.bicep</c> that sets <see cref="SettingEnvironmentVariable"/>.</summary>
    public const string BicepParameter = "chartsLicenseEdition";

    /// <summary>The day the terms at <see cref="TermsUrl"/> were last read against this summary.</summary>
    public static DateOnly TermsCheckedOn { get; } = new(2026, 10, 20);

    /// <summary><see cref="TermsCheckedOn"/> as the page and the documentation write it, for example <c>20 October 2026</c>.</summary>
    public static string TermsCheckedOnText => TermsCheckedOn.ToString("d MMMM yyyy", CultureInfo.InvariantCulture);

    /// <summary>ApexCharts' license terms: the Community, Commercial and OEM licenses side by side.</summary>
    public static Uri TermsUrl { get; } = new("https://apexcharts.com/license/");

    /// <summary>ApexCharts' plans and prices, where a paid license is bought.</summary>
    public static Uri PricingUrl { get; } = new("https://apexcharts.com/pricing/");

    /// <summary>What <paramref name="edition"/> means for a deployment that records it.</summary>
    /// <exception cref="ArgumentOutOfRangeException"><paramref name="edition"/> isn't one the enum defines.</exception>
    public static ChartsLicenseStanding Describe(ChartsLicenseEdition edition) => edition switch
    {
        ChartsLicenseEdition.Community => new(
            edition,
            "Community License (free)",
            "This deployment is recorded as using the free Community License. That holds only while you stay under "
            + "ApexCharts' free limit of " + FreeThreshold + ". At or above it, a paid license is required."),
        ChartsLicenseEdition.Commercial => new(
            edition,
            "Commercial license (paid)",
            "A paid ApexCharts Commercial license is recorded for this deployment, so there is nothing to upgrade."),
        ChartsLicenseEdition.Oem => new(
            edition,
            "OEM / Redistribution license (paid)",
            "A paid ApexCharts OEM / Redistribution license is recorded for this deployment. It covers shipping "
            + "ApexCharts inside a product or platform that other people use."),
        _ => throw new ArgumentOutOfRangeException(nameof(edition), edition, "No such ApexCharts license edition."),
    };
}
