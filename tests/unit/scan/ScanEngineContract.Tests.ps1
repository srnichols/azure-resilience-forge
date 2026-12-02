#Requires -Version 7.4
#Requires -Modules Pester

# the reusable contract suite of the scan module entrypoint.
# What it guards, for every descriptor whose script exists under the engine root: the script follows the entrypoint
# (-Context, -Options, -Preflight, SupportsShouldProcess); -Preflight answers rows of the documented shape and has no
# side effect; a normal run with the descriptor's option defaults returns one object that is valid under the scan-result contract
# schema, carries the descriptor id, keeps the scan-result contract invariants and gives not-applicable only a documented reason token;
# nothing is written outside ArtifactsDir (not under the scratch root, the engine root or the working tree); and the
# script reaches Azure only through Invoke-ScanAzRest. Here it runs over the mock engine and the mock catalog; groups
# The core-security group to the advanced-security group run it over src/scripts/dr-pipeline/scan-engines with their own data:
#   New-PesterContainer -Path <this file> -Data @{ EngineRoot = ...; CatalogPath = ...; EngineId = @('<descriptor id>') }
# Every parameter has a default, because CI discovers this file with no data. A guard test fails when nothing was
# exercised. Azure is unreachable: a call that is not mocked stops at a fail-closed stand-in.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')]
param(
    [string]$EngineRoot = (Join-Path $PSScriptRoot '..' '..' 'scan' 'mock-engines'),
    [string]$CatalogPath = (Join-Path $PSScriptRoot '..' '..' 'scan' 'fixtures' 'profiles' 'mock-catalog'),
    [string[]]$EngineId = @()
)

