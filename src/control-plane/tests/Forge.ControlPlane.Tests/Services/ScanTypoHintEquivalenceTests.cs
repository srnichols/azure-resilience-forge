using System.Collections.Immutable;
using System.Text.Json;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The hint that a pass-through key is a probable typo of a scan module id (<c>did you mean 'x'?</c>) is found with a bounded comparison.
/// Comparing every key with every id takes 0.2 to 0.4 seconds for a manifest of 10,816 near-miss keys. A faster implementation must find
/// the same hints, so these keys are judged against a plain full
/// edit-distance table written in this file from the rule: the id within two edits, the closest first, a tie to the first id in order.
/// </summary>
public sealed partial class ScanTypoHintEquivalenceTests
{
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    [GeneratedRegex(@"did you mean '(?<id>[^']+)'\?$", RegexOptions.CultureInvariant)]
    private static partial Regex DidYouMean();

    // The rule, with no shortcut: the whole table for every id.
    private static string? Expected(string key, IReadOnlyList<string> ids)
    {
        string? best = null;
        var bestDistance = 3;
        foreach (var id in ids)
        {
            var distance = Levenshtein(key, id);
            if (distance < bestDistance)
            {
                best = id;
                bestDistance = distance;
            }
        }

        return best;
    }

    private static int Levenshtein(string left, string right)
    {
        var table = new int[left.Length + 1, right.Length + 1];
        for (var row = 0; row <= left.Length; row++)
        {
            table[row, 0] = row;
        }

        for (var column = 0; column <= right.Length; column++)
        {
            table[0, column] = column;
        }

        for (var row = 1; row <= left.Length; row++)
        {
            for (var column = 1; column <= right.Length; column++)
            {
                var cost = left[row - 1] == right[column - 1] ? 0 : 1;
                table[row, column] = Math.Min(Math.Min(table[row - 1, column] + 1, table[row, column - 1] + 1), table[row - 1, column - 1] + cost);
            }
        }

        return table[left.Length, right.Length];
    }

    // What the code under test says of the key: the id in its hint, or none.
    private static string? Actual(IReadOnlyList<ScanModuleDetail> catalog, string key)
    {
        var modules = ImmutableSortedDictionary.CreateRange(StringComparer.Ordinal, [new KeyValuePair<string, JsonElement>(key, JsonDocument.Parse("1").RootElement.Clone())]);

        var result = ScanModuleValidation.Validate(catalog, modules, cellType: null);

        Assert.Empty(result.Errors);
        Assert.Equal([key], result.PassThroughKeys);
        var warning = result.Warnings.SingleOrDefault();
        return warning is null ? null : DidYouMean().Match(warning).Groups["id"].Value;
    }

    private static char Letter(Random random) => "abcdefghijklmnopqrstuvwxyz-"[random.Next(27)];

    private static string Edited(string text, Random random, int edits)
    {
        var characters = new List<char>(text);
        for (var edit = 0; edit < edits; edit++)
        {
            switch (random.Next(3))
            {
                case 0 when characters.Count > 0:
                    characters[random.Next(characters.Count)] = Letter(random);
                    break;
                case 1:
                    characters.Insert(random.Next(characters.Count + 1), Letter(random));
                    break;
                default:
                    if (characters.Count > 0)
                    {
                        characters.RemoveAt(random.Next(characters.Count));
                    }

                    break;
            }
        }

        return new string([.. characters]);
    }

    [Fact]
    public void TheHintOfAKey_IsTheClosestIdWithinTwoEdits_AsAFullEditDistanceTableFindsIt_ForManyKeys()
    {
        var ids = Catalog.Modules.Select(module => module.Id).ToList();
        var random = new Random(20_261_104);
        var keys = new SortedSet<string>(StringComparer.Ordinal);

        // Every id with up to four edits, many times: the keys that are near an id, a little too far from it, and near two ids at once.
        foreach (var id in ids)
        {
            for (var round = 0; round < 150; round++)
            {
                keys.Add(Edited(id, random, round % 5));
            }

            // The shape of the costliest manifest the size limit allows: an id and two letters.
            foreach (var suffix in new[] { "aa", "zz", "-a", "a-" })
            {
                keys.Add(id + suffix);
            }

            keys.Add(id[..^1]);
            keys.Add(id[..^2]);
            keys.Add(id[..^3]);
        }

        // Keys of any length that are near no id, among them one far longer than any id.
        for (var round = 0; round < 400; round++)
        {
            keys.Add(new string(Enumerable.Range(0, random.Next(1, 40)).Select(_ => Letter(random)).ToArray()));
        }

        keys.Add(new string('x', 5_000));
        keys.Remove(string.Empty);
        keys.ExceptWith(ids);

        var withAHint = 0;
        foreach (var key in keys)
        {
            var expected = Expected(key, ids);
            Assert.True(expected == Actual(Catalog.Modules, key), $"the hint for '{key[..Math.Min(key.Length, 60)]}' should be {expected ?? "none"}");
            withAHint += expected is null ? 0 : 1;
        }

        // A test that found no hint at all, or only hints, would prove little about the comparison.
        Assert.InRange(withAHint, keys.Count / 10, keys.Count - (keys.Count / 10));
    }

    [Fact]
    public void TheHint_IsTheClosestId_AndATieKeepsTheFirstIdInOrder()
    {
        // Two ids that are one edit from each other, so that a key can be as close to both as it is to either. The ids are made here.
        using var temp = TempCatalog.With(
            TempCatalog.Descriptor("abcd-1"),
            TempCatalog.Descriptor("abcd-2"));
        var catalog = new ScanCatalogService(temp.Path).Modules;

        Assert.Equal("abcd-1", Actual(catalog, "abcd-3")); // one edit from both: the first
        Assert.Equal("abcd-1", Actual(catalog, "abcd-1x")); // one edit from the first, two from the second
        Assert.Equal("abcd-2", Actual(catalog, "abcd-2x")); // closer to the second, which is not the first in order
        Assert.Equal("abcd-1", Actual(catalog, "abcd")); // two edits from both: the first
        Assert.Null(Actual(catalog, "abcd-333")); // three edits from both: no hint
    }
}
