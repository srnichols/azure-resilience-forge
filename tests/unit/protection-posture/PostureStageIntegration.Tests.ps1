#Requires -Version 7.4
#Requires -Modules Pester

# The chain test of the protection-posture group: the eight real stage modules of the protection-posture group run through the real stage-module framework orchestrator (contracts: the stage-result contract, the stage-descriptor contract and the posture report).
# What it guards, case by case:
#   - nothing stands in front of a library: no stub of tests/protection-posture/_common.ps1 is defined, so the scripts resolve the four shared functions to the real libraries;
#   - eight descriptor rows for the stage protect in each of the five CELL types, with the defaults of the descriptors (advisory, not required, weight 0; air-gap-pattern on only
#     in forensic and the two recovery twins); only the enabled modules run: seven results where air-gap-pattern is off, eight where it is on and, for the other two types, in
#     a profile that enables it; every result is a valid stage-module result, the gate passes a clean world, and every recorded call is a GET or the query POST of Resource Graph;
#   - Get-StagePlan names the same eight rows and the same on/off state;
#   - a module that throws is unavailable(engine-error) and the rest still run;
#   - Get-ProtectionPosture over the results of the orchestrator validates against protection-posture.schema.json and takes each fact from the module that owns it;
#   - the artifact of every module validates against the closed posture-module-artifact.schema.json;
#   - the real functions answer the six interfaces PIF-1 to PIF-6 with what the chain produced;
#   - a standalone call of Get-ProtectionPosture builds a context that the real orchestrator accepts, and reads nothing but GET and the query POST; it selects the eight modules of
#     group the protection-posture group (the reasons are the inventory's alone, with a profile of every group as well), a row of another group that is gate and required does not block it, and a row of
#     the group that is gate and required still does; a call with a context counts every enabled row;
#   - the words: a facts coverage whose state no module can read ends each of the eight unavailable(engine-error) with no read after
#     the facts, the reasons of the coverage, one wrong spelling of each service word that the modules read next to its documented
#     spelling, the manifest provider, the order of the reasons, the closed registry of the 23 check ids with the severity of the baseline for every variant, the cap of a
#     preview region, the meaning of an override of one vault or of every vault, and the findings that the real facts give (no fallback read on real facts, and the duration of a Locked
#     or Unlocked vault never compared on real facts: one info note, the detail not-evaluated).
# A wrong spelling reaches a module in the way that the service would deliver it: through the real facts library and the fake az where the library keeps the word, and through
# the one double of Get-VaultFacts (a copy of the real facts with one word changed) where the real library would map it to the documented word before the module sees it.
# Azure is a fake az (a global function that records every call; restored after each test); the data is synthetic (tests/protection-posture/fixtures/profiles/PostureWorldKit.ps1). The
# protect folder of master holds the modules of other groups too, and the two replication modules of the replication-restore group are on by default: the tests that run the stage name the eight by id, a
# standalone call of Get-ProtectionPosture selects the eight by the group of their descriptor, and a call with a context counts every enabled row.

BeforeDiscovery {
    $script:CellTypeCase = @(
        @{ CellType = 'validation-twin'; AirGap = $false; Count = 7 }
        @{ CellType = 'analytics'; AirGap = $false; Count = 7 }
        @{ CellType = 'forensic'; AirGap = $true; Count = 8 }
        @{ CellType = 'recovery-twin-ephemeral'; AirGap = $true; Count = 8 }
        @{ CellType = 'recovery-twin-persistent'; AirGap = $true; Count = 8 }
    )
    $script:ModuleAll = [string[]]@('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
    $script:ModuleVault = [string[]]@('vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'driver' 'hooks' 'DriverTestSupport.ps1')
    # What one Pester process may hold from the other files: the repository modules that are loaded before this file loads anything stay, and AfterAll puts the table back.
    $script:ModulesBefore = Get-ModuleTable
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' '_common.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'restore-readiness' 'PostureTestSupport.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'profiles' 'PostureWorldKit.ps1')
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($module in 'ScanJson', 'ScanEngine.Common', 'ScanQuery', 'StageModule.Common', 'StageProfile', 'StageOrchestrator', 'VaultFacts', 'ProtectionPosture') {
        Import-Module (Join-Path $script:LibRoot "$module.psm1")
    }
    $script:ProfileRoot = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'profiles'
    $script:HistoryPath = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'inventory' 'history' 'empty-array.json'
    $script:ReportSchema = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'protection-posture.schema.json'
    $script:ArtifactSchema = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'
    $script:BaselinePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
    $script:PlanScript = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Get-StagePlan.ps1'
    $script:ModuleFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'

    $script:World = $null
    $script:Az = $null
    $script:AzSaved = $null
    $script:BaselineDocument = $null
    $script:FactsJsonCache = @{}

    # A root of wrapper scripts: each forwards -Context, -Options and -Preflight to the real script of its module by its absolute path, and the one named by ThrowId throws
    # in its body (its preflight still goes to the real script).
    function Build-WrapperRoot {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Directory, [string]$ThrowId = '')

        $null = New-Item -ItemType Directory -Path $Directory -Force
        foreach ($id in (Get-PostureWorldModuleId)) {
            $real = (Join-Path $script:ModuleFolder "$id.ps1").Replace("'", "''")
            $head = "[CmdletBinding()]`r`nparam([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight)`r`nif (`$Preflight) { & '$real' -Context `$Context -Options `$Options -Preflight; return }`r`n"
            $tail = if ($id -ceq $ThrowId) { "throw 'a module that throws'`r`n" } else { "& '$real' -Context `$Context -Options `$Options`r`n" }
            [System.IO.File]::WriteAllText((Join-Path $Directory "$id.ps1"), $head + $tail, [System.Text.UTF8Encoding]::new($false))
        }
        $Directory
    }

    function Get-RunDirectory {
        [CmdletBinding()]
        [OutputType([string])]
        param()
        Join-Path $TestDrive ('run-' + [guid]::NewGuid().ToString('N'))
    }

    # What a module says about the clean world: the vault of the clean world is Locked and the facts library reads no immutability policy, so vault-immutability gives one info note for
    # each vault (the duration was not compared) and every other module gives nothing.
    function Get-CleanWorldFindingCount {
        [CmdletBinding()]
        [OutputType([int])]
        param([Parameter(Mandatory)][string]$Id, [int]$Vault = 1)

        if ([string]::Equals($Id, 'vault-immutability', [System.StringComparison]::Ordinal)) { return $Vault }
        0
    }

    # Every row that the resolver gives for the protect stage of a cell type, whatever the group of the module: a profile of every group. The twin is off for the two modules that
    # read it, as in a standalone call. Call it inside @(): the rows come back one by one.
    function Get-ProtectRowOfEveryGroup {
        [CmdletBinding()]
        [OutputType([object[]])]
        param([string]$CellType = 'validation-twin')

        $rows = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType $CellType -Stage protect)
        foreach ($item in $rows) { if (@('restore-readiness', 'air-gap-pattern') -ccontains $item.id) { $item.options['useTwinContext'] = $false } }
        $rows
    }

    # The same rows with the row of one module made a gate that is required (mode gate, required, enabled): what an operator can set in a manifest. Call it inside @().
    function Get-RowWithGate {
        [CmdletBinding()]
        [OutputType([object[]])]
        param([Parameter(Mandatory)][object[]]$Row, [Parameter(Mandatory)][string]$Id)

        foreach ($item in $Row) {
            if ($item.id -cne $Id) { $item; continue }
            $copy = [ordered]@{}
            foreach ($property in $item.PSObject.Properties) { $copy[$property.Name] = $property.Value }
            $copy['enabled'] = $true
            $copy['mode'] = 'gate'
            $copy['required'] = $true
            [pscustomobject]$copy
        }
    }

    # A world with one vault (a Recovery Services vault, or a Backup vault) of the clean world, with the changes of -Override on its spec, and optionally one protected VM item
    # (-Points: the recovery point list of recovery-points.json that its reply holds).
    function Build-OneVaultWorld {
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([string]$Kind = 'RecoveryServices', [hashtable]$Override = @{}, [switch]$Item, [string]$Points = 'vault-and-snapshot')

        $name = if ($Kind -ceq 'Backup') { 'bv-world-1' } else { 'rsv-world-1' }
        $merged = @{ Kind = $Kind; Name = $name }
        foreach ($key in $Override.Keys) { $merged[[string]$key] = $Override[$key] }
        $world = Build-PostureWorld
        $null = Add-PostureWorldVault -World $world -Spec (Get-PostureWorldVaultSpec -Override $merged)
        if ($Item) { $null = Add-PostureWorldItem -World $world -VaultName ([string]$merged['Name']) -Name 'vm-example-1' -Source 'workload' -Points $Points }
        $world
    }

    function Get-FactsJson {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][hashtable]$World)

        ConvertTo-Json -InputObject (Get-PostureWorldFacts -World $World -ArtifactsDir (Get-RunDirectory)) -Depth 20
    }

    function Copy-Facts {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The facts of a vault are what the interface table calls them (PIF-1, Get-VaultFacts).')]
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$Json)

        ConvertFrom-Json -InputObject $Json -Depth 20
    }

    # Edit-PostureWorldFact with the text '<null>' as the sign of a null (a null inside the data of a test row is dropped or tolerated, depending on where it stands).
    function Edit-Facts {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The facts of a vault are what the interface table calls them (PIF-1, Get-VaultFacts).')]
        [CmdletBinding()]
        [OutputType([void])]
        param([Parameter(Mandatory)][pscustomobject]$Facts, [Parameter(Mandatory)][object[]]$Path, [AllowNull()][object]$Value)

        $planted = if ($Value -is [string] -and $Value -ceq '<null>') { $null } else { $Value }
        Edit-PostureWorldFact -Facts $Facts -Path $Path -Value $planted
    }

    # The severity that the baseline file gives a check, or a variant of its detail (severityByDetail): what a finding of the real modules must carry.
    function Get-BaselineSeverity {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Check, [string]$Variant = '')

        if ($null -eq $script:BaselineDocument) { $script:BaselineDocument = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:BaselinePath)) -Depth 20 }
        $entry = $script:BaselineDocument.checks.$Check
        if ($Variant.Length -gt 0 -and $null -ne $entry.PSObject.Properties['severityByDetail'] -and $null -ne $entry.severityByDetail.PSObject.Properties[$Variant]) { return [string]$entry.severityByDetail.$Variant }
        [string]$entry.severity
    }

    function Assert-Outcome {
        [CmdletBinding()]
        [OutputType([void])]
        param([Parameter(Mandatory)][pscustomobject]$Result, [Parameter(Mandatory)][string]$State, [string]$Reason = '', [hashtable]$Scope = @{}, [string]$Because = '')

        $Result.coverage.state | Should -BeExactly $State -Because $Because
        if ($Reason.Length -gt 0) { $Result.coverage.reason | Should -BeExactly $Reason -Because $Because }
        foreach ($key in $Scope.Keys) { $Result.coverage.scope.$key | Should -Be $Scope[$key] -Because "$Because (scope $key)" }
    }

    function Get-FindingId {
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        [string[]]@($Result.findings | ForEach-Object { [string]$_.id })
    }

    # A unit that no rule understood: never complete, never a finding, counted in scope.failed, with the reason engine-error unless another is given.
    function Assert-FailedUnit {
        [CmdletBinding()]
        [OutputType([void])]
        param([Parameter(Mandatory)][pscustomobject]$Result, [string]$Reason = 'engine-error', [string]$Because = '')

        $Result.coverage.state | Should -BeIn @('partial', 'unavailable') -Because $Because
        $Result.coverage.reason | Should -BeExactly $Reason -Because $Because
        $Result.coverage.scope.failed | Should -BeGreaterThan 0 -Because $Because
        @($Result.findings).Count | Should -Be 0 -Because "$Because (a unit that was not understood gives no finding)"
    }

    # The fake az of a world, for the length of a test: Enter-World installs it, Exit-World (the AfterEach of every block that uses it) takes it out and judges what it saw.
    function Enter-World {
        [CmdletBinding()]
        [OutputType([void])]
        param([Parameter(Mandatory)][hashtable]$World)

        if ($null -ne $script:AzSaved) { Exit-World }
        $script:World = $World
        $script:Az = Build-PostureWorldAzState -World $World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    function Exit-World {
        [CmdletBinding()]
        [OutputType([void])]
        param()

        if ($null -eq $script:AzSaved) { return }
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:AzSaved = $null
        $script:Az.Violations.Count | Should -Be 0 -Because 'the fake az saw only arguments that the Windows shim passes safely'
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('every call had an answer; the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    # The real facts of the clean world of one vault (a Recovery Services vault, a Backup vault) or of two, read once and kept as text: a test takes a copy and changes one word.
    function Get-CleanFactsJson {
        [CmdletBinding()]
        [OutputType([string])]
        param([ValidateSet('RecoveryServices', 'Backup', 'Two')][string]$Kind = 'RecoveryServices')

        if (-not $script:FactsJsonCache.ContainsKey($Kind)) {
            if ($null -ne $script:AzSaved) { throw 'The facts of the clean world are read once at the start of the file, before the fake az of any test is installed.' }
            $world = Build-OneVaultWorld -Kind $(if ($Kind -ceq 'Backup') { 'Backup' } else { 'RecoveryServices' })
            if ($Kind -ceq 'Two') { $null = Add-PostureWorldVault -World $world -Spec (Get-PostureWorldVaultSpec -Override @{ Name = 'rsv-world-2' }) }
            $script:FactsJsonCache[$Kind] = Get-FactsJson -World $world
        }
        $script:FactsJsonCache[$Kind]
    }

    # Read now, while no fake az is installed (a fake installed inside another one kills the outer fake: see Get-PostureWorldFacts).
    foreach ($kind in 'RecoveryServices', 'Backup', 'Two') { $null = Get-CleanFactsJson -Kind $kind }

    # A record of the drill history in the documented form, and a file of records under the drive of the test.
    function Get-HistoryRecord {
        [CmdletBinding()]
        [OutputType([System.Collections.Specialized.OrderedDictionary])]
        param([string]$Outcome = 'pass', [string]$CompletedAt = '2026-11-10T01:00:00Z', [object[]]$Restored = @())

        [ordered]@{ runId = 'run-example-' + [guid]::NewGuid().ToString('N').Substring(0, 8); completedAt = $CompletedAt; outcome = $Outcome; cellId = 'cell-example-1'; restored = $Restored }
    }

    function Write-HistoryFile {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][object[]]$Record)

        $directory = Join-Path $TestDrive 'history'
        $null = New-Item -ItemType Directory -Path $directory -Force
        $path = Join-Path $directory ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject @($Record) -Depth 8), [System.Text.UTF8Encoding]::new($false))
        $path
    }
}

