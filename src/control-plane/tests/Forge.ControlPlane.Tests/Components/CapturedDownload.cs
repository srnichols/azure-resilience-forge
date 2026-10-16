using System.Text;
using Bunit;
using Microsoft.JSInterop;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>A file a component handed to the browser to download (<c>forgeDownload.saveFile</c>).</summary>
internal sealed class CapturedDownload
{
    public string? FileName { get; private set; }
    public string? ContentType { get; private set; }
    public byte[] Bytes { get; private set; } = [];

    /// <summary>The file's text after its UTF-8 byte order mark, split into CRLF-terminated lines.</summary>
    public string[] Lines => Encoding.UTF8.GetString(Bytes.AsSpan(Encoding.UTF8.Preamble.Length))
        .Split("\r\n", StringSplitOptions.RemoveEmptyEntries);

    /// <summary>
    /// Answers <c>forgeDownload.saveFile</c> and records the file. bUnit runs the matcher during the call, while
    /// the component's stream is still open; the component disposes it once the call returns.
    /// </summary>
    public static CapturedDownload Capture(BunitJSInterop jsInterop)
    {
        var download = new CapturedDownload();
        jsInterop.SetupVoid("forgeDownload.saveFile", invocation =>
        {
            download.FileName = (string?)invocation.Arguments[0];
            download.ContentType = (string?)invocation.Arguments[1];
            download.Bytes = ((MemoryStream)((DotNetStreamReference)invocation.Arguments[2]!).Stream).ToArray();
            return true;
        }).SetVoidResult();
        return download;
    }
}
