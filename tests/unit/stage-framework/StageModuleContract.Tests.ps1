#Requires -Version 7.4
#Requires -Modules Pester

# the reusable contract suite of the stage module entrypoint, the kit that every module group runs.
# What it guards, for every module whose script is <id>.ps1 directly under the module root and whose descriptor is in the catalog:
#   - the script follows the entrypoint (-Context mandatory, -Options a hashtable, -Preflight a switch; any other parameter optional) and reaches
#     Azure only through Invoke-ScanAzRest (no az, no Invoke-RestMethod, no Start-Process ...);
#   - -Preflight answers rows of the documented shape {id, ok, kind, message, remediation?}, never throws and has no side effect;
#   - a normal run with the descriptor's option defaults returns one native stage-module result (Test-StageModuleResult) that carries the module id and
#     the stage, keeps the rules of its class (an ai-triage module reports info at most, the category advisory is theirs alone) and gives
#     not-applicable a reason of its own, never one that the orchestrator uses for a failure;
#   - it honours the deadline: given a context whose DeadlineUtc has passed it returns a valid result or raises ScanDeadlineExceeded, and makes
#     no az call;
#   - nothing is written outside ArtifactsDir (not under the scratch root, the module root or the working tree);
#   - every context that the kit hands a module comes from New-StageContext, and no script or helper under the module root builds one by hand
#     (an object literal that holds both a Twin and a Restore member).
# A group runs it over its own folder with container data, all of it optional (a mandatory input gives a failed container with zero tests when
# CI discovers the file with no data), and passes the ids of its own module list, never the folder:
#   New-PesterContainer -Path <this file> -Data @{ ModuleRoot = <absolute path>; Stage = '<stage>'; ModuleId = @('<id>') }
# and reads the Invoke-Pester -Configuration result: Result Passed, TotalCount above 0, FailedContainersCount 0.
# The defaults are the mock modules of tests/stage-framework/mock-modules: ModuleRoot that folder, Stage protect and every module of the folder (the two
# fault scenarios, throws and slow, sit in faults/ and are not run: the kit would fail them by design). CatalogRoot is a fourth, optional input
# (the folder with stage-modules/<Stage>); it defaults to ModuleRoot/catalog when that exists and to src/manifests/catalog otherwise. A guard test
# fails when nothing was exercised, when a ModuleId matches nothing, when a script has no descriptor and when the descriptors cannot be read. Azure
# is unreachable: a call that is not mocked stops at a fail-closed stand-in. When it runs over the mock modules with no ModuleId the kit also runs
# itself against modules that break the contract (tests/stage-framework/mock-modules/lib/Get-PlantedStageModule.ps1), to prove that every check can fail.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')]
param(
    [string]$ModuleRoot = (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules'),
    [string]$Stage = 'protect',
    [string[]]$ModuleId = @(),
    [string]$CatalogRoot = ''
)

BeforeDiscovery {
    $suiteRepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $suiteLib = Join-Path $suiteRepoRoot 'tests' 'stage-framework' 'mock-modules' 'lib'
    . (Join-Path $suiteLib 'Get-StageModuleKitSelection.ps1')
    . (Join-Path $suiteLib 'Get-PlantedStageModule.ps1')
    $suiteDefaultRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules')).Path
    $suiteSelection = Get-StageModuleKitSelection -ModuleRoot $ModuleRoot -Stage $Stage -ModuleId $ModuleId -CatalogRoot $CatalogRoot -RepoRoot $suiteRepoRoot
    $script:Cases = @($suiteSelection.Units)
    $script:Guard = @(@{ Problems = @(Get-StageModuleKitGuardProblem -Selection $suiteSelection) })
    # The kit tests itself only over the mock modules with no id given: a group that runs it over its own folder wants the checks of its modules
    # and not those of the kit, and the child runs of the self tests pass ids, so they never start themselves again.
    $script:RunSelfTests = ($ModuleId.Count -eq 0) -and [string]::Equals((Resolve-Path -LiteralPath $ModuleRoot -ErrorAction SilentlyContinue).Path, $suiteDefaultRoot, [System.StringComparison]::OrdinalIgnoreCase)

    $planted = @(Get-PlantedStageModule)
    $script:PlantedEntrypoint = @($planted | Where-Object { $_.Check -ceq 'entrypoint' })
    $script:PlantedRows = @($planted | Where-Object { $_.Check -ceq 'rows' })
    $script:PlantedPreflightEffects = @($planted | Where-Object { $_.Check -ceq 'preflight-effects' })
    $script:PlantedResult = @($planted | Where-Object { $_.Check -ceq 'result' })
    $script:PlantedDeadline = @($planted | Where-Object { $_.Check -ceq 'deadline' })
    $script:PlantedWrites = @($planted | Where-Object { $_.Check -ceq 'writes' })
    $script:PlantedGood = @($planted | Where-Object { $_.Check -ceq 'none' })
    $checkText = @{
        'entrypoint'        = 'follows the entrypoint'
        'rows'              = 'answers -Preflight with rows of the documented shape'
        'preflight-effects' = 'answers -Preflight with no side effects'
        'result'            = 'runs with its option defaults'
        'deadline'          = 'honours the deadline'
        'writes'            = 'writes nothing outside ArtifactsDir'
    }
    $script:ChildCases = @($planted | Where-Object { $_.Child -and $_.Check -cne 'none' } | ForEach-Object { @{ Id = $_.Id; Check = $_.Check; Text = $checkText[$_.Check]; Stage = $_.Stage } })
    $script:ChildControls = @($planted | Where-Object { $_.Child -and $_.Check -ceq 'none' } | ForEach-Object { @{ Id = $_.Id; Stage = $_.Stage } })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    # Recorded before the first import: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:SuiteModuleRoot = $ModuleRoot
    $script:SuiteStage = $Stage
    $script:Fixture = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'surface' 'stage-surface.json')) | ConvertFrom-Json -Depth 20
    $kitLib = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules' 'lib'
    . (Join-Path $kitLib 'Get-StageModuleKitSelection.ps1')
    . (Join-Path $kitLib 'Get-PlantedStageModule.ps1')
    . (Join-Path $kitLib 'Find-HandBuiltStageContext.ps1')
    $script:SuiteDefaultRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules')).Path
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

    # No -Force on any of these: a mock in a module scope is kept, and a module called directly finds the builders and the wrapper.
    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageProfile.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageOrchestrator.psm1')

    function New-ContractContext {
        # The one way that the kit makes a context: New-StageContext. Stage 1's network id lies in the twin group, so Resolve-TwinContext reads
        # nothing from Azure.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Nullable[datetime]]$DeadlineUtc = $null)
        $subscription = '00000000-0000-0000-0000-000000000000'
        $base = "/subscriptions/$subscription/resourceGroups/rg-twin/providers"
        $arguments = @{
            Stage          = $script:SuiteStage
            RunId          = 'contract-001'
            SubscriptionId = $subscription
            Region         = 'westus3'
            SourceCellRg   = 'rg-source'
            TwinRg         = 'rg-twin'
            CellType       = 'recovery-twin-ephemeral'
            ArtifactsDir   = $script:ArtifactsDir
            Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-contract" } } }
            Restore        = [pscustomobject]@{
                Provider      = 'contract'
                RestoredRefs  = @(
                    [pscustomobject]@{ kind = 'blob-container'; shape = 'files'; resourceId = "$base/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/c" }
                    [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = "$base/Microsoft.Compute/virtualMachines/vm1" }
                    [pscustomobject]@{ kind = 'sql-database'; shape = 'database'; resourceId = "$base/Microsoft.Sql/servers/sql1/databases/db1" }
                )
            }
        }
        $arguments['DeadlineUtc'] = if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::UtcNow.AddMinutes(5) }
        New-StageContext @arguments
    }

    function ConvertTo-OptionTable {
        param([AllowNull()][object]$Defaults)
        $table = @{}
        if ($null -ne $Defaults) { foreach ($property in $Defaults.PSObject.Properties) { $table[$property.Name] = $property.Value } }
        $table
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
            [string]$Root = $script:SuiteModuleRoot,
            [switch]$IncludeArtifacts,
            [switch]$CheckWorkingTree,
            [string]$GitRoot = $script:RepoRoot
        )
        $except = if ($IncludeArtifacts) { '' } else { $script:ArtifactsDir }
        $watched = @($script:Scratch, $Root)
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
        $types = @{ pscustomobject = [System.Management.Automation.PSObject]; hashtable = [hashtable]; switch = [System.Management.Automation.SwitchParameter] }
        $pinned = @($script:Fixture.vocabularies.moduleEntrypoint.parameters)
        foreach ($entry in $pinned) {
            $name = [string]$entry.name
            if (-not $parameters.ContainsKey($name)) { $problems.Add("the script has no -$name parameter"); continue }
            if ($parameters[$name].ParameterType -ne $types[[string]$entry.type]) { $problems.Add("the parameter -$name is not of type $($entry.type)") }
            $mandatory = @($parameters[$name].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0
            if ($mandatory -ne [bool]$entry.mandatory) { $problems.Add("the parameter -$name is $(if ($mandatory) { 'mandatory' } else { 'not mandatory' }), not as the entrypoint says") }
        }
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        # Any other parameter of the script must be optional: the orchestrator passes the three above and nothing else.
        foreach ($parameter in @($tree.ParamBlock.Parameters)) {
            $name = $parameter.Name.VariablePath.UserPath
            if ($name -cin @($pinned | ForEach-Object { [string]$_.name })) { continue }
            $isMandatory = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -ieq 'Parameter' -and @($_.NamedArguments | Where-Object { $_.ArgumentName -ieq 'Mandatory' -and ($_.ExpressionOmitted -or $_.Argument.Extent.Text -ne '$false') }).Count -gt 0 }).Count -gt 0
            if ($isMandatory) { $problems.Add("the parameter -$name is mandatory, and the orchestrator passes only -Context, -Options and -Preflight") }
        }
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
        $allowed = @($script:Fixture.vocabularies.preflightRow.members) + @($script:Fixture.vocabularies.preflightRow.optionalMembers)
        $index = 0
        foreach ($row in $rows) {
            $index++
            if ($null -eq $row -or $row -is [string] -or $row -is [ValueType]) { $problems.Add("preflight row $index is not an object"); continue }
            $names = @($row.PSObject.Properties.Name)
            foreach ($required in @($script:Fixture.vocabularies.preflightRow.members)) { if ($required -cnotin $names) { $problems.Add("preflight row $index has no '$required'") } }
            foreach ($name in $names) { if ($name -cnotin $allowed) { $problems.Add("preflight row $index has the unknown member '$name'") } }
            if ('id' -cin $names -and ($row.id -isnot [string] -or $row.id -cnotmatch '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])')) { $problems.Add("preflight row $index has an id that is not a token") }
            if ('ok' -cin $names -and $row.ok -isnot [bool]) { $problems.Add("preflight row $index has an ok that is not a boolean") }
            if ('kind' -cin $names -and ($row.kind -isnot [string] -or $row.kind.Length -eq 0)) { $problems.Add("preflight row $index has no kind") }
            if ('message' -cin $names -and $row.message -isnot [string]) { $problems.Add("preflight row $index has a message that is not text") }
            if ('remediation' -cin $names -and $row.remediation -isnot [string]) { $problems.Add("preflight row $index has a remediation that is not text") }
        }
        $problems.ToArray()
    }

    # What is wrong with one result that a module returned: the stage-result contract check, the identity of the module and of the stage, the rules of its class.
    function Get-ResultProblem {
        param(
            [Parameter(Mandatory)][AllowNull()][object]$Result,
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][string]$Class
        )
        $problems = [System.Collections.Generic.List[string]]::new()
        if ($null -eq $Result -or $Result -is [string] -or $Result -is [ValueType]) { $problems.Add('the run did not return a result object'); return $problems.ToArray() }
        $check = Test-StageModuleResult -Result $Result
        if (-not $check.Valid) { $problems.Add("the result is not valid under the stage-result contract: $(@($check.Errors)[0])"); return $problems.ToArray() }
        $json = ConvertTo-ScanJson -InputObject $Result -Depth 20 -Compress
        $parsed = $json | ConvertFrom-Json -Depth 50
        # Test-StageModuleResult accepts the scan shape of version 1.0 as well: a stage module returns the native one.
        if (-not [string]::Equals([string]$parsed.schemaVersion, '2.0', [System.StringComparison]::Ordinal)) { $problems.Add('the result is not a native result of schemaVersion 2.0'); return $problems.ToArray() }
        if (-not [string]::Equals([string]$parsed.module.id, $Id, [System.StringComparison]::Ordinal)) { $problems.Add("the module id '$($parsed.module.id)' is not the descriptor id '$Id'") }
        if (-not [string]::Equals([string]$parsed.stage, $script:SuiteStage, [System.StringComparison]::Ordinal)) { $problems.Add("the stage '$($parsed.stage)' is not the stage '$($script:SuiteStage)'") }
        $isTriage = [string]::Equals($Class, 'ai-triage', [System.StringComparison]::Ordinal)
        foreach ($finding in @($parsed.findings)) {
            if (-not $isTriage -and $finding.category -ceq 'advisory') { $problems.Add('only an ai-triage module may use the category advisory') }
            if ($isTriage -and $finding.severity -cne 'info') { $problems.Add('an ai-triage module never reports a finding above info') }
        }
        if ([string]$parsed.coverage.state -ceq 'not-applicable') {
            $reason = [string]$parsed.coverage.reason
            if ($reason -cnotmatch '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])') { $problems.Add("the not-applicable reason '$reason' is not a token") }
            if ($reason -cin $script:ReservedReasons) { $problems.Add("the not-applicable reason '$reason' is one the orchestrator uses for a failure") }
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
        $output = $null
        try { $output = @(& $Path -Context $Context -Options $Options) }
        catch { return [string[]]@("the run threw: $($_.Exception.Message)") }
        if ($output.Count -ne 1) { return [string[]]@("the run returned $($output.Count) objects, expected one") }
        [string[]]@(Get-ResultProblem -Result $output[0] -Id $Id -Class $Class)
    }

    # A module that is run with a deadline that has passed returns a valid result or raises ScanDeadlineExceeded, and reaches nothing: the
    # stand-in for az throws a plain error, so a call to az shows as any other exception.
    function Get-DeadlineProblem {
        param(
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][string]$Class,
            [Parameter(Mandatory)][string]$Path,
            [Parameter(Mandatory)][hashtable]$Options
        )
        $context = New-ContractContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))
        $output = $null
        try { $output = @(& $Path -Context $context -Options $Options) }
        catch {
            if ($_.Exception -is [ScanDeadlineExceeded]) { return [string[]]@() }
            return [string[]]@("with a deadline that had passed the run threw '$($_.Exception.GetType().Name)' instead of ScanDeadlineExceeded: $($_.Exception.Message)")
        }
        if ($output.Count -ne 1) { return [string[]]@("with a deadline that had passed the run returned $($output.Count) objects, expected one") }
        [string[]]@(Get-ResultProblem -Result $output[0] -Id $Id -Class $Class | ForEach-Object { "with a deadline that had passed: $_" })
    }
}

