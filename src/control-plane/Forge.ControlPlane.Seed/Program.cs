namespace Forge.ControlPlane.Seed;

/// <summary>
/// CLI entry point for the forge seed tool.
/// Usage:
///   forge seed load   --target local --file seed/dev-seed.example.json
///   forge seed snapshot --target local --file seed/dev-seed.snapshot.json
/// </summary>
public static class Program
{
    private static readonly HashSet<string> AllowedTargets = new(StringComparer.OrdinalIgnoreCase) { "local", "dev" };

    public static async Task<int> Main(string[] args)
    {
        if (args.Length == 0)
        {
            PrintUsage();
            return 1;
        }

        var command = args[0].ToLowerInvariant();
        var target = GetArgValue(args, "--target");
        var file = GetArgValue(args, "--file");

        if (string.IsNullOrEmpty(target))
        {
            Console.Error.WriteLine("Error: --target is required.");
            return 1;
        }

        if (!AllowedTargets.Contains(target))
        {
            Console.Error.WriteLine("Seed operations refused outside local|dev");
            return 2;
        }

        if (string.IsNullOrEmpty(file))
        {
            Console.Error.WriteLine("Error: --file is required.");
            return 1;
        }

        var compareWith = GetArgValue(args, "--compare-with");
        var cosmosAccount = GetArgValue(args, "--cosmos-account");
        var cosmosDatabase = GetArgValue(args, "--cosmos-database");
        var includeKvRefs = HasFlag(args, "--include-kv-refs");

        try
        {
            return command switch
            {
                "load" => await RunLoadAsync(file, target, cosmosAccount, cosmosDatabase),
                "snapshot" => await RunSnapshotAsync(file, target, includeKvRefs),
                "hash" => await RunHashAsync(file),
                "diff" => await RunDiffAsync(file, compareWith, target),
                _ => InvalidCommand(command),
            };
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"Error: {ex.Message}");
            return 1;
        }
    }

    private static async Task<int> RunLoadAsync(string file, string target, string? cosmosAccount = null, string? cosmosDatabase = null)
    {
        var doc = await SeedLoader.LoadAsync(file);
        Console.WriteLine($"Loaded seed file: {file}");
        Console.WriteLine($"  Schema:     {doc.SchemaVersion}");
        Console.WriteLine($"  Developer:  {doc.Developer}");
        Console.WriteLine($"  Target:     {target}");
        Console.WriteLine($"  Customers:  {doc.Customers.Count}");
        Console.WriteLine($"  Cells:      {doc.Cells.Count}");
        Console.WriteLine($"  Agents:     {doc.Agents.Count}");
        Console.WriteLine($"  Manifests:  {doc.Manifests.Count}");
        Console.WriteLine($"  DR Reports: {doc.DrReports.Count}");
        Console.WriteLine($"  Plugins:    {doc.PluginRegistrations.Count}");
        Console.WriteLine($"  Memory:     {doc.MemoryEntries.Count}");
        Console.WriteLine($"  Hash:       {SeedLoader.ComputeHash(doc)}");

        if (target.Equals("dev", StringComparison.OrdinalIgnoreCase))
        {
            Console.WriteLine();
            Console.WriteLine("Writing seed data to Cosmos DB (dev)...");
            await using var seeder = await CosmosSeeder.ConnectAsync(cosmosAccount, cosmosDatabase);
            var result = await seeder.UpsertAsync(doc);
            Console.WriteLine();
            Console.WriteLine($"Seed load complete: {result.Upserted} upserted, {result.Failed} failed, {result.Skipped} skipped");

            if (result.Failed > 0)
            {
                Console.Error.WriteLine("WARNING: Some documents failed to upsert.");
                return 1;
            }
        }
        else
        {
            Console.WriteLine();
            Console.WriteLine("Target is local — seed validated but not written to any database.");
        }

        return 0;
    }

    private static async Task<int> RunSnapshotAsync(string file, string target, bool includeKeyVaultRefs)
    {
        var doc = await SeedLoader.LoadAsync(file);
        var snapshotPath = Path.ChangeExtension(file, ".snapshot.json");
        await SeedLoader.SnapshotAsync(doc, snapshotPath, includeKeyVaultRefs);
        Console.WriteLine($"Snapshot written to: {snapshotPath}");
        Console.WriteLine($"  KV refs:  {(includeKeyVaultRefs ? "INCLUDED (opt-in)" : "redacted")}");
        Console.WriteLine($"  Hash:     {SeedLoader.ComputeHash(doc)}");
        return 0;
    }

    private static async Task<int> RunHashAsync(string file)
    {
        var doc = await SeedLoader.LoadAsync(file);
        Console.WriteLine(SeedLoader.ComputeHash(doc));
        return 0;
    }

    private static int InvalidCommand(string command)
    {
        Console.Error.WriteLine($"Unknown command: {command}");
        PrintUsage();
        return 1;
    }

    private static async Task<int> RunDiffAsync(string file, string? compareWith, string target)
    {
        var doc = await SeedLoader.LoadAsync(file);
        var hash1 = SeedLoader.ComputeHash(doc);

        if (!string.IsNullOrEmpty(compareWith))
        {
            var doc2 = await SeedLoader.LoadAsync(compareWith);
            var hash2 = SeedLoader.ComputeHash(doc2);

            if (hash1 == hash2)
            {
                Console.WriteLine("DIFF: empty (files are identical)");
                return 0;
            }

            Console.Error.WriteLine($"DIFF: hashes differ");
            Console.Error.WriteLine($"  File 1: {file} → {hash1}");
            Console.Error.WriteLine($"  File 2: {compareWith} → {hash2}");
            return 1;
        }

        // Self-diff: load → snapshot → reload → compare hash (idempotency check).
        // Idempotency is about the load/serialize round-trip, NOT about redaction; always
        // round-trip with KV refs included so a seed containing KV URIs doesn't falsely
        // report non-idempotent just because the snapshot redacted them.
        var tempPath = Path.GetTempFileName();
        try
        {
            await SeedLoader.SnapshotAsync(doc, tempPath, includeKeyVaultRefs: true);
            var doc2 = await SeedLoader.LoadAsync(tempPath);
            var hash2 = SeedLoader.ComputeHash(doc2);

            if (hash1 == hash2)
            {
                Console.WriteLine("DIFF: empty (seed is idempotent)");
                return 0;
            }

            Console.Error.WriteLine($"DIFF: round-trip produced different hash");
            Console.Error.WriteLine($"  Original:  {hash1}");
            Console.Error.WriteLine($"  Snapshot:  {hash2}");
            return 1;
        }
        finally
        {
            if (File.Exists(tempPath)) File.Delete(tempPath);
        }
    }

    private static void PrintUsage()
    {
        Console.WriteLine("Usage: forge-seed <command> --target <local|dev> --file <path> [options]");
        Console.WriteLine();
        Console.WriteLine("Commands:");
        Console.WriteLine("  load       Load and validate a seed file");
        Console.WriteLine("  snapshot   Re-serialize a seed file (canonical form, KV refs redacted by default)");
        Console.WriteLine("  hash       Print SHA-256 hash of canonical form");
        Console.WriteLine("  diff       Check seed idempotency (self-diff) or compare two files");
        Console.WriteLine();
        Console.WriteLine("Options:");
        Console.WriteLine("  --compare-with <path>    Second file for diff");
        Console.WriteLine("  --cosmos-account <name>  Required for dev loads unless FORGE_COSMOS_ACCOUNT is set");
        Console.WriteLine("  --cosmos-database <name> Override Cosmos DB database (or FORGE_COSMOS_DATABASE)");
        Console.WriteLine("  --include-kv-refs        Emit live Key Vault URIs (default: redact)");
    }

    private static string? GetArgValue(string[] args, string key)
    {
        for (int i = 0; i < args.Length - 1; i++)
        {
            if (args[i].Equals(key, StringComparison.OrdinalIgnoreCase))
                return args[i + 1];
        }
        return null;
    }

    private static bool HasFlag(string[] args, string key)
    {
        foreach (var arg in args)
        {
            if (arg.Equals(key, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }
}