AfterAll {
    Restore-ModuleTable -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'nothing stands in front of a library' {
    It 'defines none of the stubs of tests/protection-posture/_common.ps1: the scripts of the eight modules resolve the shared functions to the real libraries' {
        $source = Get-PostureStubSource
        foreach ($name in $source.Keys) {
            $command = @(Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue)[0]
            if ($null -ne $command) { $command.ScriptBlock.ToString() | Should -Not -BeExactly ([string]$source[$name]) -Because "$name is the stub of the group, and the chain test runs against no stub" }
        }
    }

    It 'has no function of the name of a shared function at all in the global scope, so each script imports its libraries by itself' {
        foreach ($name in @('Get-VaultFacts', 'Read-PostureBaseline', 'New-PostureFinding', 'Resolve-PostureOverride')) {
            $global = @(Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue | Where-Object { $null -eq $_.Module })
            $global.Count | Should -Be 0 -Because "a global function $name would be what the scripts run against"
        }
    }
}

Describe 'the eight descriptor rows of the stage protect' {
    It 'resolves the eight rows of the protection-posture group for <CellType>, with the defaults of the descriptors, and air-gap-pattern on only where the descriptors say' -ForEach $script:CellTypeCase {
        $rows = @(Get-PostureWorldRow -CellType $CellType -TwinContext)
        $rows.Count | Should -Be 8
        (@($rows | ForEach-Object { $_.id }) -join ',') | Should -BeExactly ((Get-PostureWorldModuleId) -join ',')
        foreach ($row in $rows) {
            $row.stage | Should -BeExactly 'protect'
            $row.class | Should -BeExactly 'protection-posture'
            $row.mode | Should -BeExactly 'advisory' -Because "the posture modules are advisory ($($row.id))"
            $row.required | Should -BeFalse
            $row.weight | Should -Be 0
            $row.source | Should -BeExactly 'default'
            $expected = ($row.id -cne 'air-gap-pattern') -or $AirGap
            $row.enabled | Should -Be $expected -Because "$($row.id) in $CellType"
            $row.recommended | Should -Be $expected
        }
    }

    It 'gives the plan of Get-StagePlan the same eight rows for <CellType>: willRun for the modules that are on, and the reason disabled for the one that is off' -ForEach $script:CellTypeCase {
        $world = Build-PostureWorld
        $null = Add-PostureWorldVault -World $world
        $az = Build-PostureWorldAzState -World $world
        $saved = Install-PostureFakeAz -State $az
        try {
            $subscription = (Get-PostureTestSubscription)['vault']
            $text = (& $script:PlanScript -Stage protect -CellType $CellType -Format Json -SubscriptionId $subscription -SourceCellRg 'posture-scope' -TwinRg 'rg-twin-example' -Region 'westus' -RunId 'plan-13d7' -ArtifactsDir (Join-Path $TestDrive 'plan-artifacts')) -join "`n"
            $plan = ConvertFrom-Json -InputObject $text
            $mine = @($plan.rows | Where-Object { (Get-PostureWorldModuleId) -ccontains $_.id })
            $mine.Count | Should -Be 8
            foreach ($row in $mine) {
                $on = ($row.id -cne 'air-gap-pattern') -or $AirGap
                $row.willRun | Should -Be $on -Because "$($row.id) in $CellType"
                if ($on) { $row.skipReason | Should -BeNullOrEmpty }
                else { $row.skipReason | Should -BeExactly 'disabled' }
                $row.mode | Should -BeExactly 'advisory'
                $row.required | Should -BeFalse
            }
            $az.Violations.Count | Should -Be 0
            $az.Unanswered.Count | Should -Be 0 -Because ('every call of the preflights had an answer; the unanswered were: ' + ($az.Unanswered -join ' | '))
        }
        finally { Uninstall-PostureFakeAz -Saved $saved }
    }
}

Describe 'Invoke-StageModules over the real eight scripts and the fake az' {
    BeforeEach {
        $script:World = Build-PostureWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:Az.Violations.Count | Should -Be 0 -Because 'the fake az saw only arguments that the Windows shim passes safely'
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('every call that the modules made had an answer; the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'runs <Count> modules for <CellType> over the clean world: seven results where air-gap-pattern is off and eight where it is on, each a valid stage-module result, and the gate passes' -ForEach $script:CellTypeCase {
        $null = Add-PostureWorldVault -World $script:World
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -CellType $CellType -HistoryPath $script:HistoryPath
        $run.Result.Count | Should -Be $Count
        $expectedId = @(Get-PostureWorldModuleId | Where-Object { ($_ -cne 'air-gap-pattern') -or $AirGap })
        (@($run.Result | ForEach-Object { $_.module.id }) -join ',') | Should -BeExactly ($expectedId -join ',') -Because 'the results are in id order, whatever the order of the run'
        foreach ($result in $run.Result) {
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue -Because ("$($result.module.id) gave a valid stage-module result: " + (@($check.Errors) -join '; '))
            $result.stage | Should -BeExactly 'protect'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete' -Because "$($result.module.id) over the clean world"
            @($result.findings).Count | Should -Be (Get-CleanWorldFindingCount -Id $result.module.id) -Because "$($result.module.id) over the clean world"
            if ($result.module.id -ceq 'vault-immutability') {
                $result.findings[0].id | Should -BeExactly 'vault-immutability.duration' -Because 'the Locked vault of the clean world has no configuration, so the duration was not compared'
                $result.findings[0].severity | Should -BeExactly 'info' -Because 'a note never makes the gate decision'
            }
        }
        $run.Run.gate.outcome | Should -BeExactly 'passed'
        @($run.Run.gate.reasons).Count | Should -Be 0
        @($run.Run.diagnostics).Count | Should -Be 0
        $run.Decision.decision | Should -BeExactly 'pass'
        @($run.Decision.reasons).Count | Should -Be 0
        $script:Az.Calls.Count | Should -BeGreaterThan 0 -Because 'the modules read the vaults'
        @($script:Az.Calls | Where-Object { $_.Method -cnotin @('GET', 'POST') }).Count | Should -Be 0 -Because 'every recorded call is a GET or the query POST of Resource Graph'
        foreach ($post in @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' })) { $post.Url | Should -BeExactly 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01' }
    }

    It 'runs all eight modules in validation-twin and analytics in a profile that enables air-gap-pattern explicitly' -ForEach @(@{ CellType = 'validation-twin' }, @{ CellType = 'analytics' }) {
        $null = Add-PostureWorldVault -World $script:World
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -CellType $CellType -HistoryPath $script:HistoryPath -ProfilePath (Join-Path $script:ProfileRoot 'with-air-gap.json')
        $run.Result.Count | Should -Be 8
        (@($run.Result | ForEach-Object { $_.module.id }) -join ',') | Should -BeExactly ((Get-PostureWorldModuleId) -join ',')
        foreach ($row in $run.Row) { $row.enabled | Should -BeTrue }
        @($run.Row | Where-Object { $_.id -ceq 'air-gap-pattern' })[0].source | Should -BeExactly 'profile'
        $run.Run.gate.outcome | Should -BeExactly 'passed'
        $run.Decision.decision | Should -BeExactly 'pass'
    }

    It 'turns a module that throws into unavailable(engine-error), with a diagnostic, and the other seven still run and pass' {
        $null = Add-PostureWorldVault -World $script:World
        $root = Build-WrapperRoot -Directory (Join-Path $TestDrive ('wrapper-' + [guid]::NewGuid().ToString('N'))) -ThrowId 'vault-network'
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath -ModuleRoot $root
        $run.Result.Count | Should -Be 7
        $thrown = @($run.Result | Where-Object { $_.module.id -ceq 'vault-network' })[0]
        $thrown.coverage.state | Should -BeExactly 'unavailable'
        $thrown.coverage.reason | Should -BeExactly 'engine-error'
        (Test-StageModuleResult -Result $thrown).Valid | Should -BeTrue
        @($run.Run.diagnostics | Where-Object { $_.id -ceq 'vault-network' -and $_.reason -ceq 'engine-error' }).Count | Should -Be 1
        foreach ($result in @($run.Result | Where-Object { $_.module.id -cne 'vault-network' })) { $result.coverage.state | Should -BeExactly 'complete' -Because "$($result.module.id) ran" }
        $run.Run.gate.outcome | Should -BeExactly 'passed' -Because 'an advisory module that failed never blocks'
    }
}

Describe 'Get-ProtectionPosture over the results of the orchestrator' {
    BeforeEach {
        $script:World = Build-PostureWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:Az.Violations.Count | Should -Be 0
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'validates the report against protection-posture.schema.json and takes every fact of the vault from the module that owns it' {
        $spec = Get-PostureWorldVaultSpec -Override @{ Name = 'rsv-world-owner'; Immutability = 'Unlocked'; SoftDelete = 'On'; RetentionDays = 30; PublicAccess = 'Enabled'; ApprovedEndpoints = 0; Redundancy = 'LocallyRedundant'; CrossRegion = 'Disabled'; CrossSubscription = 'Disabled'; Guard = 'same-subscription' }
        $vault = Add-PostureWorldVault -World $script:World -Spec $spec
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope -Context $run.Context -ModuleResults $run.Result -Profile $run.Row
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
        @($report.vaults).Count | Should -Be 1
        $fact = $report.vaults[0]
        $fact.id | Should -BeExactly $vault.Id
        $fact.immutability.state | Should -BeExactly 'Unlocked'
        $fact.resourceGuard.state | Should -BeExactly 'Enabled'
        $fact.resourceGuard.isolation | Should -BeExactly 'same-subscription'
        $fact.softDelete.state | Should -BeExactly 'On'
        $fact.softDelete.retentionDays | Should -Be 30
        $fact.cmk.keySource | Should -BeExactly 'PlatformManaged'
        $fact.publicAccess | Should -BeExactly 'Enabled'
        $fact.privateEndpoint.approvedCount | Should -Be 0
        $fact.redundancy | Should -BeExactly 'LocallyRedundant'
        $fact.crossRegionRestore | Should -BeExactly 'Disabled'
        $fact.crossSubscriptionRestore | Should -BeExactly 'Disabled'
        $report.gate.decision | Should -BeExactly $run.Decision.decision
        (@($report.gate.reasons) -join ',') | Should -BeExactly (@($run.Decision.reasons) -join ',')
    }

    It 'takes a fact from its owner and from nobody else: a fact that another module writes into its own artifact is not read' {
        $vault = Add-PostureWorldVault -World $script:World
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        $path = Join-Path (Join-Path $run.ArtifactsDir 'posture') 'vault-network.json'
        $artifact = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))
        $artifact.vaults[0] | Add-Member -NotePropertyName immutability -NotePropertyValue ([pscustomobject]@{ state = 'Disabled'; configuration = $null; durationInDays = $null; longestPolicyRetentionDays = $null }) -Force
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $artifact -Depth 20), [System.Text.UTF8Encoding]::new($false))
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope -Context $run.Context -ModuleResults $run.Result -Profile $run.Row
        $report.vaults[0].id | Should -BeExactly $vault.Id
        $report.vaults[0].immutability.state | Should -BeExactly 'Locked' -Because 'immutability belongs to vault-immutability, and vault-network is not its owner'
    }

    It 'names the modules of the results it was given in modulesCounted: the seven of a validation twin, and the eight of a forensic cell, where air-gap-pattern is on' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        $report = Get-ProtectionPosture -Scope $scope -Context $run.Context -ModuleResults $run.Result -Profile $run.Row
        $report.modulesCounted | Should -BeExactly @('recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
        $forensic = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath -CellType 'forensic'
        $second = Get-ProtectionPosture -Scope $scope -Context $forensic.Context -ModuleResults $forensic.Result -Profile $forensic.Row
        $second.modulesCounted | Should -BeExactly @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $second -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
    }

    It 'gives an owner that wrote no artifact the unknown fact, and never another module''s word for it' {
        $null = Add-PostureWorldVault -World $script:World
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        Remove-Item -LiteralPath (Join-Path (Join-Path $run.ArtifactsDir 'posture') 'vault-immutability.json') -Force
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope -Context $run.Context -ModuleResults $run.Result -Profile $run.Row
        $report.vaults[0].immutability.state | Should -BeExactly 'Unknown'
        $report.vaults[0].softDelete.state | Should -BeExactly 'AlwaysOn' -Because 'the other owners are read as they wrote'
    }
}

