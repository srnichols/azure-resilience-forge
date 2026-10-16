using System.Buffers.Text;
using System.Text;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// How a list tool cuts its list into pages (open item oi-paging). Every list used to come back whole, which an agent
/// can't be trusted to read once the list grows. A page holds at most <c>limit</c> items, says how many there are in
/// all, and gives a cursor for the next page, so an agent can walk the list in steps it can afford.
/// </summary>
public sealed class McpPagingTests
{
    private const string Empty = "There is nothing to list.";

    // Stands for a tool with no filters.
    private const string TestScope = "test_list";

    private static IEnumerable<int> Numbers(int count) => Enumerable.Range(1, count);

    private static McpPage<int> Page(IEnumerable<int> list, int limit, string? cursor, string whenEmpty, string? note = null, string scope = TestScope) =>
        McpPaging.Request(limit, cursor, scope).Of(list, whenEmpty, note);

    [Fact]
    public void APage_HoldsAtMostTheLimit_InTheOrderGiven()
    {
        var page = Page(Numbers(10), limit: 3, cursor: null, Empty);

        Assert.Equal([1, 2, 3], page.Items);
        Assert.Equal(3, page.Limit);
    }

    [Fact]
    public void TheTotal_CountsEveryItem_NotOnlyThoseOnThePage()
    {
        var page = Page(Numbers(42), limit: 5, cursor: null, Empty);

        Assert.Equal(42, page.Total);
        Assert.Equal(5, page.Items.Count);
    }

    [Theory]
    [InlineData(0, false)]
    [InlineData(1, false)]
    [InlineData(24, false)]
    [InlineData(25, false)] // exactly one full page: nothing follows
    [InlineData(26, true)]
    [InlineData(100, true)]
    public void ACursorIsOfferedExactlyWhenAnotherPageFollows(int count, bool another)
    {
        var page = Page(Numbers(count), McpPaging.DefaultLimit, cursor: null, Empty);

        Assert.Equal(another, page.HasMore);
        Assert.Equal(another, page.NextCursor is not null);
    }

    [Theory]
    [InlineData(0, 1)]
    [InlineData(1, 1)]
    [InlineData(7, 3)]
    [InlineData(25, 25)]
    [InlineData(26, 25)]
    [InlineData(101, 7)]
    [InlineData(250, 100)]
    [InlineData(250, 1)]
    public void WalkingTheCursors_ReturnsEveryItemOnce_InOrder_AndEndsWithoutACursor(int count, int limit)
    {
        var seen = new List<int>();
        string? cursor = null;
        McpPage<int> page;
        var pages = 0;
        do
        {
            page = Page(Numbers(count), limit, cursor, Empty);
            Assert.InRange(page.Items.Count, 0, limit);
            seen.AddRange(page.Items);
            cursor = page.NextCursor;
            pages++;
            Assert.InRange(pages, 1, count + 1); // a cursor that never ends would loop forever
        }
        while (page.HasMore);

        Assert.Equal(Numbers(count), seen);
        Assert.Null(page.NextCursor);
        Assert.Equal(Math.Max(1, (count + limit - 1) / limit), pages);
    }

    [Fact]
    public void AnEmptyList_SaysWhy_AndHasNoCursor()
    {
        var page = Page(Numbers(0), McpPaging.DefaultLimit, cursor: null, "There are no CELLs with status 'Failed'. Omit status to list every CELL.");

        Assert.Empty(page.Items);
        Assert.Equal(0, page.Total);
        Assert.False(page.HasMore);
        Assert.Null(page.NextCursor);
        Assert.Equal("There are no CELLs with status 'Failed'. Omit status to list every CELL.", page.Message);
    }

    [Fact]
    public void APageWithItems_HasNoMessage_UnlessTheToolGivesANote()
    {
        Assert.Null(Page(Numbers(3), 25, cursor: null, Empty).Message);
        Assert.Equal("History is limited to the 100 most recent drills.", Page(Numbers(3), 25, cursor: null, Empty, note: "History is limited to the 100 most recent drills.").Message);
    }

