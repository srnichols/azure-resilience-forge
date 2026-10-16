using Forge.ControlPlane.Seed;
using Xunit;

namespace Forge.ControlPlane.Tests.Seed;

/// <summary>
/// Unit tests for SeedLoader: validates load → snapshot → load idempotency
/// and target validation behavior.
/// </summary>
public sealed class SeedLoaderTests : IDisposable
{
    private readonly string _tempDir;

    public SeedLoaderTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"forge-seed-tests-{Guid.NewGuid():N}");
        System.IO.Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        if (System.IO.Directory.Exists(_tempDir))
            System.IO.Directory.Delete(_tempDir, true);
    }

    private static SeedDocument CreateTestDocument()
    {
        return new SeedDocument
        {
            SchemaVersion = "1.0",
            GeneratedAt = new DateTimeOffset(2026, 4, 19, 0, 0, 0, TimeSpan.Zero),
            Developer = "test-developer",
            Environment = "local",
            Customers =
            [
                new SeedCustomer
                {
                    Id = "cust-test-001",
                    Name = "Test Corp",
                    Tier = "Gold",
                    ContactEmail = "test@test.com",
                    DataResidency = "us",
                    DeploymentModel = "saas-managed",
                    CreatedAt = new DateTimeOffset(2026, 4, 1, 0, 0, 0, TimeSpan.Zero),
                    OnboardedAt = new DateTimeOffset(2026, 4, 2, 0, 0, 0, TimeSpan.Zero),
                }
            ],
            Cells =
            [
                new SeedCell
                {
                    Id = "cell-test-001",
                    CustomerId = "cust-test-001",
                    Region = "eastus2",
                    Type = "RecoveryTwinPersistent",
                    Status = "Active",
                    Size = "standard",
                    PartnerName = "litware",
                    CreatedAt = new DateTimeOffset(2026, 4, 1, 12, 0, 0, TimeSpan.Zero),
                }
            ],
            Agents =
            [
                new SeedAgent
                {
                    Slug = "test-agent",
                    Name = "Test Agent",
                    Type = 1,
                    Owner = "platform-team",
                    Status = "Enabled",
                    AllowedTools = ["cell_list", "cell_get"],
                    OpenBrainReadNamespaces = ["forge/dart"],
                    OpenBrainWriteNamespaces = [],
                }
            ],
            Manifests = [],
            DrReports = [],
            PluginRegistrations = [],
            MemoryEntries = [],
        };
    }

    [Fact]
    public async Task LoadAsync_ValidFile_ReturnsSeedDocument()
    {
        var doc = CreateTestDocument();
        var filePath = Path.Combine(_tempDir, "test-seed.json");
        await SeedLoader.SnapshotAsync(doc, filePath, ct: TestContext.Current.CancellationToken);

        var loaded = await SeedLoader.LoadAsync(filePath, TestContext.Current.CancellationToken);

        Assert.Equal("1.0", loaded.SchemaVersion);
        Assert.Equal("test-developer", loaded.Developer);
        Assert.Equal("local", loaded.Environment);
        Assert.Single(loaded.Customers);
        Assert.Single(loaded.Cells);
        Assert.Single(loaded.Agents);
    }

    [Fact]
    public async Task LoadAsync_MissingFile_ThrowsFileNotFoundException()
    {
        var filePath = Path.Combine(_tempDir, "nonexistent.json");
        await Assert.ThrowsAsync<FileNotFoundException>(() => SeedLoader.LoadAsync(filePath, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task LoadAsync_InvalidSchemaVersion_ThrowsInvalidOperation()
    {
        var filePath = Path.Combine(_tempDir, "bad-version.json");
        await File.WriteAllTextAsync(filePath, """
        {
            "schemaVersion": "99.0",
            "developer": "test",
            "environment": "local",
            "customers": []
        }
        """, TestContext.Current.CancellationToken);

        await Assert.ThrowsAsync<InvalidOperationException>(() => SeedLoader.LoadAsync(filePath, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task LoadSnapshotLoad_ProducesIdenticalHash()
    {
        // Arrange: create and save a document
        var original = CreateTestDocument();
        var firstPath = Path.Combine(_tempDir, "first.json");
        await SeedLoader.SnapshotAsync(original, firstPath, ct: TestContext.Current.CancellationToken);

        // Act: load → snapshot → load
        var loaded1 = await SeedLoader.LoadAsync(firstPath, TestContext.Current.CancellationToken);
        var secondPath = Path.Combine(_tempDir, "second.json");
        await SeedLoader.SnapshotAsync(loaded1, secondPath, ct: TestContext.Current.CancellationToken);
        var loaded2 = await SeedLoader.LoadAsync(secondPath, TestContext.Current.CancellationToken);

        // Assert: hashes match across all three stages
        var hashOriginal = SeedLoader.ComputeHash(original);
        var hashLoaded1 = SeedLoader.ComputeHash(loaded1);
        var hashLoaded2 = SeedLoader.ComputeHash(loaded2);

        Assert.Equal(hashOriginal, hashLoaded1);
        Assert.Equal(hashLoaded1, hashLoaded2);
    }

    [Fact]
    public async Task LoadSnapshotLoad_ProducesByteIdenticalOutput()
    {
        var original = CreateTestDocument();
        var firstPath = Path.Combine(_tempDir, "byte-first.json");
        await SeedLoader.SnapshotAsync(original, firstPath, ct: TestContext.Current.CancellationToken);

        var loaded = await SeedLoader.LoadAsync(firstPath, TestContext.Current.CancellationToken);
        var secondPath = Path.Combine(_tempDir, "byte-second.json");
        await SeedLoader.SnapshotAsync(loaded, secondPath, ct: TestContext.Current.CancellationToken);

        var bytes1 = await File.ReadAllBytesAsync(firstPath, TestContext.Current.CancellationToken);
        var bytes2 = await File.ReadAllBytesAsync(secondPath, TestContext.Current.CancellationToken);

        Assert.Equal(bytes1, bytes2);
    }

    [Fact]
    public void ComputeHash_DeterministicForSameDocument()
    {
        var doc = CreateTestDocument();
        var hash1 = SeedLoader.ComputeHash(doc);
        var hash2 = SeedLoader.ComputeHash(doc);

        Assert.Equal(hash1, hash2);
        Assert.Matches("^[0-9a-f]{64}$", hash1);
    }

    [Fact]
    public void ComputeHash_DiffersForDifferentDocuments()
    {
        var doc1 = CreateTestDocument();
        var doc2 = CreateTestDocument() with { Developer = "other-developer" };

        Assert.NotEqual(SeedLoader.ComputeHash(doc1), SeedLoader.ComputeHash(doc2));
    }

    [Fact]
    public async Task SnapshotAsync_CreatesDirectoryIfNeeded()
    {
        var doc = CreateTestDocument();
        var deepPath = Path.Combine(_tempDir, "nested", "deep", "seed.json");
        await SeedLoader.SnapshotAsync(doc, deepPath, ct: TestContext.Current.CancellationToken);

        Assert.True(File.Exists(deepPath));
    }

    [Fact]
    public async Task SnapshotAsync_RedactsKeyVaultUris_ByDefault()
    {
        var doc = CreateTestDocument() with
        {
            Developer = "https://kv-forge-dev.vault.azure.net/secrets/test-secret/abc123"
        };
        var filePath = Path.Combine(_tempDir, "kv-redacted.json");

        await SeedLoader.SnapshotAsync(doc, filePath, ct: TestContext.Current.CancellationToken);

        var content = await File.ReadAllTextAsync(filePath, TestContext.Current.CancellationToken);
        Assert.DoesNotContain("vault.azure.net", content, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("REDACTED-KV-REF", content);
    }

    [Fact]
    public async Task SnapshotAsync_IncludesKeyVaultUris_WhenOptedIn()
    {
        var doc = CreateTestDocument() with
        {
            Developer = "https://kv-forge-dev.vault.azure.net/secrets/test-secret/abc123"
        };
        var filePath = Path.Combine(_tempDir, "kv-included.json");

        await SeedLoader.SnapshotAsync(doc, filePath, includeKeyVaultRefs: true, ct: TestContext.Current.CancellationToken);

        var content = await File.ReadAllTextAsync(filePath, TestContext.Current.CancellationToken);
        Assert.Contains("vault.azure.net", content);
        Assert.DoesNotContain("REDACTED-KV-REF", content);
    }

    [Fact]
    public async Task SnapshotAsync_RedactsKeyVaultArmRefs_ByDefault()
    {
        var doc = CreateTestDocument() with
        {
            Developer = "/subscriptions/abc/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/kv-forge"
        };
        var filePath = Path.Combine(_tempDir, "arm-redacted.json");

        await SeedLoader.SnapshotAsync(doc, filePath, ct: TestContext.Current.CancellationToken);

        var content = await File.ReadAllTextAsync(filePath, TestContext.Current.CancellationToken);
        Assert.DoesNotContain("Microsoft.KeyVault", content);
        Assert.Contains("REDACTED-KV-REF", content);
    }

    [Theory]
    [InlineData("https://kv-forge.vault.azure.cn/secrets/s/abc")]      // China
    [InlineData("https://kv-forge.vault.usgovcloudapi.net/secrets/s")]  // US Gov
    [InlineData("https://kv-forge.vault.microsoftazure.de/secrets/s")]  // Germany
    [InlineData("https://hsm-forge.managedhsm.azure.net/keys/k/abc")]   // Managed HSM commercial
    public async Task SnapshotAsync_RedactsSovereignAndHsmUris_ByDefault(string uri)
    {
        var doc = CreateTestDocument() with { Developer = uri };
        var filePath = Path.Combine(_tempDir, $"kv-{Guid.NewGuid():N}.json");

        await SeedLoader.SnapshotAsync(doc, filePath, ct: TestContext.Current.CancellationToken);

        var content = await File.ReadAllTextAsync(filePath, TestContext.Current.CancellationToken);
        Assert.DoesNotContain("vault.", content, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("managedhsm", content, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("REDACTED-KV-REF", content);
    }
}