AfterAll {
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported unless they are in the top-level table.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
    $env:PATH = $script:SavedPath
    if ($null -eq $script:SavedAzureConfigDir) { Remove-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -Value $script:SavedAzureConfigDir }
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

Describe 'stage module contract' {

    # A module that writes a relative path writes into this folder, so the snapshot sees it.
    BeforeEach {
        Push-Location -LiteralPath $script:WorkingDir
    }

    AfterEach {
        Pop-Location
    }

    It 'guard: something was exercised, every ModuleId matched, every script has a descriptor and the descriptors could be read' -ForEach $script:Guard {
        $Problems | Should -BeNullOrEmpty
    }

    It 'builds every context from New-StageContext, and finds no script or helper under the module root that builds one by hand' {
        @(Find-HandBuiltStageContext -Path $script:SuiteModuleRoot) | Should -HaveCount 0
        @(Find-HandBuiltStageContext -Path $PSCommandPath) | Should -HaveCount 0 -Because 'the kit builds its contexts with New-StageContext only'
        $context = New-ContractContext
        ($context.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.members) -join '|')
    }

    It '<Id> follows the entrypoint (-Context, -Options, -Preflight) and reaches Azure only through Invoke-ScanAzRest' -ForEach $script:Cases {
        @(Get-SurfaceProblem -Path $Path) | Should -BeNullOrEmpty
    }

    It '<Id> answers -Preflight with rows of the documented shape, and never throws' -ForEach $script:Cases {
        @(Get-PreflightProblem -Path $Path -Context (New-ContractContext) -Options (ConvertTo-OptionTable -Defaults $Defaults)) | Should -BeNullOrEmpty
    }

    It '<Id> answers -Preflight with no side effects' -ForEach $script:Cases {
        $context = New-ContractContext
        $options = ConvertTo-OptionTable -Defaults $Defaults
        @(Get-WriteProblem -IncludeArtifacts -Action { & $Path -Context $context -Options $options -Preflight }) | Should -BeNullOrEmpty
    }

    It '<Id> runs with its option defaults and returns one native result that is valid under the stage-result contract, under its descriptor id and the stage, with the rules of its class kept' -ForEach $script:Cases {
        @(Get-RunProblem -Id $Id -Class $Class -Path $Path -Options (ConvertTo-OptionTable -Defaults $Defaults) -Context (New-ContractContext)) | Should -BeNullOrEmpty
    }

    It '<Id> honours the deadline: with one that has passed it returns a valid result or raises ScanDeadlineExceeded, and calls no az' -ForEach $script:Cases {
        @(Get-DeadlineProblem -Id $Id -Class $Class -Path $Path -Options (ConvertTo-OptionTable -Defaults $Defaults)) | Should -BeNullOrEmpty
    }

    It '<Id> writes nothing outside ArtifactsDir when it runs (scratch root, module root and working tree)' -ForEach $script:Cases {
        $context = New-ContractContext
        $options = ConvertTo-OptionTable -Defaults $Defaults
        @(Get-WriteProblem -CheckWorkingTree -Action { & $Path -Context $context -Options $options }) | Should -BeNullOrEmpty
    }
}

