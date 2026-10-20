using Forge.ControlPlane.Licensing;

namespace Forge.ControlPlane;

/// <summary>Settings bound from the <c>Forge</c> configuration section.</summary>
public sealed class ForgeOptions
{
    public const string SectionName = "Forge";

    /// <summary>
    /// Runs the portal as a self-contained public demo: in-memory sample data loaded from a demo
    /// scenario, every request signed in as a demo operator with the <c>platform.admin</c> role, and
    /// the scenario and brand pickers enabled. Off by default; on in Development through
    /// <c>appsettings.Development.json</c>, and opted into by the deployed demo (see ADR-023).
    /// Never allowed in the Production environment.
    /// </summary>
    public bool DemoMode { get; set; }

    /// <summary>Demo scenario loaded at startup when <see cref="DemoMode"/> is on. Default: <c>default</c>.</summary>
    public string Scenario { get; set; } = "default";

    /// <summary>Sign-in settings (<c>Forge:Auth</c>).</summary>
    public ForgeAuthOptions Auth { get; set; } = new();

    /// <summary>Licensing settings (<c>Forge:Licensing</c>): which license of the bundled charts library the deployment records.</summary>
    public ForgeLicensingOptions Licensing { get; set; } = new();

    /// <summary>
    /// Throws when the settings are unsafe for <paramref name="environment"/>: demo mode signs every
    /// visitor in as an administrator, so a Production deployment must never run it.
    /// </summary>
    public void EnsureAllowedIn(IHostEnvironment environment)
    {
        ArgumentNullException.ThrowIfNull(environment);
        if (DemoMode && environment.IsProduction())
        {
            throw new InvalidOperationException(
                "Forge:DemoMode signs every visitor in as platform.admin and must not be enabled in the "
                + "Production environment. See ADR-023 (public demo mode).");
        }
    }
}