Describe 'the artifact of every module' {
    BeforeEach {
        $script:World = Build-PostureWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'validates against the closed posture-module-artifact.schema.json for <Id>' -ForEach @(
        foreach ($id in @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')) { @{ Id = $id } }
    ) {
        $null = Add-PostureWorldVault -World $script:World
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -CellType 'forensic' -HistoryPath $script:HistoryPath
        $path = Join-Path (Join-Path $run.ArtifactsDir 'posture') "$Id.json"
        Test-Path -LiteralPath $path | Should -BeTrue -Because "$Id writes posture/$Id.json"
        $verdict = Test-RecordSchema -Json ([System.IO.File]::ReadAllText($path)) -SchemaPath $script:ArtifactSchema
        $verdict.Valid | Should -BeTrue -Because (@($verdict.Errors) -join '; ')
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))).moduleId | Should -BeExactly $Id
    }
}

Describe 'the interfaces PIF-1 to PIF-6 with what the chain produced' {
    BeforeEach {
        $script:World = Build-PostureWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'passes Test-PostureInterface for the six real functions, each with a result or an argument that the real chain made' {
        $null = Add-PostureWorldVault -World $script:World
        $run = Invoke-PostureProtectRun -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope -Context $run.Context -ModuleResults $run.Result -Profile $run.Row
        $facts = Get-VaultFacts -Context $run.Context -Options @{}
        $baseline = Read-PostureBaseline -Path $script:BaselinePath
        $sample = @{
            'PIF-1' = @{ Result = $facts }
            'PIF-2' = @{ Argument = @{ Path = $script:BaselinePath } }
            'PIF-3' = @{ Argument = @{ Check = 'vault-immutability.state'; Vault = $facts.vaults[0]; Baseline = $baseline } }
            'PIF-5' = @{ Result = $report }
            'PIF-6' = @{ Result = $run.Decision }
        }
        $verdict = Test-PostureInterface -Sample $sample
        $verdict.Passed | Should -BeTrue -Because (@($verdict.Problem) -join '; ')
    }
}

Describe 'a standalone call of Get-ProtectionPosture' {
    BeforeEach {
        $script:World = Build-PostureWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:Az.Violations.Count | Should -Be 0
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'builds a context that the real orchestrator accepts, runs the real stage over the world, and reads nothing but GET and the query POST' {
        $vault = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
        @($report.vaults).Count | Should -Be 1
        $report.vaults[0].id | Should -BeExactly $vault.Id
        $report.vaults[0].immutability.state | Should -BeExactly 'Locked'
        # No workspace and no history file: the inventory is partial(customer-config), so the decision is a warning that names it, never a pass. The protect folder also holds the
        # modules of other groups (the two replication modules of the replication-restore group are on by default and read nothing without a vault), but a standalone call selects the eight modules of group
        # The protection-posture group: a placeholder context cannot read anything for another group's module, so the reasons are the inventory's alone.
        $report.gate.decision | Should -BeExactly 'warn'
        (@($report.gate.reasons) -join ',') | Should -BeExactly 'coverage-incomplete:recoverability-inventory'
        $script:Az.Calls.Count | Should -BeGreaterThan 0
        @($script:Az.Calls | Where-Object { $_.Method -cnotin @('GET', 'POST') }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Url -like '*posture-no-twin*' }).Count | Should -Be 1 -Because 'the one read of the standalone context: the virtual networks of the placeholder twin group'
    }

    It 'names the seven modules that it counted in modulesCounted: air-gap-pattern is off in the placeholder validation twin and has no result, and no module of another group is named' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope
        $report.modulesCounted | Should -BeExactly @('recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
    }

    It 'names the same seven modules in modulesCounted when it is given a profile of every group: the selection of the rows of group protection-posture leaves the other groups out of the list' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $rows = @(Get-ProtectRowOfEveryGroup)
        @($rows | Where-Object { $_.id -ceq 'asr-hybrid-prereqs' -and $_.enabled }).Count | Should -Be 1 -Because 'the profile holds an enabled row of another group'
        $report = Get-ProtectionPosture -Scope $scope -Profile $rows
        $report.modulesCounted | Should -BeExactly @('recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
    }

    It 'names the eight modules in modulesCounted when the profile it is given enables air-gap-pattern: the selection is by group and not by the default of the cell type' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $rows = @(foreach ($item in @(Get-ProtectRowOfEveryGroup)) {
                if ($item.id -cne 'air-gap-pattern') { $item; continue }
                $copy = [ordered]@{}
                foreach ($property in $item.PSObject.Properties) { $copy[$property.Name] = $property.Value }
                $copy['enabled'] = $true
                [pscustomobject]$copy
            })
        @($rows | Where-Object { $_.id -ceq 'air-gap-pattern' -and $_.enabled }).Count | Should -Be 1 -Because 'the profile enables the module that validation-twin leaves off'
        $report = Get-ProtectionPosture -Scope $scope -Profile $rows
        $report.modulesCounted | Should -BeExactly @('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
    }

    It 'selects the rows of group protection-posture from a profile of every group: the reasons are the inventory alone, as without a profile' {
        $vault = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $rows = @(Get-ProtectRowOfEveryGroup)
        @($rows | Where-Object { $_.id -ceq 'asr-replication-health' -and $_.enabled }).Count | Should -Be 1 -Because 'the profile holds an enabled row of another group'
        $report = Get-ProtectionPosture -Scope $scope -Profile $rows
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
        @($report.vaults).Count | Should -Be 1
        $report.vaults[0].id | Should -BeExactly $vault.Id
        $report.gate.decision | Should -BeExactly 'warn'
        (@($report.gate.reasons) -join ',') | Should -BeExactly 'coverage-incomplete:recoverability-inventory'
    }

    It 'is not turned into a block by a row of another group that is gate and required: a placeholder context cannot read anything for that module' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $rows = @(Get-RowWithGate -Row @(Get-ProtectRowOfEveryGroup) -Id 'asr-replication-health')
        $planted = @($rows | Where-Object { $_.id -ceq 'asr-replication-health' })[0]
        ('{0}/{1}/{2}' -f $planted.mode, $planted.required, $planted.enabled) | Should -BeExactly 'gate/True/True' -Because 'the row of the other group is planted'
        $report = Get-ProtectionPosture -Scope $scope -Profile $rows
        $report.gate.decision | Should -BeExactly 'warn'
        (@($report.gate.reasons) -join ',') | Should -BeExactly 'coverage-incomplete:recoverability-inventory'
    }

    It 'still blocks on a row of group protection-posture that is gate and required: the inventory is partial without a workspace' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $rows = @(Get-RowWithGate -Row @(Get-ProtectRowOfEveryGroup) -Id 'recoverability-inventory')
        $report = Get-ProtectionPosture -Scope $scope -Profile $rows
        $report.gate.decision | Should -BeExactly 'block'
        (@($report.gate.reasons) -join ',') | Should -BeExactly 'required-incomplete:recoverability-inventory'
    }
}

Describe 'a call of Get-ProtectionPosture with a context' {
    BeforeEach {
        $script:World = Build-PostureWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:Az.Violations.Count | Should -Be 0
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'counts every enabled row of the profile, the two replication modules of the replication-restore group next to the inventory' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $context = Build-PostureWorldContext -ArtifactsDir (Get-RunDirectory)
        $report = Get-ProtectionPosture -Scope $scope -Context $context -Profile @(Get-ProtectRowOfEveryGroup)
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
        $report.gate.decision | Should -BeExactly 'warn'
        (@($report.gate.reasons) -join ',') | Should -BeExactly 'coverage-incomplete:asr-hybrid-prereqs,coverage-incomplete:asr-replication-health,coverage-incomplete:recoverability-inventory'
    }

    It 'names the nine modules that it counted in modulesCounted: the seven of group protection-posture and the two replication modules of the replication-restore group that the profile enables' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $context = Build-PostureWorldContext -ArtifactsDir (Get-RunDirectory)
        $report = Get-ProtectionPosture -Scope $scope -Context $context -Profile @(Get-ProtectRowOfEveryGroup)
        $report.modulesCounted | Should -BeExactly @('asr-hybrid-prereqs', 'asr-replication-health', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
        (Test-RecordSchema -Json (ConvertTo-Json -InputObject $report -Depth 20) -SchemaPath $script:ReportSchema).Valid | Should -BeTrue
    }

    It 'blocks on a row of another group that is gate and required, which a standalone call leaves out: the profile is the decision of the operator about what the stage includes' {
        $null = Add-PostureWorldVault -World $script:World
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $context = Build-PostureWorldContext -ArtifactsDir (Get-RunDirectory)
        $rows = @(Get-RowWithGate -Row @(Get-ProtectRowOfEveryGroup) -Id 'asr-replication-health')
        $report = Get-ProtectionPosture -Scope $scope -Context $context -Profile $rows
        $report.gate.decision | Should -BeExactly 'block'
        (@($report.gate.reasons) -join ',') | Should -BeExactly 'required-incomplete:asr-replication-health,coverage-incomplete:asr-hybrid-prereqs,coverage-incomplete:recoverability-inventory'
    }
}

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    # The facts coverage that no module can read: a state that is no word of the facts, one that only looks like a word (another letter case, an invisible character inside it), none, or no
    # coverage at all. Every module compares the words ordinally, the inventory included: the rows with an
    # invisible character were left out for the inventory while it compared by the rules of the culture, under which both characters are ignorable and the word was read as complete.
    $stateCase = @(
        @{ Label = 'a capital C (Complete)'; Shape = 'state'; State = 'Complete' }
        @{ Label = 'the word bogus'; Shape = 'state'; State = 'bogus' }
        @{ Label = 'a zero-width space inside complete'; Shape = 'state'; State = ('comp' + $zeroWidth + 'lete') }
        @{ Label = 'a soft hyphen inside complete'; Shape = 'state'; State = ('comp' + $softHyphen + 'lete') }
        @{ Label = 'no state member'; Shape = 'nostate'; State = '' }
        @{ Label = 'a null coverage'; Shape = 'null'; State = '' }
    )
    $script:UnknownStateCase = foreach ($id in $script:ModuleAll) {
        foreach ($case in $stateCase) { @{ Id = $id; Label = $case.Label; Shape = $case.Shape; State = $case.State } }
    }
    $reasonCase = @(
        @{ Label = 'partial with the reason Rbac (a capital)'; State = 'partial'; Reason = 'Rbac'; ExpectState = 'partial'; ExpectReason = 'engine-error' }
        @{ Label = 'unavailable with the reason vault-limit (a word of partial)'; State = 'unavailable'; Reason = 'vault-limit'; ExpectState = 'unavailable'; ExpectReason = 'engine-error' }
        @{ Label = 'partial with the reason timeout and a zero-width space inside'; State = 'partial'; Reason = ('time' + $zeroWidth + 'out'); ExpectState = 'partial'; ExpectReason = 'engine-error' }
        @{ Label = 'unavailable with the reason rbac and a soft hyphen inside'; State = 'unavailable'; Reason = ('rb' + $softHyphen + 'ac'); ExpectState = 'unavailable'; ExpectReason = 'engine-error' }
        @{ Label = 'partial with the reason rbac (the documented word)'; State = 'partial'; Reason = 'rbac'; ExpectState = 'partial'; ExpectReason = 'rbac' }
    )
    $script:ReasonCase = foreach ($id in $script:ModuleAll) { foreach ($case in $reasonCase) { @{ Id = $id } + $case } }
}