    [Fact]
    public void ACursorPastTheEnd_IsAnEmptyLastPage_NotAnError()
    {
        // The list shrank between two calls: the cursor was valid when it was given.
        var cursor = Page(Numbers(100), 50, cursor: null, Empty).NextCursor;

        var page = Page(Numbers(10), 50, cursor, Empty);

        Assert.Empty(page.Items);
        Assert.Equal(10, page.Total);
        Assert.False(page.HasMore);
        Assert.Null(page.NextCursor);
        Assert.Equal("There are no more items after this cursor.", page.Message);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    [InlineData(101)]
    [InlineData(int.MinValue)]
    [InlineData(int.MaxValue)]
    public void ALimitOutsideOneToAHundred_IsRefused_EvenForAnEmptyList(int limit)
    {
        var refusal = Assert.Throws<ArgumentOutOfRangeException>(() => Page(Numbers(0), limit, cursor: null, Empty));

        Assert.Equal("limit must be between 1 and 100.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void ABadLimitOrCursor_IsRefused_BeforeAnyListHasBeenRead()
    {
        // A tool checks the request first and reads its service only if that passes, so a refused call costs nothing.
        Assert.Throws<ArgumentOutOfRangeException>(() => McpPaging.Request(0, cursor: null, TestScope));
        Assert.Throws<ArgumentException>(() => McpPaging.Request(10, cursor: "garbage", TestScope));
        Assert.Equal(new McpPageRequest(10, 0, McpPaging.Fingerprint(TestScope)), McpPaging.Request(10, cursor: null, TestScope));
    }

    [Theory]
    [InlineData(1)]
    [InlineData(100)]
    public void TheEndsOfTheLimitRange_AreAccepted(int limit)
    {
        Assert.Equal(limit, Page(Numbers(500), limit, cursor: null, Empty).Items.Count);
    }

    [Theory]
    [InlineData("not a token")]
    [InlineData("!!!")]
    [InlineData(" ")]
    [InlineData("aGVsbG8")] // valid base64url, but not a cursor ("hello")
    public void ACursorThatIsNotOurs_IsRefused_NotReadAsTheFirstPage(string cursor)
    {
        AssertRefused(cursor);
    }

    // "{fp}" stands for the fingerprint of TestScope, so each case is refused only for what is wrong with the rest of it.
    [Theory]
    [InlineData("2:-5:{fp}")] // a negative position
    [InlineData("2:abc:{fp}")]
    [InlineData("2::{fp}")]
    [InlineData("2:+5:{fp}")]
    [InlineData("2: 5:{fp}")]
    [InlineData("2:99999999999:{fp}")] // doesn't fit an int
    [InlineData("2:5")] // no fingerprint
    [InlineData("2:5:ABCD")] // a fingerprint of the wrong length
    [InlineData("2:5:{fp}:{fp}")] // too many parts
    [InlineData("1:5")] // the format before cursors were bound to their search
    [InlineData("3:5:{fp}")] // a version this code doesn't know
    [InlineData("5")]
    public void ACursorWithTheWrongContent_IsRefused(string content)
    {
        AssertRefused(Base64Url.EncodeToString(Encoding.UTF8.GetBytes(content.Replace("{fp}", McpPaging.Fingerprint(TestScope), StringComparison.Ordinal))));
    }

    [Fact]
    public void ACursorThatIsTooLong_IsRefused()
    {
        // Zeros pad it without changing its value, so only the length can be what refuses it.
        AssertRefused(Base64Url.EncodeToString(Encoding.UTF8.GetBytes("2:" + new string('0', 40) + "5:" + McpPaging.Fingerprint(TestScope))));
    }

    [Fact]
    public void ABlankCursor_MeansTheFirstPage()
    {
        // An agent that has no cursor yet may send an empty string for it.
        Assert.Equal([1, 2], Page(Numbers(5), 2, cursor: string.Empty, Empty).Items);
    }

    [Fact]
    public void TheCursor_IsAnOpaqueToken_NotThePositionItself()
    {
        var cursor = Page(Numbers(500), 25, cursor: null, Empty).NextCursor;

        Assert.NotNull(cursor);
        Assert.DoesNotContain("25", cursor, StringComparison.Ordinal);
        Assert.Matches("^[A-Za-z0-9_-]+$", cursor);
    }

    [Theory]
    [InlineData("cell_list", "cell_list\u001fFAILED")] // a filter was added
    [InlineData("cell_list\u001fFAILED", "cell_list")] // a filter was dropped
    [InlineData("cell_list\u001fACTIVE", "cell_list\u001fFAILED")] // the filter changed
    [InlineData("cell_list", "customer_list")] // another tool
    public void ACursorFromAnotherSearch_IsRefused_NotReadAsAPositionInThisOne(string madeBy, string usedBy)
    {
        var cursor = Page(Numbers(100), 10, cursor: null, Empty, scope: madeBy).NextCursor;

        AssertAnotherSearch(cursor!, usedBy);
    }

    [Fact]
    public void ACursor_IsAcceptedByTheSearchThatMadeIt_WhateverThePageSize()
    {
        var cursor = Page(Numbers(100), 10, cursor: null, Empty, scope: "search").NextCursor;

        Assert.Equal(Enumerable.Range(11, 5), Page(Numbers(100), 5, cursor, Empty, scope: "search").Items);
    }

    [Fact]
    public void ACursorWhoseFingerprintWasAltered_IsRefused_AsAnotherSearch()
    {
        var content = Encoding.UTF8.GetString(Base64Url.DecodeFromChars(Page(Numbers(100), 10, cursor: null, Empty).NextCursor!));
        var altered = content[..^1] + (content[^1] == 'A' ? 'B' : 'A');

        AssertAnotherSearch(Base64Url.EncodeToString(Encoding.UTF8.GetBytes(altered)), TestScope);
    }

    [Fact]
    public void AFilter_IsComparedWithoutRegardToCaseOrSpace_AndAnOmittedOneIsAnEmptyOne()
    {
        Assert.Equal(McpPaging.Scope("cell_list", "Failed"), McpPaging.Scope("cell_list", " failed "));
        Assert.Equal(McpPaging.Scope("cell_list", (string?)null), McpPaging.Scope("cell_list", string.Empty));
    }

    [Fact]
    public void TwoSearchesThatDiffer_HaveDifferentScopes()
    {
        Assert.NotEqual(McpPaging.Scope("cell_list", "a"), McpPaging.Scope("plugin_list", "a")); // the tool
        Assert.NotEqual(McpPaging.Scope("t"), McpPaging.Scope("t", "a")); // a filter
        Assert.NotEqual(McpPaging.Scope("t", "a", "b"), McpPaging.Scope("t", "ab")); // the filters are not run together
        Assert.NotEqual(McpPaging.Scope("t", "a", string.Empty), McpPaging.Scope("t", string.Empty, "a")); // and keep their order
    }

    [Fact]
    public void TheFingerprint_IsEightHexDigits_AndTellsSearchesApart()
    {
        var fingerprint = McpPaging.Fingerprint("cell_list\u001fFAILED");

        Assert.Matches("^[0-9A-F]{8}$", fingerprint);
        Assert.Equal(fingerprint, McpPaging.Fingerprint("cell_list\u001fFAILED"));
        Assert.NotEqual(fingerprint, McpPaging.Fingerprint("cell_list\u001fACTIVE"));
    }

    private static void AssertRefused(string cursor)
    {
        var refusal = Assert.Throws<ArgumentException>(() => Page(Numbers(50), 10, cursor, Empty));

        Assert.Equal("cursor isn't valid. Pass the nextCursor of the previous page, or leave cursor out for the first page.", ServiceErrors.MessageOf(refusal));
    }

    private static void AssertAnotherSearch(string cursor, string scope)
    {
        var refusal = Assert.Throws<ArgumentException>(() => Page(Numbers(100), 10, cursor, Empty, scope: scope));

        Assert.Equal("cursor belongs to a different search. Leave cursor out to start again with these filters.", ServiceErrors.MessageOf(refusal));
    }
}
