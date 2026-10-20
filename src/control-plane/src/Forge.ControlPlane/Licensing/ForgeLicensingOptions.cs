namespace Forge.ControlPlane.Licensing;

/// <summary>Licensing settings bound from the <c>Forge:Licensing</c> configuration section.</summary>
public sealed class ForgeLicensingOptions
{
    /// <summary>The ApexCharts license this deployment records. Default: <see cref="ChartsLicenseEdition.Community"/>.</summary>
    public ChartsLicenseEdition ChartsEdition { get; set; } = ChartsLicenseEdition.Community;

    /// <summary>
    /// Throws when <see cref="ChartsEdition"/> is a number no edition stands for. The configuration binder already
    /// refuses an unknown name, but it accepts any number, and the Licenses page couldn't describe one.
    /// </summary>
    public void EnsureValid()
    {
        if (!Enum.IsDefined(ChartsEdition))
        {
            throw new InvalidOperationException(
                $"{ChartsLicense.Setting} must be one of {string.Join(", ", Enum.GetNames<ChartsLicenseEdition>())}, not '{(int)ChartsEdition}'.");
        }
    }
}