Describe 'the facts coverage that the modules read: the group rule and its reasons' {
    BeforeEach {
        $script:World = Build-OneVaultWorld
        $script:Az = Build-PostureWorldAzState -World $script:World
        $script:AzSaved = Install-PostureFakeAz -State $script:Az
    }

    AfterEach {
        Uninstall-PostureFakeAz -Saved $script:AzSaved
        $script:AzSaved = $null
        $script:Az.Violations.Count | Should -Be 0
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    It 'reads on for <Id> when the facts say complete: the planted facts are the ones that the module asks, so the rows below judge the module and not the double' -ForEach @(foreach ($id in $script:ModuleAll) { @{ Id = $id } }) {
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts (Copy-Facts -Json (Get-CleanFactsJson)) -HistoryPath $script:HistoryPath
        $run.FactsCall.Count | Should -BeGreaterThan 0
        Assert-Outcome -Result $run.Result -State 'complete'
        @($run.Result.findings).Count | Should -Be (Get-CleanWorldFindingCount -Id $Id) -Because "$Id over the clean world gives the finding of its own kind only: the not-evaluated note of vault-immutability, and nothing for the others"
    }

    It 'ends <Id> unavailable(engine-error) with no read after the facts when the coverage has <Label>' -ForEach $script:UnknownStateCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        switch ($Shape) {
            'null' { $facts.coverage = $null }
            'nostate' { $facts.coverage = [pscustomobject]@{ reason = 'rbac' } }
            default { $facts.coverage = [pscustomobject]@{ state = $State } }
        }
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts -HistoryPath $script:HistoryPath
        $run.FactsCall.Count | Should -BeGreaterThan 0
        Assert-Outcome -Result $run.Result -State 'unavailable' -Reason 'engine-error'
        @($run.Result.findings).Count | Should -Be 0
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $script:Az.Calls.Count | Should -Be 0 -Because 'nothing is read after the facts'
    }

    It 'gives <Id> the coverage <ExpectState>(<ExpectReason>) when the facts are <Label>' -ForEach $script:ReasonCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        Edit-Facts -Facts $facts -Path @('coverage', 'state') -Value $State
        Edit-Facts -Facts $facts -Path @('coverage', 'reason') -Value $Reason
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts -HistoryPath $script:HistoryPath
        $run.FactsCall.Count | Should -BeGreaterThan 0
        Assert-Outcome -Result $run.Result -State $ExpectState -Reason $ExpectReason
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
    }
}

Describe 'a run in which no vault could be read: partial(engine-error) for the five vault modules' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld) }
    AfterEach { Exit-World }

    It 'ends <Id> partial(engine-error) with both vaults failed and none inspected, and not unavailable' -ForEach @(foreach ($id in $script:ModuleVault) { @{ Id = $id } }) {
        $facts = Copy-Facts -Json (Get-CleanFactsJson -Kind 'Two')
        $facts.vaults.Count | Should -Be 2
        foreach ($vault in $facts.vaults) { $vault.readErrors = [string[]]@('RBAC') }
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts
        Assert-Outcome -Result $run.Result -State 'partial' -Reason 'engine-error' -Scope @{ total = 2; inspected = 0; failed = 2 }
        @($run.Result.findings).Count | Should -Be (Get-CleanWorldFindingCount -Id $Id -Vault 2) -Because 'the findings of the facts that were read are still emitted: the note of each Locked vault'
    }

    It 'ends <Id> partial(engine-error) with one vault inspected and one failed when only one of two vaults cannot be read' -ForEach @(foreach ($id in $script:ModuleVault) { @{ Id = $id } }) {
        $facts = Copy-Facts -Json (Get-CleanFactsJson -Kind 'Two')
        $facts.vaults[1].readErrors = [string[]]@('RBAC')
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts
        Assert-Outcome -Result $run.Result -State 'partial' -Reason 'engine-error' -Scope @{ total = 2; inspected = 1; failed = 1 }
        @($run.Result.findings).Count | Should -Be (Get-CleanWorldFindingCount -Id $Id -Vault 2) -Because 'the findings of the facts that were read are still emitted: the note of each Locked vault'
    }
}

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $providerCase = @(
        @{ Label = 'Azure-Backup (another letter case)'; Provider = 'Azure-Backup' }
        @{ Label = 'azure-backup followed by a zero-width space'; Provider = ('azure-backup' + $zeroWidth) }
        @{ Label = 'mars (another backup provider)'; Provider = 'mars' }
    )
    $script:ProviderCase = foreach ($id in $script:ModuleAll) { foreach ($case in $providerCase) { @{ Id = $id } + $case } }
}

Describe 'the provider rule: the manifest names the backup provider' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld -Item) }
    AfterEach { Exit-World }

    It 'runs <Id> for the provider azure-backup, in the exact spelling: the control of the rows below' -ForEach @(foreach ($id in $script:ModuleAll) { @{ Id = $id } }) {
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Manifest (Build-PostureWorldManifest -Provider 'azure-backup') -HistoryPath $script:HistoryPath
        $run.Result.coverage.state | Should -Not -BeExactly 'not-applicable'
        $script:Az.Calls.Count | Should -BeGreaterThan 0 -Because "$Id reads the vaults"
    }

    It 'makes <Id> not-applicable(provider-not-azure-backup) with nothing read for the provider <Label>' -ForEach $script:ProviderCase {
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Manifest (Build-PostureWorldManifest -Provider $Provider) -HistoryPath $script:HistoryPath
        Assert-Outcome -Result $run.Result -State 'not-applicable' -Reason 'provider-not-azure-backup'
        @($run.Result.findings).Count | Should -Be 0
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $script:Az.Calls.Count | Should -Be 0 -Because 'a module that does not apply reads nothing'
        if ($null -ne $run.Artifact -and $null -ne $run.Artifact.PSObject.Properties['vaults']) { @($run.Artifact.vaults).Count | Should -Be 0 }
    }

    It 'reads the deprecated backupPartner alone as partner:azure-backup, which is no provider of Azure Backup: <Id> is not-applicable with nothing read' -ForEach @(foreach ($id in $script:ModuleAll) { @{ Id = $id } }) {
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]@{ backupPartner = 'azure-backup' } } }
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Manifest $manifest -HistoryPath $script:HistoryPath
        Assert-Outcome -Result $run.Result -State 'not-applicable' -Reason 'provider-not-azure-backup'
        $script:Az.Calls.Count | Should -Be 0
    }
}

BeforeDiscovery {
    # Table rows 3 and 4: what a vault of the facts says about its own read (the tokens rbac and timeout) and what it is (its type), for the five vault modules.
    $script:VaultReadCase = foreach ($id in $script:ModuleVault) {
        foreach ($case in @(
                @{ Label = 'a read error rbac (the documented token)'; Tokens = [string[]]@('rbac'); Reason = 'rbac'; State = 'partial'; Scope = @{ total = 1; inspected = 0; failed = 1 } }
                @{ Label = 'a read error RBAC (a capital token)'; Tokens = [string[]]@('RBAC'); Reason = 'engine-error'; State = 'partial'; Scope = @{ total = 1; inspected = 0; failed = 1 } }
                @{ Label = 'a read error timeout (the documented token)'; Tokens = [string[]]@('timeout'); Reason = 'timeout'; State = 'partial'; Scope = @{ total = 1; inspected = 0; timedOut = 1 } }
                @{ Label = 'a read error TIMEOUT (a capital token)'; Tokens = [string[]]@('TIMEOUT'); Reason = 'engine-error'; State = 'partial'; Scope = @{ total = 1; inspected = 0; failed = 1 } }
            )) { @{ Id = $id } + $case }
    }
    $script:VaultTypeCase = foreach ($id in $script:ModuleVault) {
        foreach ($case in @(
                @{ Label = 'the type in lower case'; Type = 'microsoft.recoveryservices/vaults' }
                @{ Label = 'an empty type'; Type = '' }
            )) { @{ Id = $id } + $case }
    }
}

Describe 'a read error and a type of a vault that no rule knows (table rows 3 and 4): the five vault modules' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld) }
    AfterEach { Exit-World }

    It '<Id> ends the vault partial(<Reason>) for <Label>, and makes no finding from a fact that it could not trust: only the note of the Locked vault for vault-immutability' -ForEach $script:VaultReadCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        $facts.vaults[0].readErrors = $Tokens
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts
        Assert-Outcome -Result $run.Result -State $State -Reason $Reason -Scope $Scope
        @($run.Result.findings).Count | Should -Be (Get-CleanWorldFindingCount -Id $Id)
    }

    It '<Id> fails the vault and leaves it out of the artifact for <Label>' -ForEach $script:VaultTypeCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        $facts.vaults[0].type = $Type
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts
        Assert-FailedUnit -Result $run.Result
        $run.Result.coverage.scope.inspected | Should -Be 0
        @($run.Artifact.vaults).Count | Should -Be 0 -Because 'the closed artifact schema lists the two documented types of a vault'
    }
}

BeforeDiscovery {
    function Get-WordRow {
        [CmdletBinding()]
        param([int]$Row, [string]$Id, [string]$Label, [string[]]$Fact, [AllowNull()][object]$Value, [string]$Expect, [int]$Finding = 0)
        @{ Row = $Row; Id = $Id; Label = $Label; Path = @('vaults', 0, 'facts') + $Fact; Value = $Value; Expect = $Expect; Finding = $Finding }
    }
    $script:VaultWordCase = @(
        Get-WordRow 6 'vault-immutability' 'immutability.state Locked' @('immutability', 'state') 'Locked' 'healthy' 1
        Get-WordRow 6 'vault-immutability' 'immutability.state locked' @('immutability', 'state') 'locked' 'failed'
        Get-WordRow 6 'vault-immutability' 'immutability.state Unknown (the unknown word is no state)' @('immutability', 'state') 'Unknown' 'failed'
        Get-WordRow 7 'vault-immutability' 'immutability.configuration AsPerPolicy' @('immutability', 'configuration') 'AsPerPolicy' 'healthy'
        Get-WordRow 7 'vault-immutability' 'immutability.configuration timebased' @('immutability', 'configuration') 'timebased' 'failed'
        Get-WordRow 7 'vault-immutability' 'immutability.configuration (an empty text)' @('immutability', 'configuration') '' 'failed'
        Get-WordRow 8 'vault-resource-guard' 'resourceGuard.state enabled' @('resourceGuard', 'state') 'enabled' 'failed'
        Get-WordRow 8 'vault-resource-guard' 'resourceGuard.isolation Same-Subscription' @('resourceGuard', 'isolation') 'Same-Subscription' 'failed'
        Get-WordRow 10 'vault-soft-delete' 'softDelete.state ON' @('softDelete', 'state') 'ON' 'failed'
        Get-WordRow 10 'vault-soft-delete' 'softDelete.previewRegion true (a boolean)' @('softDelete', 'previewRegion') $true 'healthy'
        Get-WordRow 10 'vault-soft-delete' 'softDelete.previewRegion the text true' @('softDelete', 'previewRegion') 'true' 'failed'
        Get-WordRow 10 'vault-soft-delete' 'softDelete.previewRegion the number 1' @('softDelete', 'previewRegion') 1 'failed'
        Get-WordRow 11 'vault-network' 'publicAccess disabled' @('publicAccess') 'disabled' 'failed'
        Get-WordRow 13 'vault-cmk' 'cmk.keySource PlatformManaged' @('cmk', 'keySource') 'PlatformManaged' 'healthy'
        Get-WordRow 13 'vault-cmk' 'cmk.keySource customermanaged' @('cmk', 'keySource') 'customermanaged' 'failed'
    )
}