if ($script:RunSelfTests) {
    Describe 'each check of the kit can fail: it is run against modules that break it, and against modules that keep the contract' {

        BeforeEach {
            Push-Location -LiteralPath $script:WorkingDir
        }

        AfterEach {
            Pop-Location
        }

        BeforeAll {
            $script:BadDir = Join-Path $TestDrive 'planted-modules'
            $null = Initialize-PlantedStageModuleFolder -Path $script:BadDir -LibRoot $script:LibRoot -DescriptorPath (Join-Path $script:SuiteDefaultRoot 'catalog' 'stage-modules' 'protect' 'mock-complete.json') -ScanDescriptorPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines' 'security-copilot.json')
        }

        It '<Id> breaks the entrypoint, and the surface check says so' -ForEach $script:PlantedEntrypoint {
            $problems = @(Get-SurfaceProblem -Path (Join-Path $script:BadDir "$Id.ps1"))
            $problems | Should -Not -BeNullOrEmpty
            ($problems -join ' | ') | Should -Match $Match
        }

        It '<Id> answers -Preflight wrongly, and the preflight check says so' -ForEach $script:PlantedRows {
            $problems = @(Get-PreflightProblem -Path (Join-Path $script:BadDir "$Id.ps1") -Context (New-ContractContext) -Options @{})
            $problems | Should -Not -BeNullOrEmpty
            ($problems -join ' | ') | Should -Match $Match
        }

        It '<Id> has a side effect when it answers -Preflight, and the check says so' -ForEach $script:PlantedPreflightEffects {
            $path = Join-Path $script:BadDir "$Id.ps1"
            $context = New-ContractContext
            $problems = @(Get-WriteProblem -Root $script:BadDir -IncludeArtifacts -Action { & $path -Context $context -Options @{} -Preflight })
            $problems | Should -Not -BeNullOrEmpty
            ($problems -join ' | ') | Should -Match $Match
        }

        It '<Id> returns a result that breaks the contract, and the run check says so' -ForEach $script:PlantedResult {
            $problems = @(Get-RunProblem -Id $Id -Class $Class -Path (Join-Path $script:BadDir "$Id.ps1") -Options @{} -Context (New-ContractContext))
            $problems | Should -Not -BeNullOrEmpty
            ($problems -join ' | ') | Should -Match $Match
        }

        It '<Id> does not honour the deadline, and the deadline check says so' -ForEach $script:PlantedDeadline {
            $problems = @(Get-DeadlineProblem -Id $Id -Class $Class -Path (Join-Path $script:BadDir "$Id.ps1") -Options @{})
            $problems | Should -Not -BeNullOrEmpty
            ($problems -join ' | ') | Should -Match $Match
        }

        It '<Id> writes outside ArtifactsDir, and the write check says so' -ForEach $script:PlantedWrites {
            $path = Join-Path $script:BadDir "$Id.ps1"
            $context = New-ContractContext
            $problems = @(Get-WriteProblem -Root $script:BadDir -Action { & $path -Context $context -Options @{} })
            $problems | Should -Not -BeNullOrEmpty
            ($problems -join ' | ') | Should -Match $Match
        }

        It '<Id> keeps the contract: no check flags it' -ForEach $script:PlantedGood {
            $path = Join-Path $script:BadDir "$Id.ps1"
            $options = $Options
            $context = New-ContractContext
            @(Get-SurfaceProblem -Path $path) | Should -BeNullOrEmpty
            @(Get-PreflightProblem -Path $path -Context $context -Options $options) | Should -BeNullOrEmpty
            @(Get-WriteProblem -Root $script:BadDir -IncludeArtifacts -Action { & $path -Context $context -Options $options -Preflight }) | Should -BeNullOrEmpty
            @(Get-RunProblem -Id $Id -Class $Class -Path $path -Options $options -Context (New-ContractContext)) | Should -BeNullOrEmpty
            @(Get-DeadlineProblem -Id $Id -Class $Class -Path $path -Options $options) | Should -BeNullOrEmpty
            @(Get-WriteProblem -Root $script:BadDir -Action { & $path -Context $context -Options $options }) | Should -BeNullOrEmpty
        }

        It 'does not count a file under ArtifactsDir as a write outside it, and counts it for -Preflight' {
            $path = Join-Path $script:BadDir 'bad-preflight-writes.ps1'
            $context = New-ContractContext
            @(Get-WriteProblem -Root $script:BadDir -Action { & $path -Context $context -Options @{} -Preflight }) | Should -BeNullOrEmpty
            @(Get-WriteProblem -Root $script:BadDir -IncludeArtifacts -Action { & $path -Context $context -Options @{} -Preflight }) | Should -Not -BeNullOrEmpty
        }

        It 'accepts a module that raises ScanDeadlineExceeded when its deadline has passed' {
            $slow = Join-Path $script:SuiteDefaultRoot 'faults' 'mock-slow.ps1'
            @(Get-DeadlineProblem -Id 'mock-slow' -Class 'protection-posture' -Path $slow -Options @{}) | Should -BeNullOrEmpty
        }

        It 'finds the two fault scenarios of the mock set: a throw is no result, and a slow module is no result of a normal run' {
            $throws = Join-Path $script:SuiteDefaultRoot 'faults' 'mock-throws.ps1'
            (@(Get-RunProblem -Id 'mock-throws' -Class 'protection-posture' -Path $throws -Options @{} -Context (New-ContractContext)) -join ' ') | Should -Match 'the run threw'
            $slow = Join-Path $script:SuiteDefaultRoot 'faults' 'mock-slow.ps1'
            $short = New-ContractContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(2))
            (@(Get-RunProblem -Id 'mock-slow' -Class 'protection-posture' -Path $slow -Options @{} -Context $short) -join ' ') | Should -Match 'the run threw'
        }

        It 'sees a file that an action removes, and one that it rewrites in size only or in time only' {
            $victim = Join-Path $script:BadDir 'victim.txt'
            $sized = Join-Path $script:BadDir 'sized.txt'
            $timed = Join-Path $script:BadDir 'timed.txt'
            foreach ($file in @($victim, $sized, $timed)) { [System.IO.File]::WriteAllText($file, 'aaaa') }
            $stamp = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
            foreach ($file in @($victim, $sized, $timed)) { [System.IO.File]::SetLastWriteTimeUtc($file, $stamp) }
            (@(Get-WriteProblem -Root $script:BadDir -Action { Remove-Item -LiteralPath $victim }) -join ' ') | Should -Match 'removed or changed'
            (@(Get-WriteProblem -Root $script:BadDir -Action { [System.IO.File]::WriteAllText($sized, 'bbbbbb'); [System.IO.File]::SetLastWriteTimeUtc($sized, $stamp) }) -join ' ') | Should -Match 'wrote or changed'
            (@(Get-WriteProblem -Root $script:BadDir -Action { [System.IO.File]::SetLastWriteTimeUtc($timed, $stamp.AddSeconds(7)) }) -join ' ') | Should -Match 'wrote or changed'
            @(Get-WriteProblem -Root $script:BadDir -Action { $null = Get-Content -LiteralPath $timed }) | Should -BeNullOrEmpty
        }

        It 'sees a change of the working tree: a new file, a changed one, a removed one, and a rewrite of a file that git lists already' {
            if ([string]::IsNullOrEmpty($script:GitPath)) { Set-ItResult -Skipped -Because 'git is not available'; return }
            $repo = Join-Path $TestDrive 'throwaway-tree'
            $null = New-Item -ItemType Directory -Path $repo -Force
            & $script:GitPath -C $repo init -q
            [System.IO.File]::WriteAllText((Join-Path $repo 'staged.txt'), 'one')
            [System.IO.File]::WriteAllText((Join-Path $repo 'untracked.txt'), 'one')
            & $script:GitPath -C $repo add staged.txt
            $new = Join-Path $repo 'new.txt'
            $staged = Join-Path $repo 'staged.txt'
            $untracked = Join-Path $repo 'untracked.txt'
            @(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $repo -Action { $null = Get-Content -LiteralPath $staged }) | Should -BeNullOrEmpty
            (@(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $repo -Action { [System.IO.File]::WriteAllText($new, 'x') }) -join ' ') | Should -Match 'changed the working tree: \?\?\|new\.txt'
            (@(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $repo -Action { Remove-Item -LiteralPath $untracked }) -join ' ') | Should -Match 'changed the working tree: \?\?\|untracked\.txt'
            (@(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $repo -Action { [System.IO.File]::WriteAllText($staged, 'two') }) -join ' ') | Should -Match 'changed the working tree: AM\|staged\.txt'
            [System.IO.File]::WriteAllText($untracked, 'one')
            (@(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $repo -Action { [System.IO.File]::WriteAllText($untracked, 'three') }) -join ' ') | Should -Match 'changed the working tree: \?\?\|untracked\.txt'
            $clean = Join-Path $TestDrive 'clean-tree'
            $null = New-Item -ItemType Directory -Path $clean -Force
            & $script:GitPath -C $clean init -q
            $first = Join-Path $clean 'first.txt'
            @(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $clean -Action { $null = Get-ChildItem -LiteralPath $clean }) | Should -BeNullOrEmpty
            (@(Get-WriteProblem -Root $script:BadDir -CheckWorkingTree -GitRoot $clean -Action { [System.IO.File]::WriteAllText($first, 'x') }) -join ' ') | Should -Match 'changed the working tree: \?\?\|first\.txt' -Because 'a clean tree is a tree and not "no git"'
        }

        It 'finds a context built by hand in a helper of the module folder, and none in a folder without one' {
            $folder = Join-Path $TestDrive 'folder-with-a-helper'
            $null = New-Item -ItemType Directory -Path $folder -Force
            [System.IO.File]::WriteAllText((Join-Path $folder 'Helper.ps1'), '$context = [pscustomobject]@{ Twin = $twin; Restore = $restore; Stage = ''protect'' }', [System.Text.UTF8Encoding]::new($false))
            @(Find-HandBuiltStageContext -Path $folder) | Should -HaveCount 1
            @(Find-HandBuiltStageContext -Path $script:BadDir) | Should -HaveCount 0
        }

        It 'keeps a script that is not a module out of the selection: the shared implementation has capitals in its name' {
            $selection = Get-StageModuleKitSelection -ModuleRoot $script:SuiteDefaultRoot -Stage protect -RepoRoot $script:RepoRoot
            (@($selection.Units | ForEach-Object { $_.Id } | Sort-Object -CaseSensitive) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-unavailable'
            $selection.Unmatched | Should -HaveCount 0
            $selection.Unnamed | Should -HaveCount 0
            $selection.CatalogError | Should -BeExactly ''
            @(Get-StageModuleKitGuardProblem -Selection $selection) | Should -HaveCount 0
        }

        It 'fails the guard for an id that the folder does not have, and for an id that the catalog does not have, naming the id' {
            $selection = Get-StageModuleKitSelection -ModuleRoot $script:SuiteDefaultRoot -Stage protect -ModuleId @('mock-complete', 'no-such-module') -RepoRoot $script:RepoRoot
            $selection.Units | Should -HaveCount 1
            $selection.Unmatched | Should -Be @('no-such-module')
            (@(Get-StageModuleKitGuardProblem -Selection $selection) -join ' ') | Should -Match "'no-such-module'"
            $folder = Join-Path $TestDrive 'half-and-half'
            $catalogFolder = Join-Path $folder 'catalog' 'stage-modules' 'protect'
            $null = New-Item -ItemType Directory -Path $catalogFolder -Force
            $mockCatalog = Join-Path $script:SuiteDefaultRoot 'catalog' 'stage-modules' 'protect'
            Copy-Item -LiteralPath (Join-Path $mockCatalog 'mock-complete.json') -Destination $catalogFolder
            Copy-Item -LiteralPath (Join-Path $mockCatalog 'mock-partial.json') -Destination $catalogFolder
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'mock-complete.ps1') -Destination $folder
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'mock-unavailable.ps1') -Destination $folder
            $asked = Get-StageModuleKitSelection -ModuleRoot $folder -Stage protect -ModuleId @('mock-complete', 'mock-partial', 'mock-unavailable') -RepoRoot $script:RepoRoot
            @($asked.Units | ForEach-Object { $_.Id }) | Should -Be @('mock-complete')
            $asked.Unmatched | Should -Be @('mock-partial', 'mock-unavailable') -Because 'one has a descriptor and no script, the other a script and no descriptor'
            $messages = @(Get-StageModuleKitGuardProblem -Selection $asked)
            $messages | Should -HaveCount 2
            ($messages -join ' ') | Should -Match "'mock-partial'"
            ($messages -join ' ') | Should -Match "'mock-unavailable'"
        }

        It 'reads the descriptors from CatalogRoot when it is given, from beside the module root when that has one, and from the repository otherwise' {
            $folder = Join-Path $TestDrive 'scripts-only'
            $null = New-Item -ItemType Directory -Path $folder -Force
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'mock-complete.ps1') -Destination $folder
            $mockCatalog = Join-Path $script:SuiteDefaultRoot 'catalog'
            $without = Get-StageModuleKitSelection -ModuleRoot $folder -Stage protect -ModuleId @('mock-complete') -RepoRoot $script:RepoRoot
            $without.Units | Should -HaveCount 0 -Because 'the repository catalog does not hold the mock descriptors'
            $without.CatalogRoot | Should -BeExactly (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog')
            $given = Get-StageModuleKitSelection -ModuleRoot $folder -Stage protect -ModuleId @('mock-complete') -CatalogRoot $mockCatalog -RepoRoot $script:RepoRoot
            $given.Units | Should -HaveCount 1
            $given.CatalogRoot | Should -BeExactly $mockCatalog
            $beside = Get-StageModuleKitSelection -ModuleRoot $script:SuiteDefaultRoot -Stage protect -ModuleId @('mock-complete') -RepoRoot $script:RepoRoot
            $beside.Units | Should -HaveCount 1
            $beside.CatalogRoot | Should -BeExactly $mockCatalog
        }

        It 'fails the guard for nothing exercised, and for a script that has no descriptor when no id was asked for' {
            $empty = Join-Path $TestDrive 'empty-module-root'
            $null = New-Item -ItemType Directory -Path $empty -Force
            $nothing = Get-StageModuleKitSelection -ModuleRoot $empty -Stage protect -RepoRoot $script:RepoRoot
            (@(Get-StageModuleKitGuardProblem -Selection $nothing) -join ' ') | Should -Match 'nothing was exercised'
            $folder = Join-Path $TestDrive 'orphan-script'
            $null = New-Item -ItemType Directory -Path (Join-Path $folder 'catalog' 'stage-modules' 'protect') -Force
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'catalog' 'stage-modules' 'protect' 'mock-complete.json') -Destination (Join-Path $folder 'catalog' 'stage-modules' 'protect' 'mock-complete.json')
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'mock-complete.ps1') -Destination (Join-Path $folder 'mock-complete.ps1')
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'mock-partial.ps1') -Destination (Join-Path $folder 'mock-partial.ps1')
            $orphan = Get-StageModuleKitSelection -ModuleRoot $folder -Stage protect -RepoRoot $script:RepoRoot
            $orphan.Units | Should -HaveCount 1
            $orphan.Unnamed | Should -Be @('mock-partial')
            (@(Get-StageModuleKitGuardProblem -Selection $orphan) -join ' ') | Should -Match "'mock-partial.ps1'"
            $named = Get-StageModuleKitSelection -ModuleRoot $folder -Stage protect -ModuleId @('mock-complete') -RepoRoot $script:RepoRoot
            @(Get-StageModuleKitGuardProblem -Selection $named) | Should -HaveCount 0 -Because 'a group that names its own ids is not failed by the scripts of another group in the folder'
        }

        It 'fails the guard when the descriptors of the stage cannot be read, and says which catalog' {
            $folder = Join-Path $TestDrive 'invalid-descriptor'
            $catalogFolder = Join-Path $folder 'catalog' 'stage-modules' 'protect'
            $null = New-Item -ItemType Directory -Path $catalogFolder -Force
            [System.IO.File]::WriteAllText((Join-Path $catalogFolder 'broken.json'), '{ "id": "broken" }')
            Copy-Item -LiteralPath (Join-Path $script:SuiteDefaultRoot 'mock-complete.ps1') -Destination (Join-Path $folder 'broken.ps1')
            $selection = Get-StageModuleKitSelection -ModuleRoot $folder -Stage protect -RepoRoot $script:RepoRoot
            $selection.CatalogError | Should -Match 'could not be read for the stage ''protect'''
            (@(Get-StageModuleKitGuardProblem -Selection $selection) -join ' ') | Should -Match 'could not be read'
        }
    }

    Describe 'the kit as a group runs it: container data, in a child process, over a folder with one planted defect for each check' {

        BeforeAll {
            $planted = @(Get-PlantedStageModule)
            $protectIds = @($planted | Where-Object { $_.Child -and $_.Stage -ceq 'protect' } | ForEach-Object { $_.Id })
            $scanIds = @($planted | Where-Object { $_.Child -and $_.Stage -ceq 'scan' } | ForEach-Object { $_.Id })
            $descriptorPath = Join-Path $script:SuiteDefaultRoot 'catalog' 'stage-modules' 'protect' 'mock-complete.json'
            $scanDescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines' 'security-copilot.json'
            $script:ChildDir = Join-Path $TestDrive 'child-modules'
            $script:ChildScanDir = Join-Path $TestDrive 'child-modules-scan'
            $null = Initialize-PlantedStageModuleFolder -Path $script:ChildDir -LibRoot $script:LibRoot -DescriptorPath $descriptorPath -Id $protectIds
            $null = Initialize-PlantedStageModuleFolder -Path $script:ChildScanDir -LibRoot $script:LibRoot -DescriptorPath $descriptorPath -ScanDescriptorPath $scanDescriptorPath -Id $scanIds
            [System.IO.File]::WriteAllText((Join-Path $script:ChildDir 'Helper.ps1'), '$context = [pscustomobject]@{ Twin = $twin; Restore = $restore; Stage = ''protect'' }', [System.Text.UTF8Encoding]::new($false))

            # A child process, so that Pester does not start inside Pester. The child gets ids, so its self tests are off and it cannot start another child.
            function Invoke-KitChild {
                param([string]$Root, [string]$ChildStage, [string[]]$Id)
                $kit = Join-Path $script:RepoRoot 'tests' 'unit' 'stage-framework' 'StageModuleContract.Tests.ps1'
                $pesterManifest = Join-Path (Get-Module Pester | Select-Object -First 1).ModuleBase 'Pester.psd1'
                $list = ($Id | ForEach-Object { "'$_'" }) -join ', '
                $code = @(
                    "`$ErrorActionPreference = 'Stop'"
                    "Import-Module '$($pesterManifest.Replace("'", "''"))' -Force"
                    "`$container = New-PesterContainer -Path '$($kit.Replace("'", "''"))' -Data @{ ModuleRoot = '$($Root.Replace("'", "''"))'; Stage = '$ChildStage'; ModuleId = @($list) }"
                    '$configuration = New-PesterConfiguration'
                    '$configuration.Run.Container = $container'
                    '$configuration.Run.PassThru = $true'
                    '$configuration.Output.Verbosity = ''None'''
                    '$result = Invoke-Pester -Configuration $configuration'
                    '"SUMMARY|$($result.Result)|$($result.TotalCount)|$($result.FailedCount)|$($result.FailedContainersCount)"'
                    'foreach ($test in $result.Tests) { "T|$($test.Result)|$($test.ExpandedName)" }'
                ) -join "`n"
                $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
                $lines = @(& pwsh -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1 | ForEach-Object { "$_" })
                $tests = @{}
                $summary = ''
                foreach ($line in $lines) {
                    if ($line.StartsWith('SUMMARY|', [System.StringComparison]::Ordinal)) { $summary = $line }
                    elseif ($line.StartsWith('T|', [System.StringComparison]::Ordinal)) { $parts = $line.Split('|', 3); $tests[$parts[2]] = $parts[1] }
                }
                [pscustomobject]@{ Summary = $summary; Tests = $tests; Text = ($lines -join "`n") }
            }

            $script:Planted = Invoke-KitChild -Root $script:ChildDir -ChildStage 'protect' -Id (@($protectIds) + 'no-such-module')
            $script:PlantedScan = Invoke-KitChild -Root $script:ChildScanDir -ChildStage 'scan' -Id $scanIds
            $script:Good = Invoke-KitChild -Root $script:SuiteDefaultRoot -ChildStage 'protect' -Id @('mock-complete', 'mock-unavailable')
        }

        It 'fails <Id> in the check that guards <Check>, the check that its defect breaks' -ForEach $script:ChildCases {
            $run = if ($Stage -ceq 'scan') { $script:PlantedScan } else { $script:Planted }
            $name = @($run.Tests.Keys | Where-Object { $_.StartsWith("$Id $Text", [System.StringComparison]::Ordinal) })
            $name | Should -HaveCount 1 -Because "the run printed: $($run.Summary)"
            $run.Tests[$name[0]] | Should -BeExactly 'Failed'
        }

        It 'passes <Id>, which keeps the contract, in every check' -ForEach $script:ChildControls {
            $run = if ($Stage -ceq 'scan') { $script:PlantedScan } else { $script:Planted }
            $mine = @($run.Tests.Keys | Where-Object { $_.StartsWith("$Id ", [System.StringComparison]::Ordinal) })
            $mine | Should -HaveCount 6 -Because "the run printed: $($run.Summary)"
            @($mine | Where-Object { $run.Tests[$_] -cne 'Passed' }) | Should -HaveCount 0
        }

        It 'fails the check for hand-built contexts because of the helper in the folder' {
            $name = @($script:Planted.Tests.Keys | Where-Object { $_.StartsWith('builds every context from New-StageContext', [System.StringComparison]::Ordinal) })
            $name | Should -HaveCount 1
            $script:Planted.Tests[$name[0]] | Should -BeExactly 'Failed'
        }

        It 'fails the guard for the id that matches nothing, and fails the run' {
            $name = @($script:Planted.Tests.Keys | Where-Object { $_.StartsWith('guard:', [System.StringComparison]::Ordinal) })
            $name | Should -HaveCount 1
            $script:Planted.Tests[$name[0]] | Should -BeExactly 'Failed'
            $script:Planted.Summary | Should -Match '^SUMMARY\|Failed\|'
        }

        It 'runs the ids that are asked for and no other, and passes: Result Passed, TotalCount above 0, FailedContainersCount 0' {
            $script:Good.Summary | Should -Match '^SUMMARY\|Passed\|(?!0\|)[0-9]+\|0\|0$'
            @($script:Good.Tests.Keys | Where-Object { $_.StartsWith('mock-complete follows the entrypoint', [System.StringComparison]::Ordinal) }) | Should -HaveCount 1
            @($script:Good.Tests.Keys | Where-Object { $_.StartsWith('mock-unavailable follows the entrypoint', [System.StringComparison]::Ordinal) }) | Should -HaveCount 1
            @($script:Good.Tests.Keys | Where-Object { $_.StartsWith('mock-partial ', [System.StringComparison]::Ordinal) -or $_.StartsWith('mock-high-finding ', [System.StringComparison]::Ordinal) }) | Should -HaveCount 0
        }
    }
}
