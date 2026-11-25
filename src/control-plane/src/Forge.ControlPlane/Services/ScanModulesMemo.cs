using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace Forge.ControlPlane.Services;

/// <summary>What one real reading of a manifest's text made of its scan section, and whether the same text always makes it.</summary>
/// <param name="Section">The section: the entries, the fixed refusal, or none.</param>
/// <param name="Deterministic">
/// <see langword="true"/> when the text alone decided the section, so that reading the same text again can only give the same one;
/// <see langword="false"/> when something else did, such as a parse that ran out of time on a busy machine.
/// </param>
internal readonly record struct ScanExtraction(ScanModulesSection Section, bool Deterministic);

/// <summary>
/// Remembers what <see cref="ScanModuleYaml"/> made of a manifest's text, so that a manifest that is resolved again is not parsed again
///. The reading is a pure function of the text, apart from its time budget, so a text that has been
/// read has been read for good: what is remembered is the answer for that text, never anything about a manifest.
/// <list type="bullet">
/// <item><description><b>Key.</b> The SHA-256 of the UTF-16 code units of the text, in hex. It is the whole text and nothing else: not its length,
/// not a prefix, not <see cref="string.GetHashCode()"/> and not the id of a manifest, so two texts that differ in one character are two entries, and
/// the same text under two ids is one. Hashing costs about half a millisecond for a manifest at the length cap, against hundreds for a reading.</description></item>
/// <item><description><b>Bound.</b> At most <see cref="DefaultMaxEntries"/> texts and <see cref="DefaultMaxCharacters"/> characters of text in all, whichever
/// is reached first. What an answer holds is about 12 bytes for each character of the text it was made from, and at most about 23 for the
/// shape with the most entries per character (measured), so the memo holds some 46 MB at the most, in a container that has 1 GiB. A text that alone is longer than
/// the bound is read and answered but not kept.</description></item>
/// <item><description><b>Not stored.</b> An answer that something other than the text decided (see <see cref="ScanExtraction.Deterministic"/>): the refusal
/// for a parse that ran out of time depends on the load of the machine, and storing it would refuse the same manifest long after the load has gone.</description></item>
/// <item><description><b>Eviction.</b> The least recently used text goes first, and a lookup that finds an answer makes it the most recent.</description></item>
/// <item><description><b>Threads.</b> One lock guards the table, and nothing is read under it. Threads that ask for the same text while it is being read
/// wait for that one reading and share its answer, so a request that asks for one manifest ten times at once reads it once.</description></item>
/// </list>
/// <para>
/// This is not the cache-aside of <c>caching.instructions.md</c>, and it does without what that guide asks of one: there is no time to live and no
/// invalidation because nothing it holds can go stale (the key is the content, and a manifest that is edited is another text); it holds no data
/// that a caller can change (a section is immutable: its entries are an immutable dictionary of standalone JSON values, and nothing disposes them);
/// and the key has no tenant in it because the answer does not depend on one: the same text gives the same entries to everyone, and a text can be
/// found in it only by supplying that text.
/// </para>
/// </summary>
internal sealed class ScanModulesMemo
{
    /// <summary>The most texts that the memo of the process keeps.</summary>
    public const int DefaultMaxEntries = 16;

    /// <summary>The most characters of text, added up over the answers kept, that the memo of the process stands for: seven manifests at the length cap.</summary>
    public const long DefaultMaxCharacters = 2_000_000;

    private readonly Lock gate = new();
    private readonly Dictionary<string, LinkedListNode<Entry>> entries = new(StringComparer.Ordinal);
    private readonly LinkedList<Entry> recency = new();
    private readonly Dictionary<string, Lazy<ScanExtraction>> readings = new(StringComparer.Ordinal);
    private int maxEntries;
    private long maxCharacters;
    private long characters;
    private long extractions;

