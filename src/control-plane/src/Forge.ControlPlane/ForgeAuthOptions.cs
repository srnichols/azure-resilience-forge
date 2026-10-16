namespace Forge.ControlPlane;

/// <summary>Sign-in settings bound from the <c>Forge:Auth</c> configuration section.</summary>
public sealed class ForgeAuthOptions
{
    /// <summary>
    /// The app runs behind Container Apps built-in authentication (Easy Auth), which signs people in
    /// and passes their identity to the app in the <c>X-MS-CLIENT-PRINCIPAL</c> header
    /// (<see cref="PlatformPrincipal"/>). In demo mode the portal then shows the signed-in user, with
    /// the demo roles, and a request without that identity is anonymous. Sign-out also ends the
    /// platform session. Off by default: without built-in authentication in front of the app, anyone
    /// could send the header.
    /// </summary>
    public bool PlatformSignIn { get; set; }
}
