using System.Globalization;
using Bunit;
using Forge.ControlPlane.Components.Grid;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.FluentUI.AspNetCore.Components;
using Microsoft.JSInterop;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The Export CSV button hands the browser a UTF-8 file named after the rows and today's date, does nothing
/// when there is nothing to export or a download is already running, and turns a failure into a toast.
/// </summary>
public sealed class CsvExportButtonTests : PageTestBase
{
    private sealed record Row(string Name);

    private static readonly IReadOnlyList<CsvColumn<Row>> Columns = [new("Name", r => r.Name)];

    [Fact]
    public async Task Click_DownloadsTheRowsAsUtf8Csv_NamedForTodaysDate()
    {
        // Far from the real date, so a file name taken from the system clock would fail.
        Clock.Advance(TimeSpan.FromDays(400));
        var download = CapturedDownload.Capture(JSInterop);
        var cut = RenderButton([new Row("Zoë"), new Row("Contoso, Ltd")]);

        await cut.Find("fluent-button").ClickAsync(new MouseEventArgs());

        Assert.Equal($"customers-{Clock.GetUtcNow().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)}.csv", download.FileName);
        Assert.Equal("text/csv", download.ContentType);
        Assert.Equal([0xEF, 0xBB, 0xBF], download.Bytes[..3]);
        Assert.Equal(["Name", "Zoë", "\"Contoso, Ltd\""], download.Lines);
    }

    [Fact]
    public void WithNoRows_TheButtonIsDisabled()
    {
        var cut = RenderButton([]);

        Assert.True(cut.Find("fluent-button").HasAttribute("disabled"));
    }

    [Fact]
    public async Task WhileADownloadIsRunning_TheButtonIsDisabled_AndAnotherPressIsIgnored()
    {
        var pending = JSInterop.SetupVoid("forgeDownload.saveFile", _ => true);
        var cut = RenderButton([new Row("Contoso")]);

        cut.Find("fluent-button").Click();

        Assert.True(cut.Find("fluent-button").HasAttribute("disabled"));
        // A press that reaches the handler anyway (one already queued, say) starts no second download.
        var button = cut.FindComponent<FluentButton>();
        await cut.InvokeAsync(() => { _ = button.Instance.OnClick.InvokeAsync(new MouseEventArgs()); });
        Assert.Single(JSInterop.Invocations["forgeDownload.saveFile"]);

        pending.SetVoidResult();
        cut.WaitForAssertion(() => Assert.False(cut.Find("fluent-button").HasAttribute("disabled")), DispatcherWait);
    }

    [Fact]
    public void AFailedDownload_ShowsAToast_WithoutTheExceptionText()
    {
        JSInterop.SetupVoid("forgeDownload.saveFile", _ => true)
            .SetException(new JSException("Blob URL blocked by https://proxy.internal.example"));
        var toasts = Render<FluentToastProvider>();
        var cut = RenderButton([new Row("Contoso")]);

        cut.Find("fluent-button").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Couldn't export the customers.", toasts.Markup), DispatcherWait);
        Assert.DoesNotContain("proxy.internal", toasts.Markup);
        Assert.False(cut.Find("fluent-button").HasAttribute("disabled"));
    }

    private IRenderedComponent<CsvExportButton<Row>> RenderButton(IReadOnlyList<Row> rows) =>
        Render<CsvExportButton<Row>>(parameters => parameters
            .Add(p => p.Rows, rows)
            .Add(p => p.Columns, Columns)
            .Add(p => p.Noun, "customers")
            .Add(p => p.FileName, "customers"));
}