    /// <summary>A memo with its own bounds; the process uses <see cref="Shared"/>.</summary>
    /// <param name="maxEntries">The most texts to keep; none keeps nothing.</param>
    /// <param name="maxCharacters">The most characters of text, added up, to stand for.</param>
    public ScanModulesMemo(int maxEntries = DefaultMaxEntries, long maxCharacters = DefaultMaxCharacters)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(maxEntries);
        ArgumentOutOfRangeException.ThrowIfNegative(maxCharacters);
        this.maxEntries = maxEntries;
        this.maxCharacters = maxCharacters;
    }

    /// <summary>The memo of the process, which every reading of a manifest's scan entries goes through.</summary>
    public static ScanModulesMemo Shared { get; } = new();

    /// <summary>How many texts the memo holds now.</summary>
    public int Count
    {
        get
        {
            lock (gate)
            {
                return entries.Count;
            }
        }
    }

    /// <summary>How many characters of text the answers held now stand for.</summary>
    public long Characters
    {
        get
        {
            lock (gate)
            {
                return characters;
            }
        }
    }

    /// <summary>How many times a text was really read because the memo had no answer for it: what the memo did not save.</summary>
    public long Extractions => Interlocked.Read(ref extractions);

    /// <summary>Forgets everything held; a reading that is in progress still finishes and is kept.</summary>
    public void Clear()
    {
        lock (gate)
        {
            entries.Clear();
            recency.Clear();
            characters = 0;
        }
    }

    /// <summary>
    /// Changes the bounds, dropping the least recently used answers until what is held fits. The tests that count the readings of a text through the memo of
    /// the process raise them first, so that the texts of the many other tests that read manifests at the same time cannot push the one they count out.
    /// </summary>
    /// <param name="newMaxEntries">The most texts to keep; none keeps nothing.</param>
    /// <param name="newMaxCharacters">The most characters of text, added up, to stand for.</param>
    public void Resize(int newMaxEntries, long newMaxCharacters)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(newMaxEntries);
        ArgumentOutOfRangeException.ThrowIfNegative(newMaxCharacters);
        lock (gate)
        {
            maxEntries = newMaxEntries;
            maxCharacters = newMaxCharacters;
            DropOldestUntilItFits(extra: 0);
        }
    }

    /// <summary>The answer for the text: the one held, or the one that <paramref name="extract"/> makes, which is then held if it is <see cref="ScanExtraction.Deterministic"/>.</summary>
    /// <param name="text">The manifest's text.</param>
    /// <param name="extract">Reads the text for real. It is called at most once at a time for one text, and not at all when the answer is held.</param>
    public ScanModulesSection GetOrExtract(string text, Func<ScanExtraction> extract)
    {
        var key = KeyOf(text);
        Lazy<ScanExtraction> reading;
        bool leads;
        lock (gate)
        {
            if (entries.TryGetValue(key, out var held))
            {
                recency.Remove(held);
                recency.AddFirst(held);
                return held.Value.Section;
            }

            leads = !readings.TryGetValue(key, out reading!);
            if (leads)
            {
                reading = new Lazy<ScanExtraction>(
                    () =>
                    {
                        Interlocked.Increment(ref extractions);
                        return extract();
                    },
                    LazyThreadSafetyMode.ExecutionAndPublication);
                readings[key] = reading;
            }
        }

        if (!leads)
        {
            return reading.Value.Section;
        }

        try
        {
            var made = reading.Value;
            if (made.Deterministic)
            {
                Keep(key, text.Length, made.Section);
            }

            return made.Section;
        }
        finally
        {
            lock (gate)
            {
                readings.Remove(key);
            }
        }
    }

    // The whole text and nothing but the text: SHA-256 of its UTF-16 code units, which tells every pair of texts apart (no encoding is involved,
    // so two texts that differ only in an unpaired surrogate are two keys too).
    private static string KeyOf(string text)
    {
        Span<byte> hash = stackalloc byte[SHA256.HashSizeInBytes];
        SHA256.HashData(MemoryMarshal.AsBytes(text.AsSpan()), hash);
        return Convert.ToHexString(hash);
    }

    private void Keep(string key, int length, ScanModulesSection section)
    {
        lock (gate)
        {
            if (entries.ContainsKey(key) || maxEntries == 0 || length > maxCharacters)
            {
                return;
            }

            DropOldestUntilItFits(extra: length);
            entries[key] = recency.AddFirst(new Entry(key, length, section));
            characters += length;
        }
    }

    // Called with the lock held: drops the least recently used texts until one more of this many characters, if there is one, would fit.
    private void DropOldestUntilItFits(long extra)
    {
        var reserved = extra > 0 ? 1 : 0;
        while (entries.Count > 0 && (entries.Count + reserved > maxEntries || characters + extra > maxCharacters))
        {
            var oldest = recency.Last!;
            recency.RemoveLast();
            entries.Remove(oldest.Value.Key);
            characters -= oldest.Value.Length;
        }
    }

    private sealed record Entry(string Key, int Length, ScanModulesSection Section);
}