Describe 'one wrong spelling of each fact word that the five vault modules judge (table rows 6 to 8, 10, 11 and 13)' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld) }
    AfterEach { Exit-World }

    It 'row <Row>: <Id> reads <Label> as <Expect>, and the artifact stays within the closed schema' -ForEach $script:VaultWordCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        Edit-Facts -Facts $facts -Path $Path -Value $Value
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts
        $run.FactsCall.Count | Should -BeGreaterThan 0
        if ($Expect -ceq 'healthy') {
            Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            @($run.Result.findings).Count | Should -Be $Finding -Because 'a healthy word makes no finding, except the note of a Locked vault whose duration was not compared'
        }
        else { Assert-FailedUnit -Result $run.Result }
        $verdict = Test-RecordSchema -Json (ConvertTo-Json -InputObject $run.Artifact -Depth 20) -SchemaPath $script:ArtifactSchema
        $verdict.Valid | Should -BeTrue -Because (@($verdict.Errors) -join '; ')
    }
}

Describe 'the guard of a Backup vault whose proxies could not be read' {
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'vault-resource-guard reads isVaultProtectedByResourceGuard <Label> as <Expect>' -ForEach @(
        @{ Label = 'true (a boolean): a guard whose isolation is unknown'; Flag = $true; Expect = 'info' }
        @{ Label = 'false (a boolean): no guard'; Flag = $false; Expect = 'association' }
        @{ Label = 'the text true'; Flag = 'true'; Expect = 'failed' }
        @{ Label = 'the number 1'; Flag = 1; Expect = 'failed' }
        @{ Label = 'absent'; Flag = '<absent>'; Expect = 'failed' }
    ) {
        $world = Build-OneVaultWorld -Kind 'Backup'
        $vault = $world.Vault[0]
        $properties = [ordered]@{}
        if ($Flag -isnot [string] -or $Flag -cne '<absent>') { $properties['isVaultProtectedByResourceGuard'] = $Flag }
        $world.VaultGetReply[$vault.Id.ToLowerInvariant()] = New-PostureRestReply -Body ([ordered]@{ id = $vault.Id; name = $vault.Name; type = 'Microsoft.DataProtection/backupVaults'; location = 'westus'; properties = $properties })
        $facts = Copy-Facts -Json (Get-CleanFactsJson -Kind 'Backup')
        Edit-Facts -Facts $facts -Path @('vaults', 0, 'facts', 'resourceGuard', 'state') -Value 'Unknown'
        Edit-Facts -Facts $facts -Path @('vaults', 0, 'facts', 'resourceGuard', 'isolation') -Value 'unknown'
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'vault-resource-guard' -ArtifactsDir (Get-RunDirectory) -Facts $facts
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Url -like '*backupVaults/bv-world-1?api-version=2026-07-01' }).Count | Should -Be 1 -Because 'the one read beyond the facts: the vault document'
        switch -CaseSensitive ($Expect) {
            'info' {
                Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                (Get-FindingId -Result $run.Result) | Should -Be @('vault-resource-guard.isolation')
                $run.Result.findings[0].severity | Should -BeExactly (Get-BaselineSeverity -Check 'vault-resource-guard.isolation' -Variant 'unknown')
            }
            'association' {
                Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                (Get-FindingId -Result $run.Result) | Should -Be @('vault-resource-guard.association')
            }
            default { Assert-FailedUnit -Result $run.Result }
        }
    }
}

Describe 'the key vault of a customer-managed key' {
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'vault-cmk reads the flags soft delete and purge protection as <Label>: <Expect>' -ForEach @(
        @{ Label = 'true and true (the control)'; Soft = $true; Purge = $true; Expect = 'healthy' }
        @{ Label = 'false and false'; Soft = $false; Purge = $false; Expect = 'finding' }
        @{ Label = 'null and null (not reported)'; Soft = '<null>'; Purge = '<null>'; Expect = 'finding' }
        @{ Label = 'the text true for soft delete'; Soft = 'true'; Purge = $true; Expect = 'failed' }
        @{ Label = 'the text true for purge protection'; Soft = $true; Purge = 'true'; Expect = 'failed' }
        @{ Label = 'the number 1 for soft delete'; Soft = 1; Purge = $true; Expect = 'failed' }
        @{ Label = 'the text false for purge protection'; Soft = $true; Purge = 'false'; Expect = 'failed' }
    ) {
        $world = Build-OneVaultWorld -Override @{ KeyUri = 'https://kv-example-1.vault.azure.net/keys/key-example/00000000000000000000000000000001' }
        $soft = if ($Soft -is [string] -and $Soft -ceq '<null>') { $null } else { $Soft }
        $purge = if ($Purge -is [string] -and $Purge -ceq '<null>') { $null } else { $Purge }
        $world.KeyVaultRow.Add([pscustomobject]@{ enableSoftDelete = $soft; enablePurgeProtection = $purge })
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'vault-cmk' -ArtifactsDir (Get-RunDirectory)
        switch -CaseSensitive ($Expect) {
            'healthy' {
                Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($run.Result.findings).Count | Should -Be 0
            }
            'finding' {
                Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                (Get-FindingId -Result $run.Result) | Should -Be @('vault-cmk.key-vault-protection')
                $run.Result.findings[0].severity | Should -BeExactly (Get-BaselineSeverity -Check 'vault-cmk.key-vault-protection')
            }
            default { Assert-FailedUnit -Result $run.Result }
        }
    }
}

BeforeDiscovery {
    function Get-FactEdit {
        [CmdletBinding()]
        param([string[]]$Fact, [AllowNull()][object]$Value)
        @{ Path = @('vaults', 0, 'facts') + $Fact; Value = $Value }
    }
    $script:UnitModule = @(
        @{ Id = 'restore-readiness'; Option = @{ intents = @('cross-region') } }
        @{ Id = 'air-gap-pattern'; Option = @{} }
    )
    # Table rows 3 and 4 for the two modules that count a unit for each item of each vault (restore-readiness only with an intent).
    $script:UnitReadCase = foreach ($module in $script:UnitModule) {
        foreach ($case in @(
                @{ Label = 'a read error rbac'; Tokens = [string[]]@('rbac'); Reason = 'rbac' }
                @{ Label = 'a read error RBAC (a capital token)'; Tokens = [string[]]@('RBAC'); Reason = 'engine-error' }
                @{ Label = 'a read error timeout'; Tokens = [string[]]@('timeout'); Reason = 'timeout' }
                @{ Label = 'a read error TIMEOUT (a capital token)'; Tokens = [string[]]@('TIMEOUT'); Reason = 'engine-error' }
            )) { $module + $case }
    }
    $script:UnitTypeCase = foreach ($module in $script:UnitModule) {
        foreach ($case in @(
                @{ Label = 'the type in lower case'; Type = 'microsoft.recoveryservices/vaults' }
                @{ Label = 'an empty type'; Type = '' }
            )) { $module + $case }
    }
    # The intent words and useTwinContext are options of the customer.
    $script:OptionCase = foreach ($id in @('restore-readiness', 'air-gap-pattern')) {
        foreach ($case in @(
                @{ Label = 'the intent cross-region (the control)'; Option = @{ intents = @('cross-region') }; Expect = 'complete' }
                @{ Label = 'useTwinContext false (the control)'; Option = @{ useTwinContext = $false }; Expect = 'complete' }
                @{ Label = 'the intent Cross-Region (a capital)'; Option = @{ intents = @('Cross-Region') }; Expect = 'customer-config' }
                @{ Label = 'the intent Zonal (a capital)'; Option = @{ intents = @('Zonal') }; Expect = 'customer-config' }
                @{ Label = 'useTwinContext as the text true'; Option = @{ useTwinContext = 'true' }; Expect = 'customer-config' }
                @{ Label = 'useTwinContext as the number 1'; Option = @{ useTwinContext = 1 }; Expect = 'customer-config' }
            )) { @{ Id = $id } + $case }
    }
    # The facts that the intents read (the words come through the double because the real library writes the documented word).
    $script:RrFactCase = @(
        @{ Label = 'cross-region, Cross Region Restore Enabled with GeoRedundant (the control)'; Intent = 'cross-region'; Edit = @(); Expect = 'healthy' }
        @{ Label = 'cross-region, Cross Region Restore enabled (lower case)'; Intent = 'cross-region'; Edit = @(Get-FactEdit @('crossRegionRestore') 'enabled'); Expect = 'failed' }
        @{ Label = 'cross-region, the redundancy geoRedundant (a lower case g)'; Intent = 'cross-region'; Edit = @(Get-FactEdit @('redundancy') 'geoRedundant'); Expect = 'failed' }
        @{ Label = 'cross-subscription, Cross Subscription Restore Enabled (the control)'; Intent = 'cross-subscription'; Edit = @(); Expect = 'healthy' }
        @{ Label = 'cross-subscription, Cross Subscription Restore enabled (lower case)'; Intent = 'cross-subscription'; Edit = @(Get-FactEdit @('crossSubscriptionRestore') 'enabled'); Expect = 'failed' }
        @{ Label = 'zonal, ZoneRedundant with Cross Region Restore Disabled (the control)'; Intent = 'zonal'; Edit = @((Get-FactEdit @('crossRegionRestore') 'Disabled'), (Get-FactEdit @('redundancy') 'ZoneRedundant')); Expect = 'healthy' }
        @{ Label = 'zonal, zoneRedundant (a lower case z) with Cross Region Restore Disabled'; Intent = 'zonal'; Edit = @((Get-FactEdit @('crossRegionRestore') 'Disabled'), (Get-FactEdit @('redundancy') 'zoneRedundant')); Expect = 'failed' }
    )
    $script:RrPointCase = @(
        @{ Label = 'a vault tier point and a snapshot point (the control)'; Points = 'vault-and-snapshot'; Custom = ''; Expect = 'healthy' }
        @{ Label = 'a tier type that no rule knows'; Points = 'tier-unknown'; Custom = ''; Expect = 'failed' }
        @{ Label = 'a point with no tier at all'; Points = 'tier-absent'; Custom = ''; Expect = 'failed' }
        @{ Label = 'isSourceVMEncrypted absent'; Points = 'encryption-absent'; Custom = ''; Expect = 'failed' }
        @{ Label = 'isSourceVMEncrypted the text true'; Points = 'encryption-text-true'; Custom = ''; Expect = 'failed' }
        @{ Label = 'isSourceVMEncrypted the number 1'; Points = 'encryption-number-one'; Custom = ''; Expect = 'failed' }
        @{ Label = 'isSourceVMEncrypted null'; Points = 'encryption-null'; Custom = ''; Expect = 'failed' }
        @{ Label = 'a status valid in lower case'; Points = 'vault-and-snapshot'; Custom = 'status-lower'; Expect = 'failed' }
        @{ Label = 'an empty status'; Points = 'vault-and-snapshot'; Custom = 'status-empty'; Expect = 'failed' }
        @{ Label = 'a tier type hardenedrp in lower case'; Points = 'vault-and-snapshot'; Custom = 'type-lower'; Expect = 'failed' }
    )
    # The guard words of the facts, and the flags of the containers of the evidence account.
    $script:AgGuardCase = @(
        @{ Label = 'the guard state Enabled and the isolation different-subscription (the control)'; Edit = @(); Expect = 'healthy' }
        @{ Label = 'the guard state enabled (lower case)'; Edit = @(Get-FactEdit @('resourceGuard', 'state') 'enabled'); Expect = 'failed' }
        @{ Label = 'the guard isolation Same-Subscription'; Edit = @(Get-FactEdit @('resourceGuard', 'isolation') 'Same-Subscription'); Expect = 'failed' }
    )
    $script:AgContainerCase = @(
        @{ Label = 'a container with an immutability policy (the control)'; List = 'policy-only'; Expect = 'healthy' }
        @{ Label = 'a flag that is the text true'; List = 'boolean-text-true'; Expect = 'failed' }
        @{ Label = 'a flag that is the text'; List = 'boolean-text'; Expect = 'failed' }
        @{ Label = 'a flag that is a number'; List = 'boolean-number'; Expect = 'failed' }
        @{ Label = 'a flag that is absent'; List = 'boolean-absent'; Expect = 'failed' }
        @{ Label = 'deleted as the text true'; List = 'deleted-text-true'; Expect = 'failed' }
        @{ Label = 'deleted as the number 1'; List = 'deleted-number-one'; Expect = 'failed' }
        @{ Label = 'deleted absent'; List = 'deleted-absent'; Expect = 'failed' }
        @{ Label = 'an answer with no value member'; List = 'no-value'; Expect = 'failed' }
        @{ Label = 'a list that has a continuation'; List = 'continued-none'; Expect = 'failed' }
        @{ Label = 'a read that is denied'; List = 'forbidden'; Expect = 'rbac' }
    )
}