BeforeDiscovery {
    $suiteDescriptors = @()
    if (Test-Path -LiteralPath $CatalogPath -PathType Container) {
        $suiteDescriptors = @(Get-ChildItem -LiteralPath $CatalogPath -Filter '*.json' -File | Sort-Object Name | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -Depth 50 })
    }
    $suiteUnits = [System.Collections.Generic.List[object]]::new()
    $suiteScriptNames = [System.Collections.Generic.List[string]]::new()
    foreach ($descriptor in $suiteDescriptors) {
        $implementation = $descriptor.PSObject.Properties['implementation']
        if ($null -eq $implementation -or $null -eq $implementation.Value) { continue }
        $scriptName = [string]$implementation.Value.script
        $suiteScriptNames.Add($scriptName)
        $scriptPath = Join-Path $EngineRoot $scriptName
        if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { continue }
        $suiteUnits.Add(@{ Id = [string]$descriptor.id; Class = [string]$descriptor.class; Path = $scriptPath; Defaults = $descriptor.options.defaults })
    }
    $suiteKnownIds = @($suiteUnits | ForEach-Object { $_.Id })
    $script:Cases = @($suiteUnits | Where-Object { $EngineId.Count -eq 0 -or $_.Id -in $EngineId })
    $suiteUnnamed = @()
    if (Test-Path -LiteralPath $EngineRoot -PathType Container) {
        $suiteUnnamed = @(Get-ChildItem -LiteralPath $EngineRoot -Filter '*.ps1' -File | Where-Object { $_.Name -cnotin $suiteScriptNames } | ForEach-Object { $_.Name })
    }
    $script:Guard = @(@{
            Roots     = "engine root '$EngineRoot', catalog '$CatalogPath'"
            Exercised = $script:Cases.Count
            Unmatched = @($EngineId | Where-Object { $_ -notin $suiteKnownIds })
            Unnamed   = $suiteUnnamed
        })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:CommonPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1'
    $script:SchemaText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json') -Raw
    $script:SuiteEngineRoot = $EngineRoot
    $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $script:ReservedReasons = @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs')
    $script:ForbiddenCommands = @(
        'az', 'az.cmd', 'az.exe', 'Invoke-RestMethod', 'irm', 'Invoke-WebRequest', 'iwr', 'curl', 'wget', 'Start-Process', 'Invoke-Expression', 'iex',
        'Start-Job', 'Start-ThreadJob', 'Invoke-Command', 'Connect-AzAccount', 'Get-AzAccessToken', 'Invoke-AzRestMethod', 'Set-AzContext'
    )

    # git is looked up before the PATH is cut below: on a Linux runner az and git can share a folder, and the cut would take git with it.
    $script:GitPath = (Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source

    # A real az must never run here, and a call that is not mocked must stop at a fail-closed stand-in at global scope.
    $script:SavedPath = $env:PATH
    $script:SavedAzureConfigDir = $env:AZURE_CONFIG_DIR
    $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $separator = [System.IO.Path]::PathSeparator
    $kept = @($env:PATH -split [regex]::Escape($separator) | Where-Object {
            $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'az.cmd') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $_ 'az.exe') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $_ 'az') -PathType Leaf)
        })
    $env:PATH = $kept -join $separator
    $env:AZURE_CONFIG_DIR = Join-Path $TestDrive 'azure-config-empty'
    function global:az { $global:LASTEXITCODE = 99; throw 'az was called: the contract suite must not reach Azure' }

    # The scratch root holds the artifacts folder, the working folder and the temp folder, so a write anywhere in it shows.
    $script:Scratch = Join-Path $TestDrive 'scratch'
    $script:ArtifactsDir = Join-Path $script:Scratch 'artifacts'
    $script:WorkingDir = Join-Path $script:Scratch 'cwd'
    $script:TempDir = Join-Path $script:Scratch 'tmp'
    foreach ($folder in @($script:ArtifactsDir, $script:WorkingDir, $script:TempDir)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    $env:TMP = $script:TempDir
    $env:TEMP = $script:TempDir
    $env:TMPDIR = $script:TempDir

    if (Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue) { throw 'The result schema accepted an empty object, so Test-Json cannot be trusted here.' }

    # No -Force: a mock in this module is kept, and an engine called directly finds the builders and the wrapper.
    Import-Module $script:CommonPath

    function New-ContractContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $zero = '00000000-0000-0000-0000-000000000000'
        $base = "/subscriptions/$zero/resourceGroups/rg-twin/providers"
        [pscustomobject]@{
            RunId               = 'contract-001'
            SubscriptionId      = $zero
            Region              = 'westus3'
            SourceCellRg        = 'rg-source'
            TwinRg              = 'rg-twin'
            CellType            = 'recovery-twin-ephemeral'
            WorkspaceResourceId = ''
            DrillWindow         = [pscustomobject]@{ Start = $null; End = $null }
            RestoredRefs        = @(
                [pscustomobject]@{ kind = 'blob-container'; shape = 'files'; resourceId = "$base/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/c" }
                [pscustomobject]@{ kind = 'file-share'; shape = 'files'; resourceId = "$base/Microsoft.Storage/storageAccounts/stacct/fileServices/default/shares/s" }
                [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = "$base/Microsoft.Compute/virtualMachines/vm1" }
                [pscustomobject]@{ kind = 'sql-database'; shape = 'database'; resourceId = "$base/Microsoft.Sql/servers/sql1/databases/db1" }
                [pscustomobject]@{ kind = 'container-registry'; shape = 'container'; resourceId = "$base/Microsoft.ContainerRegistry/registries/acr1" }
                [pscustomobject]@{ kind = 'ai-corpus'; shape = 'ai-content'; resourceId = "$base/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/corpus" }
            )
            WorkloadShapes      = @('ai-content', 'container', 'database', 'files', 'vm-disk')
            PriorResults        = @()
            ArtifactsDir        = $script:ArtifactsDir
            DeadlineUtc         = [datetime]::UtcNow.AddMinutes(5)
        }
    }

    function ConvertTo-OptionTable {
        param([AllowNull()][object]$Defaults)
        $table = @{}
        if ($null -ne $Defaults) { foreach ($property in $Defaults.PSObject.Properties) { $table[$property.Name] = $property.Value } }
        $table
    }

    # ConvertFrom-Json turns an ISO date into a datetime; a result built in code carries the text.
    function ConvertTo-Instant {
        param([Parameter(Mandatory)][object]$Value)
        if ($Value -is [datetime]) { return [datetimeoffset]::new($Value.ToUniversalTime()) }
        [datetimeoffset]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture)
    }

    # Every file under the folders with its size and time, except what sits under -Except. A change shows as a difference.
    function Get-FileSnapshot {
        param(
            [Parameter(Mandatory)][string[]]$Folder,
            [string]$Except
        )
        $lines = foreach ($root in $Folder) {
            if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
            foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
                if ($Except -and $file.FullName.StartsWith($Except, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                '{0}|{1}|{2}' -f $file.FullName, $file.Length, $file.LastWriteTimeUtc.Ticks
            }
        }
        @($lines | Sort-Object)
    }

    function Get-GitStatus {
        param([string]$Root = $script:RepoRoot)
        if ([string]::IsNullOrEmpty($script:GitPath) -or -not (Test-Path -LiteralPath (Join-Path $Root '.git'))) { return $null }
        $text = @(& $script:GitPath --no-optional-locks -C $Root status --porcelain --untracked-files=all)
        if ($LASTEXITCODE -ne 0) { return $null }
        # The size and time of each listed file too, so a rewrite of a file that git already lists shows as well.
        $rows = foreach ($line in $text) {
            $path = $line.Substring(3).Trim('"')
            if ($path.Contains(' -> ')) { $path = ($path -split ' -> ')[-1] }
            $full = Join-Path $Root $path
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                $item = Get-Item -LiteralPath $full
                '{0}|{1}|{2}|{3}' -f $line.Substring(0, 2), $path, $item.Length, $item.LastWriteTimeUtc.Ticks
            }
            else { $line }
        }
        # A comma keeps a clean tree as an empty array: a bare empty array would reach the caller as $null, "no git".
        return , @($rows | Sort-Object)
    }

    # Runs the action and says what it wrote. IncludeArtifacts is for -Preflight, which may write nothing at all.
    function Get-WriteProblem {
        param(
            [Parameter(Mandatory)][scriptblock]$Action,
            [switch]$IncludeArtifacts,
            [switch]$CheckWorkingTree,
            [string]$GitRoot = $script:RepoRoot
        )
        $except = if ($IncludeArtifacts) { '' } else { $script:ArtifactsDir }
        $watched = @($script:Scratch, $script:SuiteEngineRoot)
        $before = @(Get-FileSnapshot -Folder $watched -Except $except)
        $gitBefore = $null
        if ($CheckWorkingTree) { $gitBefore = Get-GitStatus -Root $GitRoot }
        $null = & $Action
        $after = @(Get-FileSnapshot -Folder $watched -Except $except)
        $problems = [System.Collections.Generic.List[string]]::new()
        foreach ($line in $after) { if ($line -notin $before) { $problems.Add("wrote or changed '$($line.Split('|')[0])'") } }
        foreach ($line in $before) { if ($line -notin $after) { $problems.Add("removed or changed '$($line.Split('|')[0])'") } }
        if ($CheckWorkingTree -and $null -ne $gitBefore) {
            $gitAfter = Get-GitStatus -Root $GitRoot
            foreach ($line in @($gitAfter)) { if ($line -notin $gitBefore) { $problems.Add("changed the working tree: $line") } }
            foreach ($line in $gitBefore) { if ($line -notin @($gitAfter)) { $problems.Add("changed the working tree: $line") } }
        }
        $problems.ToArray()
    }

    function Get-SurfaceProblem {
        param([Parameter(Mandatory)][string]$Path)
        $problems = [System.Collections.Generic.List[string]]::new()
        $command = Get-Command -Name $Path -ErrorAction Stop
        $parameters = $command.Parameters
        $expected = [ordered]@{ Context = [System.Management.Automation.PSObject]; Options = [hashtable]; Preflight = [System.Management.Automation.SwitchParameter] }
        foreach ($name in $expected.Keys) {
            if (-not $parameters.ContainsKey($name)) { $problems.Add("the script has no -$name parameter"); continue }
            if ($parameters[$name].ParameterType -ne $expected[$name]) { $problems.Add("the parameter -$name is not of type $($expected[$name].Name)") }
        }
        if ($parameters.ContainsKey('Context')) {
            $mandatory = @($parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0
            if (-not $mandatory) { $problems.Add('the parameter -Context is not mandatory') }
        }
        if (-not $parameters.ContainsKey('WhatIf')) { $problems.Add('the script does not declare CmdletBinding(SupportsShouldProcess)') }
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $names = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        foreach ($name in ($names | Sort-Object -Unique)) {
            if ($name -in $script:ForbiddenCommands) { $problems.Add("the script calls '$name' directly: Azure is reached only through Invoke-ScanAzRest") }
        }
        $problems.ToArray()
    }

    function Get-PreflightProblem {
        param(
            [Parameter(Mandatory)][string]$Path,
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Options = @{}
        )
        $problems = [System.Collections.Generic.List[string]]::new()
        $rows = $null
        try { $rows = @(& $Path -Context $Context -Options $Options -Preflight) }
        catch { $problems.Add("-Preflight threw: $($_.Exception.Message)"); return $problems.ToArray() }
        $allowed = @('id', 'ok', 'kind', 'message', 'remediation')
        $index = 0
        foreach ($row in $rows) {
            $index++
            if ($null -eq $row -or $row -is [string] -or $row -is [ValueType]) { $problems.Add("preflight row $index is not an object"); continue }
            $names = @($row.PSObject.Properties.Name)
            foreach ($required in @('id', 'ok', 'kind', 'message')) { if ($required -cnotin $names) { $problems.Add("preflight row $index has no '$required'") } }
            foreach ($name in $names) { if ($name -cnotin $allowed) { $problems.Add("preflight row $index has the unknown member '$name'") } }
            if ('id' -cin $names -and ($row.id -isnot [string] -or $row.id -cnotmatch '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])')) { $problems.Add("preflight row $index has an id that is not a token") }
            if ('ok' -cin $names -and $row.ok -isnot [bool]) { $problems.Add("preflight row $index has an ok that is not a boolean") }
            if ('kind' -cin $names -and ($row.kind -isnot [string] -or $row.kind.Length -eq 0)) { $problems.Add("preflight row $index has no kind") }
            if ('message' -cin $names -and $row.message -isnot [string]) { $problems.Add("preflight row $index has a message that is not text") }
            if ('remediation' -cin $names -and $row.remediation -isnot [string]) { $problems.Add("preflight row $index has a remediation that is not text") }
        }
        $problems.ToArray()
    }

    function Get-RunProblem {
        param(
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][string]$Class,
            [Parameter(Mandatory)][string]$Path,
            [Parameter(Mandatory)][hashtable]$Options,
            [Parameter(Mandatory)][pscustomobject]$Context
        )
        $problems = [System.Collections.Generic.List[string]]::new()
        $output = $null
        try { $output = @(& $Path -Context $Context -Options $Options) }
        catch { $problems.Add("the run threw: $($_.Exception.Message)"); return $problems.ToArray() }
        if ($output.Count -ne 1) { $problems.Add("the run returned $($output.Count) objects, expected one"); return $problems.ToArray() }
        $result = $output[0]
        if ($null -eq $result -or $result -is [string] -or $result -is [ValueType]) { $problems.Add('the run did not return a result object'); return $problems.ToArray() }
        $json = ConvertTo-Json -InputObject $result -Depth 20 -Compress
        $schemaErrors = @()
        if (-not (Test-Json -Json $json -Schema $script:SchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaErrors)) {
            $detail = if (@($schemaErrors).Count -gt 0) { $schemaErrors[0].Exception.Message } else { 'no detail' }
            $problems.Add("the result is not valid under the scan-result schema: $detail")
            return $problems.ToArray()
        }
        $parsed = $json | ConvertFrom-Json -Depth 50
        if (-not [string]::Equals([string]$parsed.engine.id, $Id, [System.StringComparison]::Ordinal)) { $problems.Add("the engine id '$($parsed.engine.id)' is not the descriptor id '$Id'") }
        if ((ConvertTo-Instant -Value $parsed.startedAt) -gt (ConvertTo-Instant -Value $parsed.completedAt)) { $problems.Add('startedAt is after completedAt') }
        $state = [string]$parsed.coverage.state
        if ($state -ceq 'complete' -and $parsed.coverage.scope.inspected -ne $parsed.coverage.scope.total) { $problems.Add('a complete result did not inspect everything') }
        $isTriage = [string]::Equals($Class, 'ai-triage', [System.StringComparison]::Ordinal)
        foreach ($finding in @($parsed.findings)) {
            if (-not $isTriage -and $finding.category -ceq 'advisory') { $problems.Add('only an ai-triage module may use the category advisory') }
            if ($isTriage -and $finding.severity -cne 'info') { $problems.Add('an ai-triage module never reports a finding above info') }
        }
        if ($state -ceq 'not-applicable') {
            $reason = [string]$parsed.coverage.reason
            if ($reason -cnotmatch '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])') { $problems.Add("the not-applicable reason '$reason' is not a token") }
            if ($reason -cin $script:ReservedReasons) { $problems.Add("the not-applicable reason '$reason' is one the orchestrator uses for a failure") }
        }
        $problems.ToArray()
    }
}

