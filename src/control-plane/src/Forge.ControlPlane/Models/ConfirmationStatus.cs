namespace Forge.ControlPlane.Models;

/// <summary>Where an agent's confirmation request is: waiting for an administrator, or decided.</summary>
public static class ConfirmationStatus
{
    /// <summary>Waiting for an administrator.</summary>
    public const string Pending = "pending";

    /// <summary>Approved; final.</summary>
    public const string Approved = "approved";

    /// <summary>Rejected; final.</summary>
    public const string Rejected = "rejected";
}
