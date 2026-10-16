namespace Forge.ControlPlane.Models;

/// <summary>
/// Where a clean-room session is in its life. Stored on <see cref="CleanRoomSession"/> and shown by the Clean Room
/// and DR Reports pages.
/// </summary>
public static class CleanRoomStatus
{
    /// <summary>Being set up.</summary>
    public const string Activating = "activating";

    /// <summary>Running; the integrity checks haven't been attested yet.</summary>
    public const string Active = "active";

    /// <summary>The integrity attestation is in progress.</summary>
    public const string Attesting = "attesting";

    /// <summary>Every integrity check passed.</summary>
    public const string Attested = "attested";

    /// <summary>An integrity check failed.</summary>
    public const string AttestationFailed = "attestation-failed";

    /// <summary>Finished.</summary>
    public const string Completed = "completed";

    /// <summary>Aborted, or it failed.</summary>
    public const string Failed = "failed";
}