Describe 'a read error and a type of a vault that no rule knows (table rows 3 and 4): the two modules with a unit for each item' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld -Item) }
    AfterEach { Exit-World }

    It '<Id> fails the unit with <Reason> for <Label>, and makes no finding' -ForEach $script:UnitReadCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        $facts.vaults[0].readErrors = $Tokens
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts -Option $Option
        $run.FactsCall.Count | Should -BeGreaterThan 0
        $run.Result.coverage.reason | Should -BeExactly $Reason
        if ($Reason -ceq 'timeout') { $run.Result.coverage.scope.timedOut | Should -BeGreaterThan 0 }
        else { $run.Result.coverage.scope.failed | Should -BeGreaterThan 0 }
        @($run.Result.findings).Count | Should -Be 0
    }

    It '<Id> fails the unit and leaves the vault out of the artifact for <Label>' -ForEach $script:UnitTypeCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        $facts.vaults[0].type = $Type
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts -Option $Option
        Assert-FailedUnit -Result $run.Result
        @($run.Artifact.vaults).Count | Should -Be 0 -Because 'the closed artifact schema lists the two documented types of a vault'
    }
}

Describe 'the options of restore-readiness and air-gap-pattern' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld -Item) }
    AfterEach { Exit-World }

    It '<Id> reads <Label> as <Expect>' -ForEach $script:OptionCase {
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Option $Option -HistoryPath $script:HistoryPath
        if ($Expect -ceq 'complete') { Assert-Outcome -Result $run.Result -State 'complete' }
        else { Assert-Outcome -Result $run.Result -State 'unavailable' -Reason 'customer-config' }
        @($run.Result.findings).Count | Should -Be 0
    }
}

Describe 'restore-readiness: the words of the facts that an intent reads, and of the recovery points' {
    BeforeAll { $script:PointList = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'restore-readiness' 'recovery-points.json'))) -Depth 20).lists }
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'reads <Label> as <Expect>' -ForEach $script:RrFactCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        foreach ($change in $Edit) { Edit-Facts -Facts $facts -Path $change.Path -Value $change.Value }
        Enter-World -World (Build-OneVaultWorld -Item)
        $run = Invoke-PostureModuleRun -ModuleId 'restore-readiness' -ArtifactsDir (Get-RunDirectory) -Facts $facts -Option @{ intents = @($Intent) }
        $run.FactsCall.Count | Should -BeGreaterThan 0
        if ($Expect -ceq 'healthy') {
            Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            @($run.Result.findings).Count | Should -Be 0
        }
        else { Assert-FailedUnit -Result $run.Result }
    }

    It 'reads recovery points with <Label> as <Expect>' -ForEach $script:RrPointCase {
        $world = Build-OneVaultWorld -Item -Points $Points
        if ($Custom.Length -gt 0) {
            $body = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:PointList.'vault-and-snapshot' -Depth 20) -Depth 20
            foreach ($point in $body.value) {
                foreach ($tier in $point.properties.recoveryPointTierDetails) {
                    switch -CaseSensitive ($Custom) {
                        'status-lower' { $tier.status = 'valid' }
                        'status-empty' { $tier.status = '' }
                        'type-lower' { $tier.type = ([string]$tier.type).ToLowerInvariant() }
                    }
                }
            }
            $world.PointReply[$world.Item[0].Id] = New-PostureRestReply -Body $body
        }
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'restore-readiness' -ArtifactsDir (Get-RunDirectory) -Option @{ intents = @('cross-subscription') }
        if ($Expect -ceq 'healthy') {
            Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            @($run.Result.findings).Count | Should -Be 0
        }
        else { Assert-FailedUnit -Result $run.Result }
    }
}

Describe 'air-gap-pattern: the guard words of the facts and the flags of the evidence account' {
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'reads <Label> as <Expect>' -ForEach $script:AgGuardCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        foreach ($change in $Edit) { Edit-Facts -Facts $facts -Path $change.Path -Value $change.Value }
        Enter-World -World (Build-OneVaultWorld -Item)
        $run = Invoke-PostureModuleRun -ModuleId 'air-gap-pattern' -ArtifactsDir (Get-RunDirectory) -Facts $facts
        $run.FactsCall.Count | Should -BeGreaterThan 0
        if ($Expect -ceq 'healthy') {
            Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 2; inspected = 2; failed = 0 }
            @($run.Result.findings).Count | Should -Be 0
        }
        else { Assert-FailedUnit -Result $run.Result }
    }

    It 'reads containers with <Label> as <Expect>' -ForEach $script:AgContainerCase {
        $world = Build-OneVaultWorld -Item
        $account = Add-PostureWorldEvidence -World $world -List $List
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'air-gap-pattern' -ArtifactsDir (Get-RunDirectory) -Option @{ evidenceStorageAccountId = $account }
        switch -CaseSensitive ($Expect) {
            'healthy' {
                Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 3; inspected = 3; failed = 0 }
                @($run.Result.findings).Count | Should -Be 0
            }
            'rbac' { Assert-FailedUnit -Result $run.Result -Reason 'rbac' }
            default { Assert-FailedUnit -Result $run.Result }
        }
    }
}

BeforeDiscovery {
    # The words of the items, of the failed Backup jobs, of the history of drills and the option that lets a name match.
    $script:ItemStateCase = @(
        @{ Label = 'ProtectionConfigured (the control)'; Protection = 'ProtectionConfigured'; Finding = @('recoverability-inventory.never-drilled'); Protected = 1; NeverDrilled = 1 }
        @{ Label = 'protectionconfigured (lower case)'; Protection = 'protectionconfigured'; Finding = @('recoverability-inventory.unprotected'); Protected = 0; NeverDrilled = 0 }
        @{ Label = 'ProtectionStopped (a documented other state)'; Protection = 'ProtectionStopped'; Finding = @('recoverability-inventory.unprotected'); Protected = 0; NeverDrilled = 0 }
    )
    $script:JobCase = @(
        @{ Label = 'the status Failed and the operation Backup (the control)'; Status = 'Failed'; Operation = 'Backup'; Expect = 'failing' }
        @{ Label = 'the status failed (lower case)'; Status = 'failed'; Operation = 'Backup'; Expect = 'unknown' }
        @{ Label = 'the status FAILED (capitals)'; Status = 'FAILED'; Operation = 'backup'; Expect = 'unknown' }
        @{ Label = 'the operation BACKUP (capitals)'; Status = 'Failed'; Operation = 'BACKUP'; Expect = 'unknown' }
    )
    $script:OutcomeCase = @(
        @{ Label = 'pass (the control)'; Outcome = 'pass'; Expect = 'drilled' }
        @{ Label = 'fail'; Outcome = 'fail'; Expect = 'last-drill-failed' }
        @{ Label = 'Pass (a capital)'; Outcome = 'Pass'; Expect = 'unreadable' }
        @{ Label = 'PASS (capitals)'; Outcome = 'PASS'; Expect = 'unreadable' }
        @{ Label = 'ok (a word that the schema does not know)'; Outcome = 'ok'; Expect = 'unreadable' }
    )
    $script:NameMatchCase = @(
        @{ Label = 'true (a boolean)'; Value = $true; Expect = 'matched' }
        @{ Label = 'false (a boolean)'; Value = $false; Expect = 'not-matched' }
        @{ Label = 'the text true'; Value = 'true'; Expect = 'not-matched' }
        @{ Label = 'the number 1'; Value = 1; Expect = 'not-matched' }
        @{ Label = 'the number 0'; Value = 0; Expect = 'not-matched' }
        @{ Label = 'null'; Value = '<null>'; Expect = 'not-matched' }
    )
}

Describe 'recoverability-inventory: the words of the items, the jobs, the history and the options' {
    BeforeAll {
        function Build-InventoryWorld {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param([string]$Protection = 'ProtectionConfigured')

            $world = Build-OneVaultWorld
            $item = Add-PostureWorldItem -World $world -VaultName 'rsv-world-1' -Name 'vm-example-1' -Source 'workload' -Protection $Protection
            $world['ItemEntry'] = $item
            $world
        }

        $script:OtherVault = '/subscriptions/00000000-0000-0000-0000-00000000000f/resourceGroups/rg-other/providers/Microsoft.RecoveryServices/vaults/rsv-elsewhere'
        $script:OtherVm = '/subscriptions/00000000-0000-0000-0000-00000000000f/resourceGroups/rg-other/providers/Microsoft.Compute/virtualMachines/vm-example-1'
    }

    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'reads currentProtectionState <Label>: findings <Finding>, protected <Protected>, never drilled <NeverDrilled>' -ForEach $script:ItemStateCase {
        Enter-World -World (Build-InventoryWorld -Protection $Protection)
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        Assert-Outcome -Result $run.Result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
        (Get-FindingId -Result $run.Result) | Should -Be $Finding
        $run.Artifact.items.protected | Should -Be $Protected
        $run.Artifact.items.neverDrilled | Should -Be $NeverDrilled -Because 'an item in another state is in neither count'
    }

    It 'reads a failed Backup job with <Label> as <Expect>' -ForEach $script:JobCase {
        $world = Build-InventoryWorld
        $job = Add-PostureWorldJob -World $world -VaultName 'rsv-world-1' -ItemName 'vm-example-1'
        $job.properties.status = $Status
        $job.properties.operation = $Operation
        Sync-PostureWorld -World $world
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -HistoryPath $script:HistoryPath
        if ($Expect -ceq 'failing') {
            Assert-Outcome -Result $run.Result -State 'complete'
            (Get-FindingId -Result $run.Result) | Should -Contain 'recoverability-inventory.backup-failing'
        }
        else {
            Assert-Outcome -Result $run.Result -State 'partial' -Reason 'engine-error'
            (Get-FindingId -Result $run.Result) | Should -Not -Contain 'recoverability-inventory.backup-failing' -Because 'a job in another spelling is never a failed backup'
            $run.Artifact.items.protected | Should -BeNullOrEmpty -Because 'the counts are not given for an inventory that was not understood'
        }
    }

    It 'reads the outcome <Label> of a record of the history file as <Expect>' -ForEach $script:OutcomeCase {
        $world = Build-InventoryWorld
        $path = Write-HistoryFile -Record @(Get-HistoryRecord -Outcome $Outcome -Restored @([ordered]@{ protectedItemId = $world.ItemEntry.Id }))
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -Option @{ drillHistoryPath = $path }
        switch -CaseSensitive ($Expect) {
            'drilled' {
                Assert-Outcome -Result $run.Result -State 'complete'
                @($run.Result.findings).Count | Should -Be 0
                $run.Artifact.items.neverDrilled | Should -Be 0
            }
            'last-drill-failed' {
                Assert-Outcome -Result $run.Result -State 'complete'
                (Get-FindingId -Result $run.Result) | Should -Be @('recoverability-inventory.last-drill-failed')
            }
            default {
                Assert-Outcome -Result $run.Result -State 'partial' -Reason 'customer-config'
                @($run.Result.findings).Count | Should -Be 0 -Because 'a file with a record that the schema refuses is no history'
                $run.Artifact.items.protected | Should -BeNullOrEmpty
            }
        }
    }

    It 'reads allowNameMatch <Label> as <Expect>' -ForEach $script:NameMatchCase {
        $world = Build-InventoryWorld
        $path = Write-HistoryFile -Record @(Get-HistoryRecord -Restored @([ordered]@{ sourceResourceId = $script:OtherVm }))
        Enter-World -World $world
        $value = if ($Value -is [string] -and $Value -ceq '<null>') { $null } else { $Value }
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -Option @{ drillHistoryPath = $path; allowNameMatch = $value }
        Assert-Outcome -Result $run.Result -State 'complete'
        if ($Expect -ceq 'matched') {
            @($run.Result.findings).Count | Should -Be 0
            $run.Artifact.items.neverDrilled | Should -Be 0
        }
        else {
            (Get-FindingId -Result $run.Result) | Should -Be @('recoverability-inventory.never-drilled') -Because 'the name match stays off: a VM of the same name in another subscription is not this item'
            $run.Artifact.items.neverDrilled | Should -Be 1
        }
    }

    It 'a record is attributed when ANY of its entries is attributed to an item (a stricter reading is possible)' {
        $world = Build-InventoryWorld
        $record = Get-HistoryRecord -Restored @([ordered]@{ protectedItemId = $world.ItemEntry.Id }, [ordered]@{ vaultId = $script:OtherVault }, [ordered]@{})
        $path = Write-HistoryFile -Record @($record)
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -Option @{ drillHistoryPath = $path }
        Assert-Outcome -Result $run.Result -State 'complete'
        @($run.Result.findings).Count | Should -Be 0
        $run.Artifact.items.neverDrilled | Should -Be 0
    }

    It 'a record whose entries are all attributed to nothing is partial(drill-history-unattributed), and the counts are not given' {
        $world = Build-InventoryWorld
        $record = Get-HistoryRecord -Restored @([ordered]@{ vaultId = $script:OtherVault }, [ordered]@{})
        $path = Write-HistoryFile -Record @($record)
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -Option @{ drillHistoryPath = $path }
        Assert-Outcome -Result $run.Result -State 'partial' -Reason 'drill-history-unattributed'
        $run.Artifact.items.protected | Should -BeNullOrEmpty
    }

    It 'an override that names every vault (the sign *) lowers a finding of the inventory, and one that names a vault does not apply to it' -ForEach @(
        @{ Label = 'the sign * for the vault'; Vault = '*'; Applied = 1; Severity = 'info' }
        @{ Label = 'the id of the vault'; Vault = '<vault>'; Applied = 0; Severity = '<baseline>' }
    ) {
        $world = Build-InventoryWorld
        Enter-World -World $world
        $vaultId = if ($Vault -ceq '<vault>') { $world.Vault[0].Id } else { $Vault }
        $override = Build-PostureWorldOverride -CheckId 'recoverability-inventory.never-drilled' -VaultId $vaultId
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -Option @{ overrides = @($override) } -HistoryPath $script:HistoryPath
        Assert-Outcome -Result $run.Result -State 'complete'
        (Get-FindingId -Result $run.Result) | Should -Be @('recoverability-inventory.never-drilled')
        $expected = if ($Severity -ceq '<baseline>') { Get-BaselineSeverity -Check 'recoverability-inventory.never-drilled' } else { $Severity }
        $run.Result.findings[0].severity | Should -BeExactly $expected
        @($run.Artifact.overrides).Count | Should -Be $Applied
    }

    It 'an override that names the vault applies to a finding of a vault module (the control of the row above)' {
        $world = Build-OneVaultWorld -Override @{ Immutability = 'Disabled' }
        Enter-World -World $world
        $override = Build-PostureWorldOverride -CheckId 'vault-immutability.state' -VaultId $world.Vault[0].Id
        $run = Invoke-PostureModuleRun -ModuleId 'vault-immutability' -ArtifactsDir (Get-RunDirectory) -Option @{ overrides = @($override) }
        (Get-FindingId -Result $run.Result) | Should -Be @('vault-immutability.state')
        $run.Result.findings[0].severity | Should -BeExactly 'info'
        @($run.Artifact.overrides).Count | Should -Be 1
    }
}

