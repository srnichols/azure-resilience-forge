#Requires -Version 7.2

<#
.SYNOPSIS
    Runs the Pester tests of a folder in one pwsh process, with one Invoke-Pester call for each top-level folder of it, and exits 1 when a test, a block or a container failed.

.DESCRIPTION
    One Invoke-Pester call over the whole of tests/unit keeps the results and the script scope of every container until the call ends, about 100 KB for each test, so the memory of a long run grows with the
    number of tests and can reach the limit of a small runner. A call for each folder lets Pester release the containers of a folder when its call returns, and the collection after the call frees them.

    The tests still run in one process and in the order of one call (the entries of the folder by name, ordinal and ignoring the letter case; a *.Tests.ps1 file at the top of the folder is a chunk of its own, in its
    place by name), because what an earlier file leaves behind (a module, a variable, the path, the environment) is part of what the suite has to survive. One result file is written for each call, and the last
    line is the one that a single call would have printed: Pester: Passed=... Failed=... FailedBlocks=... FailedContainers=... Skipped=... Result=...

    The CI workflow (.github/workflows/ci-powershell.yml) runs the suite in shards, to shorten the wait: -ShardCount n -ShardIndex i runs shard i of n, in a process of its own, with the chunks that it was dealt.
    The chunks are dealt out heaviest first, each to the shard with the least planned time so far (the seconds of -WeightFile; a chunk that the file does not name counts for its default), so that the shards finish
    together, and a tie goes to the lower shard. A shard keeps the order of the suite, and every shard makes the same deal from the same tree, so every chunk runs in exactly one shard. What an earlier folder leaves
    behind is then seen only by the later folders of its own shard; a run of the whole suite in one process (no -ShardCount) is the one that finds what a folder leaves for a folder of another shard.

.PARAMETER Path
    The folder of the tests; tests/unit by default.

.PARAMETER ResultDirectory
    The folder that receives one result file for each call; pester-results by default. It is made when it is missing.

.PARAMETER ResultFormat
    NUnitXml or JUnitXml.

.PARAMETER Verbosity
    The verbosity of Pester; Detailed by default.

.PARAMETER Include
    Wildcard patterns for the names of the chunks to run (a folder name or a test file name); every chunk by default. It is for a run of a part of the suite, on a workstation.

.PARAMETER ShardCount
    The number of shards that the chunks are dealt to; 1 (no sharding) by default.

.PARAMETER ShardIndex
    The shard to run, 1 to ShardCount; 1 by default. A shard with no chunk (more shards than chunks) runs nothing and exits 0.

.PARAMETER WeightFile
    The JSON file of the planned seconds of each chunk: {"default": 60, "chunks": {"scan": 90, ...}}. Invoke-UnitTestSuite.weights.json beside this script by default. A name of the file that no chunk has is
    ignored. Without a file every chunk counts the same.

.PARAMETER ListOnly
    Prints the shard line and the chunks of the shard with their planned seconds, and exits 0 without running a test.

.EXAMPLE
    ./scripts/Invoke-UnitTestSuite.ps1

    Runs the whole of tests/unit in one process, as a push to main does.

.EXAMPLE
    ./scripts/Invoke-UnitTestSuite.ps1 -Include 'scan*' -Verbosity Normal

    Runs only the folders of tests/unit whose name starts with scan.

.EXAMPLE
    ./scripts/Invoke-UnitTestSuite.ps1 -ShardCount 4 -ShardIndex 2 -ListOnly

    Lists the chunks that shard 2 of 4 would run, with their planned seconds.
#>
[CmdletBinding()]
param(
    [string]$Path = 'tests/unit',
    [string]$ResultDirectory = 'pester-results',
    [ValidateSet('NUnitXml', 'JUnitXml')][string]$ResultFormat = 'NUnitXml',
    [ValidateSet('Normal', 'Detailed', 'Diagnostic', 'None')][string]$Verbosity = 'Detailed',
    [string[]]$Include = @(),
    [ValidateRange(1, 64)][int]$ShardCount = 1,
    [ValidateRange(1, 64)][int]$ShardIndex = 1,
    [string]$WeightFile = (Join-Path $PSScriptRoot 'Invoke-UnitTestSuite.weights.json'),
    [switch]$ListOnly
)

