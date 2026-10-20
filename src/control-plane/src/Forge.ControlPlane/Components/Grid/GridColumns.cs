namespace Forge.ControlPlane.Components.Grid;

/// <summary>Column widths that more than one grid needs, so that the number and the reason for it are in one place.</summary>
public static class GridColumns
{
    /// <summary>
    /// The least width for an actions column that holds two buttons side by side (Approve and Reject). Each button is
    /// 96px wide, with a 4px gap, and the cell adds its padding. A column sized only by an <c>fr</c> share is narrower
    /// than that at 1440px with the navigation open, and the cell clips the second button ("Re", "Rej").
    /// </summary>
    public const string TwoButtonsMinimum = "232px";
}
