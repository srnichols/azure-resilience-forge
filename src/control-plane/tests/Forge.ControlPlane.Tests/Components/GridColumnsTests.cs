using System.Globalization;
using Forge.ControlPlane.Components.Grid;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

public sealed class GridColumnsTests
{
    // Measured in the browser at 1440px: the Approve and Reject buttons, the gap between them and the cell's padding
    // need 226px. The grids' tests check that a column uses the constant; this checks that the constant is enough.
    private const int MeasuredNeedPx = 226;

    [Fact]
    public void TwoButtonsMinimum_IsNoNarrowerThanApproveAndRejectNeed()
    {
        Assert.EndsWith("px", GridColumns.TwoButtonsMinimum, StringComparison.Ordinal);

        var width = int.Parse(GridColumns.TwoButtonsMinimum[..^2], CultureInfo.InvariantCulture);

        Assert.True(width >= MeasuredNeedPx, $"{GridColumns.TwoButtonsMinimum} is narrower than the {MeasuredNeedPx}px the two buttons need.");
    }
}