$ErrorActionPreference = 'Stop'
if ($ShardIndex -gt $ShardCount) { throw "ShardIndex $ShardIndex is above ShardCount $ShardCount." }

function Get-SuiteChunk {
    <#
    .SYNOPSIS
        The chunks of a folder in the order that they run: its folders that hold a test file, anywhere below them, and its test files, by name.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileSystemInfo[]])]
    param([Parameter(Mandatory)][string]$Folder)

    $entries = [System.Collections.Generic.List[System.IO.FileSystemInfo]]::new()
    foreach ($entry in Get-ChildItem -LiteralPath $Folder) {
        if ($entry.PSIsContainer) {
            if ($null -ne (Get-ChildItem -LiteralPath $entry.FullName -Recurse -File -Filter '*.Tests.ps1' | Select-Object -First 1)) { $entries.Add($entry) }
        }
        elseif ($entry.Name -like '*.Tests.ps1') { $entries.Add($entry) }
    }
    $entries.Sort([System.Comparison[System.IO.FileSystemInfo]] { param($left, $right) [string]::Compare($left.Name, $right.Name, [System.StringComparison]::OrdinalIgnoreCase) })
    $entries.ToArray()
}

function Get-ChunkWeight {
    <#
    .SYNOPSIS
        The planned seconds of each chunk, by name: the weight file's figure, the file's default for a chunk that it does not name, and 1 for every chunk when there is no file.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][System.IO.FileSystemInfo[]]$Chunk, [Parameter(Mandatory)][string]$File)

    $named = @{}
    $default = 1.0
    if (Test-Path -LiteralPath $File -PathType Leaf) {
        $weights = Get-Content -LiteralPath $File -Raw | ConvertFrom-Json -AsHashtable
        if ($weights.ContainsKey('default')) { $default = [double]$weights['default'] }
        if ($weights.ContainsKey('chunks')) { foreach ($pair in $weights['chunks'].GetEnumerator()) { $named[[string]$pair.Key] = [double]$pair.Value } }
    }
    $weight = @{}
    foreach ($entry in $Chunk) { $weight[$entry.Name] = if ($named.ContainsKey($entry.Name)) { $named[$entry.Name] } else { $default } }
    $weight
}

function Get-ShardChunk {
    <#
    .SYNOPSIS
        The chunks of one shard, in the order of the suite. The chunks are dealt out heaviest first, each to the shard with the least planned time so far, and a tie goes to the lower shard: the shards finish
        together, and every run makes the same deal from the same chunks and weights.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileSystemInfo[]])]
    param(
        [Parameter(Mandatory)][System.IO.FileSystemInfo[]]$Chunk,
        [Parameter(Mandatory)][hashtable]$Weight,
        [Parameter(Mandatory)][ValidateRange(1, 64)][int]$Count,
        [Parameter(Mandatory)][ValidateRange(1, 64)][int]$Index
    )

    $heaviestFirst = [System.Collections.Generic.List[System.IO.FileSystemInfo]]::new($Chunk)
    $heaviestFirst.Sort([System.Comparison[System.IO.FileSystemInfo]] {
            param($left, $right)
            $byWeight = ([double]$Weight[$right.Name]).CompareTo([double]$Weight[$left.Name])
            if ($byWeight -ne 0) { $byWeight } else { [string]::Compare($left.Name, $right.Name, [System.StringComparison]::OrdinalIgnoreCase) }
        })
    $planned = [double[]]::new($Count)
    $shardOf = @{}
    foreach ($entry in $heaviestFirst) {
        $lightest = 0
        for ($shard = 1; $shard -lt $Count; $shard++) {
            if ($planned[$shard] -lt $planned[$lightest]) { $lightest = $shard }
        }
        $planned[$lightest] += [double]$Weight[$entry.Name]
        $shardOf[$entry.Name] = $lightest + 1
    }
    @($Chunk | Where-Object { $shardOf[$_.Name] -eq $Index })
}