AfterAll {
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    $env:PATH = $script:SavedPath
    if ($null -eq $script:SavedAzureConfigDir) { Remove-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -Value $script:SavedAzureConfigDir }
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

Describe 'scan engine contract' {

    # An engine that writes a relative path writes into this folder, so the snapshot sees it.
    BeforeEach {
        Push-Location -LiteralPath $script:WorkingDir
    }

    AfterEach {
        Pop-Location
    }

    It 'guard: something was exercised, every EngineId matched and every script is named by a descriptor' -ForEach $script:Guard {
        $Exercised | Should -BeGreaterThan 0 -Because "no descriptor has its script under the engine root ($Roots)"
        $Unmatched | Should -BeNullOrEmpty -Because 'every EngineId must name a descriptor whose script exists'
        $Unnamed | Should -BeNullOrEmpty -Because 'every script under the engine root must be named by a descriptor'
    }

    It '<Id> follows the entrypoint (-Context, -Options, -Preflight, SupportsShouldProcess) and reaches Azure only through Invoke-ScanAzRest' -ForEach $script:Cases {
        @(Get-SurfaceProblem -Path $Path) | Should -BeNullOrEmpty
    }

    It '<Id> answers -Preflight with rows of the documented shape' -ForEach $script:Cases {
        @(Get-PreflightProblem -Path $Path -Context (New-ContractContext) -Options (ConvertTo-OptionTable -Defaults $Defaults)) | Should -BeNullOrEmpty
    }

    It '<Id> answers -Preflight with no side effects' -ForEach $script:Cases {
        $context = New-ContractContext
        $options = ConvertTo-OptionTable -Defaults $Defaults
        @(Get-WriteProblem -IncludeArtifacts -Action { & $Path -Context $context -Options $options -Preflight }) | Should -BeNullOrEmpty
    }

    It '<Id> runs with its option defaults and returns one result that is valid under the scan-result contract, under its descriptor id, with the scan-result contract invariants kept' -ForEach $script:Cases {
        @(Get-RunProblem -Id $Id -Class $Class -Path $Path -Options (ConvertTo-OptionTable -Defaults $Defaults) -Context (New-ContractContext)) | Should -BeNullOrEmpty
    }

    It '<Id> writes nothing outside ArtifactsDir when it runs (scratch root, engine root and working tree)' -ForEach $script:Cases {
        $context = New-ContractContext
        $options = ConvertTo-OptionTable -Defaults $Defaults
        @(Get-WriteProblem -CheckWorkingTree -Action { & $Path -Context $context -Options $options }) | Should -BeNullOrEmpty
    }
}

Describe 'the contract suite can fail (it is run against engines that break the contract)' {

    BeforeEach {
        Push-Location -LiteralPath $script:WorkingDir
    }

    AfterEach {
        Pop-Location
    }

    BeforeAll {
        $script:BadDir = Join-Path $TestDrive 'bad-engines'
        $null = New-Item -ItemType Directory -Path $script:BadDir -Force
        $header = @'
[CmdletBinding(SupportsShouldProcess)]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function New-GoodResult {
    param([string]$Id = 'good-engine', [string]$State = 'complete')
    $now = [datetime]::UtcNow.ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    $scope = [pscustomobject]@{ unit = 'items'; total = 4; inspected = 4; skipped = 0; timedOut = 0; failed = 0 }
    $coverage = if ($State -eq 'complete') { [pscustomobject]@{ state = 'complete'; scope = $scope; fraction = 1 } } else { [pscustomobject]@{ state = $State; reason = 'no-matching-workload'; fraction = 0 } }
    [pscustomobject]@{ schemaVersion = '1.0'; engine = [pscustomobject]@{ id = $Id; version = '1.0.0' }; mode = 'advisory'; required = $false; startedAt = $now; completedAt = $now; durationMs = 0; coverage = $coverage; findings = @() }
}
function New-GoodRow { [pscustomobject]@{ id = 'a-check'; ok = $true; kind = 'customer-config'; message = 'ready' } }
'@
        $engines = [ordered]@{
            'Invoke-GoodEngine.ps1'          = @'
if ($Preflight) { return @(New-GoodRow) }
New-GoodResult
'@
            'Invoke-PreflightWrites.ps1'     = @'
if ($Preflight) { Set-Content -LiteralPath (Join-Path $Context.ArtifactsDir 'preflight-side-effect.txt') -Value 'x'; return @(New-GoodRow) }
New-GoodResult
'@
            'Invoke-BadRows.ps1'             = @'
if ($Preflight) { return @([pscustomobject]@{ id = 'Not A Token'; ok = 'yes'; message = 5; extra = 1 }) }
New-GoodResult
'@
            'Invoke-PreflightThrows.ps1'     = @'
if ($Preflight) { throw 'no permission' }
New-GoodResult
'@
            'Invoke-WrongId.ps1'             = @'
if ($Preflight) { return @(New-GoodRow) }
New-GoodResult -Id 'someone-else'
'@
            'Invoke-TwoObjects.ps1'          = @'
if ($Preflight) { return @(New-GoodRow) }
New-GoodResult
New-GoodResult
'@
            'Invoke-BadSchema.ps1'           = @'
if ($Preflight) { return @(New-GoodRow) }
$result = New-GoodResult
$result.PSObject.Properties.Remove('coverage')
$result
'@
            'Invoke-CompleteShort.ps1'       = @'
if ($Preflight) { return @(New-GoodRow) }
$result = New-GoodResult
$result.coverage.scope.inspected = 3
$result
'@
            'Invoke-ReservedReason.ps1'      = @'
if ($Preflight) { return @(New-GoodRow) }
$result = New-GoodResult -State 'not-applicable'
$result.coverage.reason = 'engine-error'
$result
'@
            'Invoke-UpperCaseReason.ps1'     = @'
if ($Preflight) { return @(New-GoodRow) }
$result = New-GoodResult -State 'not-applicable'
$result.coverage.reason = 'No Matching Workload'
$result
'@
            'Invoke-DocumentedReason.ps1'    = @'
if ($Preflight) { return @(New-GoodRow) }
New-GoodResult -State 'not-applicable'
'@
            'Invoke-WritesElsewhere.ps1'     = @'
if ($Preflight) { return @(New-GoodRow) }
Set-Content -LiteralPath (Join-Path (Get-Location) 'stray-file.txt') -Value 'x'
New-GoodResult
'@
            'Invoke-WritesTemp.ps1'          = @'
if ($Preflight) { return @(New-GoodRow) }
$null = New-TemporaryFile
New-GoodResult
'@
            'Invoke-WritesArtifacts.ps1'     = @'
if ($Preflight) { return @(New-GoodRow) }
Set-Content -LiteralPath (Join-Path $Context.ArtifactsDir 'evidence.txt') -Value 'x'
New-GoodResult
'@
            'Invoke-WritesIntoRepo.ps1'      = @'
if ($Preflight) { return @(New-GoodRow) }
Set-Content -LiteralPath (Join-Path ([string]$Options['target']) 'stray-in-repo.txt') -Value 'x'
New-GoodResult
'@
            'Invoke-CallsAz.ps1'             = @'
if ($Preflight) { return @(New-GoodRow) }
$null = az rest --method get --url '/x'
$null = Invoke-RestMethod -Uri 'https://example.invalid'
New-GoodResult
'@
            'Invoke-NoPreflightSwitch.ps1'   = @'
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{})
'@
        }
        foreach ($name in $engines.Keys) {
            $text = if ($name -ceq 'Invoke-NoPreflightSwitch.ps1') { $engines[$name] } else { $header + "`n" + $engines[$name] }
            [System.IO.File]::WriteAllText((Join-Path $script:BadDir $name), $text, $script:Utf8NoBom)
        }
        $script:BadContext = New-ContractContext
    }

    It 'accepts a good engine in every check' {
        $path = Join-Path $script:BadDir 'Invoke-GoodEngine.ps1'
        @(Get-SurfaceProblem -Path $path) | Should -BeNullOrEmpty
        @(Get-PreflightProblem -Path $path -Context $script:BadContext) | Should -BeNullOrEmpty
        @(Get-WriteProblem -IncludeArtifacts -Action { & $path -Context $script:BadContext -Preflight }) | Should -BeNullOrEmpty
        @(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path $path -Options @{} -Context $script:BadContext) | Should -BeNullOrEmpty
        @(Get-WriteProblem -Action { & $path -Context $script:BadContext -Options @{} }) | Should -BeNullOrEmpty
    }

    It 'accepts a not-applicable result with a documented reason token' {
        @(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-DocumentedReason.ps1') -Options @{} -Context $script:BadContext) | Should -BeNullOrEmpty
    }

    It 'accepts a write inside ArtifactsDir' {
        $path = Join-Path $script:BadDir 'Invoke-WritesArtifacts.ps1'
        @(Get-WriteProblem -Action { & $path -Context $script:BadContext -Options @{} }) | Should -BeNullOrEmpty
        Remove-Item -LiteralPath (Join-Path $script:ArtifactsDir 'evidence.txt') -Force -ErrorAction SilentlyContinue
    }

    It 'catches a preflight that writes a file' {
        $path = Join-Path $script:BadDir 'Invoke-PreflightWrites.ps1'
        $problems = @(Get-WriteProblem -IncludeArtifacts -Action { & $path -Context $script:BadContext -Options @{} -Preflight })
        Remove-Item -LiteralPath (Join-Path $script:ArtifactsDir 'preflight-side-effect.txt') -Force -ErrorAction SilentlyContinue
        $problems | Should -Not -BeNullOrEmpty
        $problems[0] | Should -Match 'preflight-side-effect.txt'
    }

    It 'catches a preflight with rows of the wrong shape' {
        $problems = @(Get-PreflightProblem -Path (Join-Path $script:BadDir 'Invoke-BadRows.ps1') -Context $script:BadContext)
        ($problems -join '; ') | Should -Match "has no 'kind'"
        ($problems -join '; ') | Should -Match 'id that is not a token'
        ($problems -join '; ') | Should -Match 'ok that is not a boolean'
        ($problems -join '; ') | Should -Match 'message that is not text'
        ($problems -join '; ') | Should -Match "unknown member 'extra'"
    }

    It 'catches a preflight that throws' {
        ((@(Get-PreflightProblem -Path (Join-Path $script:BadDir 'Invoke-PreflightThrows.ps1') -Context $script:BadContext)) -join '; ') | Should -Match '-Preflight threw: no permission'
    }

    It 'catches a result under another engine id' {
        ((@(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-WrongId.ps1') -Options @{} -Context $script:BadContext)) -join '; ') | Should -Match "is not the descriptor id 'good-engine'"
    }

    It 'catches a run that returns two objects' {
        ((@(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-TwoObjects.ps1') -Options @{} -Context $script:BadContext)) -join '; ') | Should -Match 'returned 2 objects'
    }

    It 'catches a result that breaks the scan-result schema' {
        ((@(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-BadSchema.ps1') -Options @{} -Context $script:BadContext)) -join '; ') | Should -Match 'not valid under the scan-result schema'
    }

    It 'catches a complete result that did not inspect everything' {
        ((@(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-CompleteShort.ps1') -Options @{} -Context $script:BadContext)) -join '; ') | Should -Match 'did not inspect everything'
    }

    It 'catches a not-applicable reason that is reserved or not a token' {
        ((@(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-ReservedReason.ps1') -Options @{} -Context $script:BadContext)) -join '; ') | Should -Match "reason 'engine-error' is one the orchestrator uses"
        ((@(Get-RunProblem -Id 'good-engine' -Class 'posture' -Path (Join-Path $script:BadDir 'Invoke-UpperCaseReason.ps1') -Options @{} -Context $script:BadContext)) -join '; ') | Should -Match 'is not a token'
    }

    It 'catches a write to the working folder and a write to the temp folder' {
        $stray = @(Get-WriteProblem -Action { & (Join-Path $script:BadDir 'Invoke-WritesElsewhere.ps1') -Context $script:BadContext -Options @{} })
        Remove-Item -LiteralPath (Join-Path $script:WorkingDir 'stray-file.txt') -Force -ErrorAction SilentlyContinue
        ($stray -join '; ') | Should -Match 'stray-file.txt'
        $temp = @(Get-WriteProblem -Action { & (Join-Path $script:BadDir 'Invoke-WritesTemp.ps1') -Context $script:BadContext -Options @{} })
        Get-ChildItem -LiteralPath $script:TempDir -File -Force | Remove-Item -Force
        $temp | Should -Not -BeNullOrEmpty
    }

    It 'runs git by the path found before the PATH was cut, so a cut that takes the folder of git with it does not hide the working tree' -Skip:($null -eq (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        $repo = Join-Path $TestDrive 'status-repo'
        $null = New-Item -ItemType Directory -Path $repo -Force
        & $script:GitPath -C $repo init --quiet
        $savedPath = $env:PATH
        try {
            $env:PATH = Join-Path $TestDrive 'a-folder-with-nothing-in-it'
            $status = Get-GitStatus -Root $repo
        }
        finally { $env:PATH = $savedPath }
        ($null -ne $status) | Should -BeTrue -Because 'Get-GitStatus answers $null when it cannot run git, and the working tree check then looks at nothing'
        @($status).Count | Should -Be 0
    }

    It 'catches a write into the working tree, also the rewrite of a file that git already lists' -Skip:($null -eq (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        $repo = Join-Path $TestDrive 'throwaway-repo'
        $null = New-Item -ItemType Directory -Path $repo -Force
        & $script:GitPath -C $repo init --quiet
        $path = Join-Path $script:BadDir 'Invoke-WritesIntoRepo.ps1'
        $options = @{ target = $repo }
        $first = @(Get-WriteProblem -CheckWorkingTree -GitRoot $repo -Action { & $path -Context $script:BadContext -Options $options })
        ($first -join '; ') | Should -Match 'changed the working tree'
        Start-Sleep -Milliseconds 50
        $second = @(Get-WriteProblem -CheckWorkingTree -GitRoot $repo -Action { & $path -Context $script:BadContext -Options $options })
        ($second -join '; ') | Should -Match 'changed the working tree' -Because 'the file is listed already, and its rewrite still shows'
    }

    It 'catches a script that calls az or an HTTP cmdlet directly' {
        $problems = @(Get-SurfaceProblem -Path (Join-Path $script:BadDir 'Invoke-CallsAz.ps1'))
        ($problems -join '; ') | Should -Match "calls 'az' directly"
        ($problems -join '; ') | Should -Match "calls 'Invoke-RestMethod' directly"
    }

    It 'catches a script that lacks the -Preflight switch' {
        ((@(Get-SurfaceProblem -Path (Join-Path $script:BadDir 'Invoke-NoPreflightSwitch.ps1'))) -join '; ') | Should -Match 'no -Preflight parameter'
    }
}