BeforeDiscovery {
    # The order of the reasons: timeout, rbac, engine-error, customer-config, vault-limit; the facts reason joins the reasons of the vaults. Two vaults that fail
    # differently (the tokens of their read errors), and a facts coverage that is partial for vault-limit.
    $script:ReasonModule = @($script:ModuleVault | ForEach-Object { @{ Id = $_; Option = @{} } }) + $script:UnitModule
    $script:ReasonOrderCase = foreach ($module in $script:ReasonModule) {
        foreach ($case in @(
                @{ Label = 'rbac before engine-error'; First = [string[]]@('rbac'); Second = [string[]]@('RBAC'); Coverage = ''; Reason = 'rbac' }
                @{ Label = 'timeout before rbac'; First = [string[]]@('timeout'); Second = [string[]]@('rbac'); Coverage = ''; Reason = 'timeout' }
                @{ Label = 'engine-error before vault-limit'; First = [string[]]@('RBAC'); Second = [string[]]@(); Coverage = 'vault-limit'; Reason = 'engine-error' }
            )) { $module + $case }
    }
    $script:InventoryOrderCase = @(
        @{ Label = 'rbac of the facts before engine-error of the jobs'; Coverage = 'rbac'; Reason = 'rbac' }
        @{ Label = 'timeout of the facts before engine-error of the jobs'; Coverage = 'timeout'; Reason = 'timeout' }
        @{ Label = 'engine-error of the jobs before vault-limit of the facts'; Coverage = 'vault-limit'; Reason = 'engine-error' }
    )
}

Describe 'the order of the reasons of a result, module by module' {
    BeforeEach { Enter-World -World (Build-OneVaultWorld -Item) }
    AfterEach { Exit-World }

    It '<Id> gives the reason <Reason> for <Label>' -ForEach $script:ReasonOrderCase {
        $facts = Copy-Facts -Json (Get-CleanFactsJson -Kind 'Two')
        $facts.vaults[0].readErrors = $First
        $facts.vaults[1].readErrors = $Second
        if ($Coverage.Length -gt 0) {
            Edit-Facts -Facts $facts -Path @('coverage', 'state') -Value 'partial'
            Edit-Facts -Facts $facts -Path @('coverage', 'reason') -Value $Coverage
        }
        $run = Invoke-PostureModuleRun -ModuleId $Id -ArtifactsDir (Get-RunDirectory) -Facts $facts -Option $Option
        $run.Result.coverage.state | Should -BeIn @('partial', 'unavailable')
        $run.Result.coverage.reason | Should -BeExactly $Reason
    }

    It 'recoverability-inventory gives the reason <Reason> for <Label>' -ForEach $script:InventoryOrderCase {
        $world = Build-OneVaultWorld
        $null = Add-PostureWorldItem -World $world -VaultName 'rsv-world-1' -Name 'vm-example-1' -Source 'workload'
        $job = Add-PostureWorldJob -World $world -VaultName 'rsv-world-1' -ItemName 'vm-example-1'
        $job.properties.status = 'failed'
        Sync-PostureWorld -World $world
        Enter-World -World $world
        $facts = Copy-Facts -Json (Get-CleanFactsJson)
        Edit-Facts -Facts $facts -Path @('coverage', 'state') -Value 'partial'
        Edit-Facts -Facts $facts -Path @('coverage', 'reason') -Value $Coverage
        $run = Invoke-PostureModuleRun -ModuleId 'recoverability-inventory' -ArtifactsDir (Get-RunDirectory) -Facts $facts -HistoryPath $script:HistoryPath
        Assert-Outcome -Result $run.Result -State 'partial' -Reason $Reason -Because ('the coverage was ' + (ConvertTo-Json -InputObject $run.Result.coverage -Compress -Depth 5))
    }
}

BeforeDiscovery {
    $script:FlagCase = foreach ($id in @('vault-network', 'vault-cmk', 'restore-readiness', 'air-gap-pattern')) {
        foreach ($case in @(
                @{ Label = 'the boolean false (the control: the answer is whole)'; Flag = $false; Expect = 'whole' }
                @{ Label = 'the text true'; Flag = 'true'; Expect = 'unknown' }
                @{ Label = 'the text false'; Flag = 'false'; Expect = 'unknown' }
                @{ Label = 'the number 1'; Flag = 1; Expect = 'unknown' }
                @{ Label = 'the number 0'; Flag = 0; Expect = 'unknown' }
                @{ Label = 'null'; Flag = '<null>'; Expect = 'unknown' }
            )) { @{ Id = $id } + $case }
    }
}

Describe 'the Truncated flag of a Resource Graph answer, in the four scripts that read it' {
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    # Invoke-ScanAzGraph always writes a boolean, so a flag of another form can only be fed through a double of the wrapper; the scripts run directly (not through the
    # orchestrator, whose scope the double of the test cannot reach), over the real facts library and the fake az.
    It '<Id> reads the flag <Label> as <Expect>' -ForEach $script:FlagCase {
        $flag = if ($Flag -is [string] -and $Flag -ceq '<null>') { $null } else { $Flag }
        $key = 'https://kv-example-1.vault.azure.net/keys/key-example/00000000000000000000000000000001'
        switch -CaseSensitive ($Id) {
            'vault-network' {
                $world = Build-OneVaultWorld -Override @{ PublicAccess = 'Disabled'; ApprovedEndpoints = 0 } -Item
                $rows = @([pscustomobject]@{ items = 1; nonVm = 0 })
                $option = @{}
            }
            'vault-cmk' {
                $world = Build-OneVaultWorld -Override @{ KeyUri = $key }
                $rows = @([pscustomobject]@{ enableSoftDelete = $true; enablePurgeProtection = $true })
                $option = @{}
            }
            'restore-readiness' {
                $world = Build-OneVaultWorld -Item
                $rows = @($world.Item[0].Row)
                $option = @{ intents = @('cross-region'); useTwinContext = $false }
            }
            default {
                $world = Build-OneVaultWorld -Item
                $rows = @($world.Item[0].Row)
                $option = @{ useTwinContext = $false }
            }
        }
        $planted = [pscustomobject]@{ Rows = [object[]]$rows; Truncated = $flag }
        Enter-World -World $world
        Mock Invoke-ScanAzGraph -MockWith ({ $planted }.GetNewClosure())
        $context = Build-PostureWorldContext -ArtifactsDir (Get-RunDirectory)
        $result = @(& (Join-Path $script:ModuleFolder "$Id.ps1") -Context $context -Options $option)[0]
        if ($Expect -ceq 'whole') { $result.coverage.state | Should -BeExactly 'complete' -Because 'a whole answer is believed' }
        else { Assert-FailedUnit -Result $result -Because "$Id does not believe an answer whose flag is not a boolean" }
    }
}

BeforeDiscovery {
    function Get-FactEdit {
        [CmdletBinding()]
        param([string[]]$Fact, [AllowNull()][object]$Value)
        @{ Path = @('vaults', 0, 'facts') + $Fact; Value = $Value }
    }
    function Get-CheckRow {
        [CmdletBinding()]
        param([string]$Check, [string]$Variant = '', [string]$World = 'clean', [object[]]$Edit = @(), [hashtable]$Option = @{}, [hashtable]$Setting = @{}, [switch]$Twin)
        @{ Check = $Check; Id = $Check.Substring(0, $Check.IndexOf('.')); Variant = $Variant; World = $World; Edit = $Edit; Option = $Option; Setting = $Setting; Twin = [bool]$Twin }
    }
    # One world for each of the 23 ids of the registry that makes its owner emit it, and a second one for each variant of the four checks that two things decide.
    $script:RegistryCase = @(
        Get-CheckRow 'vault-immutability.state' -Variant 'Disabled' -Edit @(Get-FactEdit @('immutability', 'state') 'Disabled')
        Get-CheckRow 'vault-immutability.state' -Variant 'Unlocked' -Edit @(Get-FactEdit @('immutability', 'state') 'Unlocked')
        Get-CheckRow 'vault-immutability.duration' -Edit @((Get-FactEdit @('immutability', 'configuration') 'TimeBased'), (Get-FactEdit @('immutability', 'durationInDays') 7), (Get-FactEdit @('immutability', 'longestPolicyRetentionDays') 14))
        Get-CheckRow 'vault-immutability.duration' -Variant 'not-evaluated'
        Get-CheckRow 'vault-resource-guard.association' -Edit @(Get-FactEdit @('resourceGuard', 'state') 'None')
        Get-CheckRow 'vault-resource-guard.isolation' -Variant 'same-subscription' -Edit @(Get-FactEdit @('resourceGuard', 'isolation') 'same-subscription')
        Get-CheckRow 'vault-resource-guard.isolation' -Variant 'unknown' -Edit @(Get-FactEdit @('resourceGuard', 'isolation') 'unknown')
        Get-CheckRow 'vault-soft-delete.state' -Variant 'Off' -Edit @(Get-FactEdit @('softDelete', 'state') 'Off')
        Get-CheckRow 'vault-soft-delete.state' -Variant 'On' -Edit @(Get-FactEdit @('softDelete', 'state') 'On')
        Get-CheckRow 'vault-soft-delete.retention' -Edit @(Get-FactEdit @('softDelete', 'retentionDays') 7)
        Get-CheckRow 'vault-network.restore-path' -Variant 'vm-items-only' -World 'net-vm'
        Get-CheckRow 'vault-network.restore-path' -Variant 'non-vm-item' -World 'net-nonvm'
        Get-CheckRow 'vault-network.public-access' -Edit @(Get-FactEdit @('publicAccess') 'Enabled')
        Get-CheckRow 'vault-cmk.key-choice' -Setting @{ requireCustomerManagedKey = $true }
        Get-CheckRow 'vault-cmk.key-vault-protection' -World 'cmk-flags'
        Get-CheckRow 'restore-readiness.cross-region' -World 'item' -Option @{ intents = @('cross-region') } -Edit @(Get-FactEdit @('crossRegionRestore') 'Disabled')
        Get-CheckRow 'restore-readiness.cross-subscription' -World 'item' -Option @{ intents = @('cross-subscription') } -Edit @(Get-FactEdit @('crossSubscriptionRestore') 'PermanentlyDisabled')
        Get-CheckRow 'restore-readiness.zonal' -World 'item' -Option @{ intents = @('zonal') } -Edit @((Get-FactEdit @('crossRegionRestore') 'Disabled'), (Get-FactEdit @('redundancy') 'LocallyRedundant'))
        Get-CheckRow 'restore-readiness.vault-tier' -World 'snapshot-only' -Option @{ intents = @('cross-subscription') }
        Get-CheckRow 'air-gap-pattern.vault-isolation' -World 'source-in-vault'
        Get-CheckRow 'air-gap-pattern.guard-isolation' -World 'guard-same'
        Get-CheckRow 'air-gap-pattern.drill-isolation' -World 'item' -Twin
        Get-CheckRow 'air-gap-pattern.evidence-immutability' -World 'evidence-none'
        Get-CheckRow 'recoverability-inventory.unprotected' -World 'item-stopped'
        Get-CheckRow 'recoverability-inventory.backup-failing' -World 'item-job'
        Get-CheckRow 'recoverability-inventory.never-drilled' -World 'item'
        Get-CheckRow 'recoverability-inventory.last-drill-failed' -World 'history-fail'
        Get-CheckRow 'recoverability-inventory.overdue' -World 'history-old'
    )
}