if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
    Write-Output "No $Path directory: skipping"
    exit 0
}
$chunks = @(Get-SuiteChunk -Folder $Path)
# pwsh -File hands an array parameter over as one text with commas, so every pattern is split on them.
$pattern = @($Include | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($pattern.Count -gt 0) {
    $chunks = @(foreach ($chunk in $chunks) {
            foreach ($one in $pattern) {
                if ($chunk.Name -like $one) { $chunk; break }
            }
        })
}
if ($chunks.Count -eq 0) {
    Write-Output "No test file under ${Path}$(if ($pattern.Count -gt 0) { ' that matches ' + ($pattern -join ', ') }): skipping"
    exit 0
}
if ($ShardCount -gt 1 -or $ListOnly) {
    $weight = Get-ChunkWeight -Chunk $chunks -File $WeightFile
    $total = $chunks.Count
    if ($ShardCount -gt 1) { $chunks = @(Get-ShardChunk -Chunk $chunks -Weight $weight -Count $ShardCount -Index $ShardIndex) }
    $planned = 0.0
    foreach ($chunk in $chunks) { $planned += $weight[$chunk.Name] }
    Write-Output ('Shard {0} of {1}: {2} of {3} chunks, planned {4} s' -f $ShardIndex, $ShardCount, $chunks.Count, $total, [int][math]::Round($planned))
    if ($ListOnly) {
        foreach ($chunk in $chunks) { Write-Output ('  {0} ({1} s)' -f $chunk.Name, [int][math]::Round($weight[$chunk.Name])) }
        exit 0
    }
    if ($chunks.Count -eq 0) {
        Write-Output "No chunk for shard $ShardIndex of ${ShardCount}: skipping"
        exit 0
    }
}
$loadedPester = @(Get-Module -Name Pester | Sort-Object -Property Version -Descending)[0]
# A Pester that the caller loaded is used as it is: importing another version into the same process fails on the assembly that is already loaded.
if ($null -eq $loadedPester) { Import-Module Pester -MinimumVersion 5.5 }
elseif ($loadedPester.Version -lt [version]'5.5') { throw "Pester $($loadedPester.Version) is loaded and this script needs 5.5 or later." }
[void](New-Item -ItemType Directory -Path $ResultDirectory -Force)

$sum = [ordered]@{ Passed = 0; Failed = 0; FailedBlocks = 0; FailedContainers = 0; Skipped = 0 }
$failedChunk = [System.Collections.Generic.List[string]]::new()
$index = 0
foreach ($chunk in $chunks) {
    $index++
    $configuration = New-PesterConfiguration
    $configuration.Run.Path = $chunk.FullName
    $configuration.Run.PassThru = $true
    $configuration.Output.Verbosity = $Verbosity
    $configuration.TestResult.Enabled = $true
    $configuration.TestResult.OutputFormat = $ResultFormat
    $configuration.TestResult.OutputPath = Join-Path $ResultDirectory ('{0:D3}-{1}.xml' -f $index, ($chunk.Name -replace '\.Tests\.ps1$', ''))
    $result = Invoke-Pester -Configuration $configuration

    $sum.Passed += $result.PassedCount
    $sum.Failed += $result.FailedCount
    $sum.FailedBlocks += $result.FailedBlocksCount
    $sum.FailedContainers += $result.FailedContainersCount
    $sum.Skipped += $result.SkippedCount
    # A BeforeAll or AfterAll that throws fails its block or container and leaves FailedCount at 0, so all three counts decide.
    if ($result.FailedCount -gt 0 -or $result.FailedBlocksCount -gt 0 -or $result.FailedContainersCount -gt 0) { $failedChunk.Add($chunk.Name) }
    $line = '{0}: Passed={1} Failed={2} FailedBlocks={3} FailedContainers={4} Skipped={5}' -f $chunk.Name, $result.PassedCount, $result.FailedCount, $result.FailedBlocksCount, $result.FailedContainersCount, $result.SkippedCount

    # What the call kept is released here: the next folder starts from what the tests of the earlier ones left in the process, not from what Pester kept of them.
    $result = $null
    $configuration = $null
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    Write-Output ('{0} (chunk {1} of {2}, process memory {3} MB)' -f $line, $index, $chunks.Count, [int]((Get-Process -Id $PID).WorkingSet64 / 1MB))
}

$failed = $failedChunk.Count -gt 0
Write-Output ('Pester: Passed={0} Failed={1} FailedBlocks={2} FailedContainers={3} Skipped={4} Result={5}' -f $sum.Passed, $sum.Failed, $sum.FailedBlocks, $sum.FailedContainers, $sum.Skipped, $(if ($failed) { 'Failed' } else { 'Passed' }))
if ($failed) {
    Write-Output ('Failed in: ' + ($failedChunk -join ', '))
    exit 1
}