Describe 'the registry of the 23 check ids: one owner for each id, the severity of the baseline for each variant' {
    BeforeAll {
        $script:Registry = [string[]]@(& (Get-Module -Name 'ProtectionPosture') { $script:CheckId })

        function Build-RegistryWorld {
            [CmdletBinding()]
            [OutputType([hashtable])]
            param([Parameter(Mandatory)][string]$Name)

            $option = @{}
            $keyUri = 'https://kv-example-1.vault.azure.net/keys/key-example/00000000000000000000000000000001'
            $drilled = { param($w, $outcome, $when) @{ drillHistoryPath = (Write-HistoryFile -Record @(Get-HistoryRecord -Outcome $outcome -CompletedAt $when -Restored @([ordered]@{ protectedItemId = $w.Item[0].Id }))) } }
            $world = switch -CaseSensitive ($Name) {
                'clean' { Build-OneVaultWorld }
                'item' { Build-OneVaultWorld -Item }
                'net-vm' { Build-OneVaultWorld -Override @{ PublicAccess = 'Disabled'; ApprovedEndpoints = 0 } -Item }
                'net-nonvm' {
                    $w = Build-OneVaultWorld -Override @{ PublicAccess = 'Disabled'; ApprovedEndpoints = 0 }
                    $null = Add-PostureWorldItem -World $w -VaultName 'rsv-world-1' -Name 'vm-example-1' -Source 'workload' -NonVm
                    $w
                }
                'snapshot-only' { Build-OneVaultWorld -Item -Points 'snapshot-only' }
                'source-in-vault' {
                    $w = Build-OneVaultWorld
                    $null = Add-PostureWorldItem -World $w -VaultName 'rsv-world-1' -Name 'vm-example-1' -Source 'vault'
                    $w
                }
                'guard-same' { Build-OneVaultWorld -Override @{ Guard = 'same-subscription' } -Item }
                'evidence-none' {
                    $w = Build-OneVaultWorld -Item
                    $option['evidenceStorageAccountId'] = Add-PostureWorldEvidence -World $w -List 'none-protected'
                    $w
                }
                'cmk-flags' {
                    $w = Build-OneVaultWorld -Override @{ KeyUri = $keyUri }
                    $w.KeyVaultRow.Add([pscustomobject]@{ enableSoftDelete = $false; enablePurgeProtection = $false })
                    $w
                }
                'item-stopped' {
                    $w = Build-OneVaultWorld
                    $null = Add-PostureWorldItem -World $w -VaultName 'rsv-world-1' -Name 'vm-example-1' -Source 'workload' -Protection 'ProtectionStopped'
                    $w
                }
                'item-job' {
                    $w = Build-OneVaultWorld -Item
                    $null = Add-PostureWorldJob -World $w -VaultName 'rsv-world-1' -ItemName 'vm-example-1'
                    $w
                }
                'history-fail' {
                    $w = Build-OneVaultWorld -Item
                    foreach ($pair in (& $drilled $w 'fail' '2026-11-10T01:00:00Z').GetEnumerator()) { $option[$pair.Key] = $pair.Value }
                    $w
                }
                'history-old' {
                    $w = Build-OneVaultWorld -Item
                    $old = [datetime]::UtcNow.AddDays(-200).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
                    foreach ($pair in (& $drilled $w 'pass' $old).GetEnumerator()) { $option[$pair.Key] = $pair.Value }
                    $w
                }
            }
            @{ World = $world; Option = $option }
        }
    }

    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'makes <Id> emit <Check> (<Variant>) with the severity of the baseline, and no id of another module' -ForEach $script:RegistryCase {
        $built = Build-RegistryWorld -Name $World
        $merged = $built.Option.Clone()
        foreach ($key in $Option.Keys) { $merged[$key] = $Option[$key] }
        $arguments = @{ ModuleId = $Id; ArtifactsDir = (Get-RunDirectory); Option = $merged; HistoryPath = $script:HistoryPath; TwinContext = $Twin }
        if ($Edit.Count -gt 0 -or $Setting.Count -gt 0) {
            $facts = Copy-Facts -Json (Get-CleanFactsJson)
            foreach ($change in $Edit) { Edit-Facts -Facts $facts -Path $change.Path -Value $change.Value }
            $arguments['Facts'] = $facts
            if ($Setting.Count -gt 0) { $arguments['BaselineSetting'] = $Setting }
        }
        Enter-World -World $built.World
        $run = Invoke-PostureModuleRun @arguments
        Assert-Outcome -Result $run.Result -State 'complete'
        (Get-FindingId -Result $run.Result) | Should -Contain $Check
        foreach ($finding in $run.Result.findings) { $finding.id.StartsWith("$Id.", [System.StringComparison]::Ordinal) | Should -BeTrue -Because "$($finding.id) is a check that $Id owns" }
        $emitted = @($run.Result.findings | Where-Object { $_.id -ceq $Check })
        $emitted.Count | Should -Be 1
        $emitted[0].severity | Should -BeExactly (Get-BaselineSeverity -Check $Check -Variant $Variant) -Because "the severity of $Check for the variant '$Variant'"
    }

    It 'has a row for each of the 23 ids of the registry and for no other, the owner of each id is the module that its name begins with, and the baseline holds the same 23' -ForEach @(@{ Row = $script:RegistryCase; Owner = $script:ModuleAll }) {
        $script:Registry.Count | Should -Be 23
        (@($Row | ForEach-Object { $_.Check } | Sort-Object -Unique) -join ',') | Should -BeExactly (($script:Registry | Sort-Object) -join ',')
        foreach ($id in $script:Registry) {
            $name = $id.Substring(0, $id.IndexOf('.'))
            $Owner | Should -Contain $name -Because "$id is owned by the module that its name begins with"
        }
        $baseline = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:BaselinePath)) -Depth 20
        ((@($baseline.checks.PSObject.Properties.Name) | Sort-Object) -join ',') | Should -BeExactly (($script:Registry | Sort-Object) -join ',')
    }
}

Describe 'the cap of a preview region: soft delete of a Backup vault, and nothing else' {
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'gives the soft delete finding of a Backup vault in <Region> the severity <Expected> and the findings of the other modules the severity of the baseline' -ForEach @(
        @{ Region = 'westus'; Expected = 'medium' }
        @{ Region = 'australiaeast'; Expected = 'high' }
        @{ Region = 'westcentralus'; Expected = 'high' }
        @{ Region = 'eastasia'; Expected = 'high' }
    ) {
        Enter-World -World (Build-OneVaultWorld -Kind 'Backup' -Override @{ Region = $Region; Immutability = 'Disabled'; SoftDelete = 'Off'; Guard = 'None' })
        $soft = Invoke-PostureModuleRun -ModuleId 'vault-soft-delete' -ArtifactsDir (Get-RunDirectory)
        Get-BaselineSeverity -Check 'vault-soft-delete.state' -Variant 'Off' | Should -BeExactly 'high' -Because 'the baseline is high, so that the cap of a preview region is what lowers it'
        (Get-FindingId -Result $soft.Result) | Should -Be @('vault-soft-delete.state')
        $soft.Result.findings[0].severity | Should -BeExactly $Expected
        $immutability = Invoke-PostureModuleRun -ModuleId 'vault-immutability' -ArtifactsDir (Get-RunDirectory)
        $immutability.Result.findings[0].severity | Should -BeExactly (Get-BaselineSeverity -Check 'vault-immutability.state' -Variant 'Disabled') -Because 'the cap belongs to soft delete alone'
        $guard = Invoke-PostureModuleRun -ModuleId 'vault-resource-guard' -ArtifactsDir (Get-RunDirectory)
        $guard.Result.findings[0].severity | Should -BeExactly (Get-BaselineSeverity -Check 'vault-resource-guard.association')
    }
}

Describe 'the findings of the real facts: what the real facts give the modules' {
    BeforeEach { $script:AzSaved = $null }
    AfterEach { Exit-World }

    It 'finding (a): reads the vault document of a Backup vault whose proxy list is denied once more, and the result stays partial(rbac) whatever the document says: the read adds a finding to a vault that is counted failed' -ForEach @(
        @{ Flag = $false; Finding = 'vault-resource-guard.association' }
        @{ Flag = $true; Finding = 'vault-resource-guard.isolation' }
    ) {
        $world = Build-OneVaultWorld -Kind 'Backup'
        $vault = $world.Vault[0]
        $world.ProxyReply[$vault.Id.ToLowerInvariant()] = New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed'
        $world.VaultGetReply[$vault.Id.ToLowerInvariant()] = New-PostureRestReply -Body ([ordered]@{ id = $vault.Id; name = $vault.Name; type = 'Microsoft.DataProtection/backupVaults'; location = 'westus'; properties = [ordered]@{ isVaultProtectedByResourceGuard = $Flag } })
        Enter-World -World $world
        $run = Invoke-PostureModuleRun -ModuleId 'vault-resource-guard' -ArtifactsDir (Get-RunDirectory)
        Assert-Outcome -Result $run.Result -State 'partial' -Reason 'rbac' -Scope @{ total = 1; inspected = 0; failed = 1 }
        (Get-FindingId -Result $run.Result) | Should -Be @($Finding) -Because 'the finding comes from the fallback read that the denied proxy list made redundant for the result, not for the findings'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Url -like '*backupVaults/bv-world-1?api-version=2026-07-01' }).Count | Should -Be 1 -Because 'the fallback read that the facts make redundant'
    }

    It 'finding (a): reads no vault document for a clean <Kind> vault' -ForEach @(@{ Kind = 'RecoveryServices' }, @{ Kind = 'Backup' }) {
        Enter-World -World (Build-OneVaultWorld -Kind $Kind)
        $run = Invoke-PostureModuleRun -ModuleId 'vault-resource-guard' -ArtifactsDir (Get-RunDirectory)
        Assert-Outcome -Result $run.Result -State 'complete'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Url -like '*?api-version=2026-07-01' -and $_.Url -notlike '*backupResourceGuardProxies*' }).Count | Should -Be 0
    }

    It 'finding (b): gives no configuration and no duration of the immutability of a <Kind> vault that is <State>, so the duration is not compared: the module says so for a Locked or Unlocked vault with one info note and for no other' -ForEach @(
        @{ Kind = 'RecoveryServices'; State = 'Locked'; Note = 1 }
        @{ Kind = 'RecoveryServices'; State = 'Unlocked'; Note = 1 }
        @{ Kind = 'RecoveryServices'; State = 'Disabled'; Note = 0 }
        @{ Kind = 'Backup'; State = 'Locked'; Note = 1 }
        @{ Kind = 'Backup'; State = 'Unlocked'; Note = 1 }
        @{ Kind = 'Backup'; State = 'Disabled'; Note = 0 }
    ) {
        $facts = Copy-Facts -Json (Get-FactsJson -World (Build-OneVaultWorld -Kind $Kind -Override @{ Immutability = $State }))
        $immutability = $facts.vaults[0].facts.immutability
        $immutability.state | Should -BeExactly $State
        $immutability.configuration | Should -BeNullOrEmpty
        $immutability.durationInDays | Should -BeNullOrEmpty
        $immutability.longestPolicyRetentionDays | Should -BeNullOrEmpty
        Enter-World -World (Build-OneVaultWorld -Kind $Kind -Override @{ Immutability = $State })
        $run = Invoke-PostureModuleRun -ModuleId 'vault-immutability' -ArtifactsDir (Get-RunDirectory)
        $durationFinding = @($run.Result.findings | Where-Object { $_.id -ceq 'vault-immutability.duration' })
        $durationFinding.Count | Should -Be $Note -Because 'the real facts never give a configuration, so the period of a Locked or Unlocked vault is never compared'
        foreach ($item in $durationFinding) {
            $item.severity | Should -BeExactly 'info'
            $item.title | Should -Match ([regex]::Escape('(not-evaluated)') + '\z')
        }
    }
}
