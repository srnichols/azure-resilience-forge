#Requires -Version 7.4

<#
.SYNOPSIS
    The shared set-up of StageOrchestrator.Tests.ps1, StageOrchestratorContext.Tests.ps1 and StageOrchestratorPlan.Tests.ps1 (R54, a pure move).

.DESCRIPTION
    One test file of 3,164 lines became three; what the three share is here, and a part is given only what its tests read. This file is dot-sourced, so that
    the variables, the functions and the imports land in the scope of the block that dot-sources it (it is not a function). Each test file calls it three times:

        BeforeDiscovery { . <this file> -SetupPhase Discovery -SetupPart <part> }    the tables of cases that -ForEach reads (the Plan part has none)
        BeforeAll       { . <this file> -SetupPhase Run       -SetupPart <part> }    the variables, the functions and the imports of the tests
        AfterAll        { . <this file> -SetupPhase Teardown  -SetupPart <part> }    what BeforeAll changed in the process, given back

    SetupPart is Context (New-StageContext and Resolve-TwinContext), Run (Invoke-StageModules, Get-StageGateOutcome and the module file) or Plan
    (Get-StagePlan.ps1). The text of every section was moved from the old BeforeDiscovery, BeforeAll and AfterAll. What is new: the guards, the two paths (this
    file sits four folders below the root of the repository, a test file three), and the three blocks of imports (a part imports the libraries whose commands it
    calls or mocks). One variable that nothing read, $script:VnetId, was not carried over. Every part keeps the fail-closed az stand-in, the save of
    $global:LASTEXITCODE and the clean-up, because CI runs all of tests/unit in one Pester process: a part must leave no module, no global function or variable
    and no environment change behind (the module-leak check proves it).

    The names of the two parameters are not Phase and Part: a dot-sourced script leaves its parameters in the scope of the caller, where a test must not find them.
#>
param(
    [Parameter(Mandatory)][ValidateSet('Discovery', 'Run', 'Teardown')][string]$SetupPhase,
    [Parameter(Mandatory)][ValidateSet('Context', 'Run', 'Plan')][string]$SetupPart
)

# ---- BeforeDiscovery: the tables of cases (-ForEach data) ----

if ($SetupPhase -eq 'Discovery' -and $SetupPart -eq 'Context') {
    $script:RepoRootForDiscovery = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:FixtureForDiscovery = [System.IO.File]::ReadAllText((Join-Path $script:RepoRootForDiscovery 'tests' 'stage-framework' 'fixtures' 'surface' 'stage-surface.json')) | ConvertFrom-Json -Depth 20
    $script:StageCase = @($script:FixtureForDiscovery.vocabularies.stages | ForEach-Object { @{ StageName = [string]$_ } })
    $script:ExtensionKeyCase = @($script:FixtureForDiscovery.extensionKeys | ForEach-Object {
            @{ KeyStage = [string]$_.stage; KeyName = [string]$_.name; KeyType = [string]$_.type }
        })

    $utc = [System.DateTimeKind]::Utc
    # label | what to change in the eight valid mandatory arguments (a $null value removes the argument) | the parameter that the message must name |
    # whether the module's own check refuses it (typed StageContextInvalid) or PowerShell refuses it while binding.
    $script:RefusalCase = @(
        @{ Label = 'a stage that is not one of the eight'; Edit = @{ Stage = 'recover' }; Parameter = 'Stage'; Typed = $false }
        @{ Label = 'a stage in another letter case'; Edit = @{ Stage = 'Restore' }; Parameter = 'Stage'; Typed = $false }
        @{ Label = 'an uppercase run id'; Edit = @{ RunId = 'Run-1' }; Parameter = 'RunId'; Typed = $false }
        @{ Label = 'an empty run id'; Edit = @{ RunId = '' }; Parameter = 'RunId'; Typed = $false }
        @{ Label = 'a run id of 41 characters'; Edit = @{ RunId = ('a' * 41) }; Parameter = 'RunId'; Typed = $false }
        @{ Label = 'a run id that ends with a line feed'; Edit = @{ RunId = "run-1`n" }; Parameter = 'RunId'; Typed = $false }
        @{ Label = 'a run id that starts with a hyphen'; Edit = @{ RunId = '-run-1' }; Parameter = 'RunId'; Typed = $false }
        @{ Label = 'a run id with an underscore'; Edit = @{ RunId = 'run_1' }; Parameter = 'RunId'; Typed = $false }
        @{ Label = 'a subscription id that is not a GUID'; Edit = @{ SubscriptionId = 'not-a-guid' }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a subscription id in braces'; Edit = @{ SubscriptionId = '{00000000-0000-0000-0000-000000000000}' }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a subscription id without hyphens'; Edit = @{ SubscriptionId = '11111111222233334444555555555555' }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a subscription id that ends with a line feed'; Edit = @{ SubscriptionId = "00000000-0000-0000-0000-000000000000`n" }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a subscription id with a non-hexadecimal digit'; Edit = @{ SubscriptionId = '1111111g-2222-3333-4444-555555555555' }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a subscription id with text before it'; Edit = @{ SubscriptionId = 'x00000000-0000-0000-0000-000000000000' }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a subscription id with text after it'; Edit = @{ SubscriptionId = '00000000-0000-0000-0000-0000000000000' }; Parameter = 'SubscriptionId'; Typed = $true }
        @{ Label = 'a region with a space'; Edit = @{ Region = 'West Europe' }; Parameter = 'Region'; Typed = $false }
        @{ Label = 'a region in capitals'; Edit = @{ Region = 'WestEurope' }; Parameter = 'Region'; Typed = $false }
        @{ Label = 'a region of 2 characters'; Edit = @{ Region = 'we' }; Parameter = 'Region'; Typed = $false }
        @{ Label = 'a region of 31 characters'; Edit = @{ Region = ('w' * 31) }; Parameter = 'Region'; Typed = $false }
        @{ Label = 'a region that starts with a digit'; Edit = @{ Region = '1westeurope' }; Parameter = 'Region'; Typed = $false }
        @{ Label = 'a region that ends with a line feed'; Edit = @{ Region = "westeurope`n" }; Parameter = 'Region'; Typed = $false }
        @{ Label = 'a source group with a slash'; Edit = @{ SourceCellRg = 'rg/source' }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'a source group that ends with a period'; Edit = @{ SourceCellRg = 'rg-source.' }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'a source group of 91 characters'; Edit = @{ SourceCellRg = ('s' * 91) }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'a source group with a space'; Edit = @{ SourceCellRg = 'rg source' }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'a source group with a backslash'; Edit = @{ SourceCellRg = 'rg\source' }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'a source group with a letter outside ASCII'; Edit = @{ SourceCellRg = "rg-caf$([char]0x00E9)" }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'a source group that ends with a line feed'; Edit = @{ SourceCellRg = "rg-source`n" }; Parameter = 'SourceCellRg'; Typed = $true }
        @{ Label = 'an empty source group'; Edit = @{ SourceCellRg = '' }; Parameter = 'SourceCellRg'; Typed = $false }
        @{ Label = 'a twin group with a slash'; Edit = @{ TwinRg = 'rg/twin' }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a twin group that ends with a period'; Edit = @{ TwinRg = 'rg-twin.' }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a twin group of 91 characters'; Edit = @{ TwinRg = ('t' * 91) }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a twin group with a leading space'; Edit = @{ TwinRg = ' rg-twin' }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a twin group equal to the source group'; Edit = @{ TwinRg = 'rg-cell-source' }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a twin group equal to the source group in another letter case'; Edit = @{ TwinRg = 'RG-Cell-SOURCE' }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a twin group equal to the source group with padding'; Edit = @{ TwinRg = ' rg-cell-source ' }; Parameter = 'TwinRg'; Typed = $true }
        @{ Label = 'a cell type that is not one of the five'; Edit = @{ CellType = 'production' }; Parameter = 'CellType'; Typed = $false }
        @{ Label = 'a cell type in another letter case'; Edit = @{ CellType = 'Validation-Twin' }; Parameter = 'CellType'; Typed = $false }
        @{ Label = 'an empty artifacts folder'; Edit = @{ ArtifactsDir = '' }; Parameter = 'ArtifactsDir'; Typed = $false }
        @{ Label = 'an artifacts folder of blanks'; Edit = @{ ArtifactsDir = '   ' }; Parameter = 'ArtifactsDir'; Typed = $true }
        @{ Label = 'an artifacts folder with an illegal character'; Edit = @{ ArtifactsDir = "C:\artifacts\bad$([char]0)name" }; Parameter = 'ArtifactsDir'; Typed = $true }
        @{ Label = 'a manifest that is a string'; Edit = @{ Manifest = 'spec' }; Parameter = 'Manifest'; Typed = $true }
        @{ Label = 'a manifest that is an array'; Edit = @{ Manifest = @(1, 2) }; Parameter = 'Manifest'; Typed = $true }
        @{ Label = 'a manifest that is a number'; Edit = @{ Manifest = 5 }; Parameter = 'Manifest'; Typed = $true }
        @{ Label = 'a restore that is a string'; Edit = @{ Restore = 'restore' }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restore with an unknown member'; Edit = @{ Restore = [pscustomobject]@{ Extra = 1 } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restore with a member in another letter case'; Edit = @{ Restore = [pscustomobject]@{ provider = 'p1' } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restore as a hashtable with an unknown member'; Edit = @{ Restore = @{ Provider = 'p1'; Nope = 1 } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'restored refs that are not a list'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = 'vm' } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'one restored ref that is not in a list'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = '/subscriptions/x' } } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restored ref that is a string'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @('vm') } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restored ref that is null'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @($null) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restored ref without a shape'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @([pscustomobject]@{ kind = 'vm'; resourceId = '/subscriptions/x' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restored ref of an unknown kind'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @([pscustomobject]@{ kind = 'toaster'; shape = 'vm-disk'; resourceId = '/subscriptions/x' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restored ref with a member that the schema does not define'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @([pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = '/subscriptions/x'; extra = 1 }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a restored ref with an empty resource id'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @([pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = '' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'cleanup refs that are not a list'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = 'ref' } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref that is a string'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @('ref') } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref without a resource id'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @([pscustomobject]@{ kind = 'role-assignment'; createdByRunId = 'run-test-1' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref with an empty resource id'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @([pscustomobject]@{ kind = 'role-assignment'; resourceId = ''; createdByRunId = 'run-test-1' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref without a kind'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @([pscustomobject]@{ resourceId = '/subscriptions/x'; createdByRunId = 'run-test-1' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref without a run id'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @([pscustomobject]@{ kind = 'role-assignment'; resourceId = '/subscriptions/x' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref of another run'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @([pscustomobject]@{ kind = 'role-assignment'; resourceId = '/subscriptions/x'; createdByRunId = 'run-other' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a cleanup ref of the same run in another letter case'; Edit = @{ Restore = [pscustomobject]@{ CleanupRefs = @([pscustomobject]@{ kind = 'role-assignment'; resourceId = '/subscriptions/x'; createdByRunId = 'RUN-TEST-1' }) } }; Parameter = 'Restore'; Typed = $true }
        @{ Label = 'a workspace id that is no id'; Edit = @{ WorkspaceResourceId = 'workspace' }; Parameter = 'WorkspaceResourceId'; Typed = $true }
        @{ Label = 'a workspace id of a storage account'; Edit = @{ WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/st1' }; Parameter = 'WorkspaceResourceId'; Typed = $true }
        @{ Label = 'a workspace id without a name'; Edit = @{ WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/' }; Parameter = 'WorkspaceResourceId'; Typed = $true }
        @{ Label = 'a workspace id that ends with a line feed'; Edit = @{ WorkspaceResourceId = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/ws1`n" }; Parameter = 'WorkspaceResourceId'; Typed = $true }
        @{ Label = 'a deadline in local time'; Edit = @{ DeadlineUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Local) }; Parameter = 'DeadlineUtc'; Typed = $true }
        @{ Label = 'a deadline of no kind'; Edit = @{ DeadlineUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Unspecified) }; Parameter = 'DeadlineUtc'; Typed = $true }
        @{ Label = 'a deadline that is text with a Z, which PowerShell reads as local time'; Edit = @{ DeadlineUtc = '2026-11-04T10:00:00Z' }; Parameter = 'DeadlineUtc'; Typed = $true }
        @{ Label = 'a drill start in local time'; Edit = @{ DrillStartUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Local) }; Parameter = 'DrillStartUtc'; Typed = $true }
        @{ Label = 'a drill start of no kind'; Edit = @{ DrillStartUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Unspecified) }; Parameter = 'DrillStartUtc'; Typed = $true }
        @{ Label = 'a drill end in local time'; Edit = @{ DrillEndUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Local) }; Parameter = 'DrillEndUtc'; Typed = $true }
        @{ Label = 'a drill end of no kind'; Edit = @{ DrillEndUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Unspecified) }; Parameter = 'DrillEndUtc'; Typed = $true }
        @{ Label = 'a drill start after the drill end'; Edit = @{ DrillStartUtc = [datetime]::new(2026, 11, 4, 11, 0, 0, $utc); DrillEndUtc = [datetime]::new(2026, 11, 4, 10, 0, 0, $utc) }; Parameter = 'DrillStartUtc'; Typed = $true }
    )

    # The eight mandatory parameters; removing one must be refused.
    $script:MandatoryName = @('Stage', 'RunId', 'SubscriptionId', 'Region', 'SourceCellRg', 'TwinRg', 'CellType', 'ArtifactsDir')

    # A source that carries a character that ValidateSet ignores when it compares with the culture.
    $script:IgnorableCase = @(
        @{ Label = 'a soft hyphen at the end of the stage'; Parameter = 'Stage'; Value = ('restore' + [char]0x00AD) }
        @{ Label = 'a zero-width space at the end of the stage'; Parameter = 'Stage'; Value = ('restore' + [char]0x200B) }
        @{ Label = 'a soft hyphen inside the cell type'; Parameter = 'CellType'; Value = ('validation' + [char]0x00AD + '-twin') }
        @{ Label = 'a zero-width space at the start of the cell type'; Parameter = 'CellType'; Value = ([char]0x200B + 'forensic') }
    )
}

if ($SetupPhase -eq 'Discovery' -and $SetupPart -eq 'Run') {
    # label | what to change in a valid row (the text <remove> takes the member out) | a text that the message names. A row that is not an object is
    # given as Replace.
    $script:BadRowCase = @(
        @{ Label = 'a row that is a string'; Replace = 'a-mod'; Edit = @{}; Names = '\[0\]' }
        @{ Label = 'a row that is a number'; Replace = 5; Edit = @{}; Names = '\[0\]' }
        @{ Label = 'a row without an id'; Edit = @{ id = '<remove>' }; Names = '\[0\]' }
        @{ Label = 'an empty id'; Edit = @{ id = '' }; Names = '\[0\]' }
        @{ Label = 'an id that is a number'; Edit = @{ id = 5 }; Names = '\[0\]' }
        @{ Label = 'an id with a capital'; Edit = @{ id = 'Mod' }; Names = '\[0\]' }
        @{ Label = 'an id with an underscore'; Edit = @{ id = 'a_mod' }; Names = '\[0\]' }
        @{ Label = 'an id that starts with a hyphen'; Edit = @{ id = '-mod' }; Names = '\[0\]' }
        @{ Label = 'an id of 65 characters'; Edit = @{ id = ('a' * 65) }; Names = '\[0\]' }
        @{ Label = 'an id that ends with a line feed'; Edit = @{ id = "a-mod`n" }; Names = '\[0\]' }
        @{ Label = 'an id with a path in it'; Edit = @{ id = '..\evil' }; Names = '\[0\]' }
        @{ Label = 'enabled as text'; Edit = @{ enabled = 'true' }; Names = "'a-mod'" }
        @{ Label = 'enabled as a number'; Edit = @{ enabled = 1 }; Names = "'a-mod'" }
        @{ Label = 'enabled left out'; Edit = @{ enabled = '<remove>' }; Names = "'a-mod'" }
        @{ Label = 'required as text'; Edit = @{ required = 'false' }; Names = "'a-mod'" }
        @{ Label = 'required left out'; Edit = @{ required = '<remove>' }; Names = "'a-mod'" }
        @{ Label = 'a mode of both'; Edit = @{ mode = 'both' }; Names = "'a-mod'" }
        @{ Label = 'a mode in another letter case'; Edit = @{ mode = 'Gate' }; Names = "'a-mod'" }
        @{ Label = 'a mode left out'; Edit = @{ mode = '<remove>' }; Names = "'a-mod'" }
        @{ Label = 'a mode that is a number'; Edit = @{ mode = 1 }; Names = "'a-mod'" }
        @{ Label = 'a row of another stage'; Edit = @{ stage = 'scan' }; Names = "'a-mod'" }
        @{ Label = 'a stage that is a number'; Edit = @{ stage = 5 }; Names = "'a-mod'" }
        @{ Label = 'options that are text'; Edit = @{ options = 'timeoutMinutes' }; Names = "'a-mod'" }
        @{ Label = 'options that are a list'; Edit = @{ options = @(1, 2) }; Names = "'a-mod'" }
        @{ Label = 'a class that is a number'; Edit = @{ class = 5 }; Names = "'a-mod'" }
        @{ Label = 'a source that none of the four'; Edit = @{ source = 'file' }; Names = "'a-mod'" }
        @{ Label = 'a source that is a number'; Edit = @{ source = 5 }; Names = "'a-mod'" }
        # recommended is a boolean when a row names it (a row that names neither recommended nor weight is read as not recommended, weight 1).
        @{ Label = 'recommended as text'; Edit = @{ recommended = 'true' }; Names = "'a-mod'.*recommended" }
        @{ Label = 'recommended as a number'; Edit = @{ recommended = 1 }; Names = "'a-mod'.*recommended" }
        @{ Label = 'recommended that is named and null'; Edit = @{ recommended = $null }; Names = "'a-mod'.*recommended" }
        @{ Label = 'recommended as a list'; Edit = @{ recommended = @($true) }; Names = "'a-mod'.*recommended" }
    )

    # label | the body of a module script that returns something that the run must not keep | what the diagnostic says. @@ID@@ is the id of the row.
    $script:BadOutputCase = @(
        @{ Label = 'nothing'; Body = '$null = 1'; Says = 'returned 0 objects' }
        @{ Label = 'two results'; Body = '$one = New-StageModuleResult -Stage $Context.Stage -ModuleId ''@@ID@@'' -CoverageState unavailable -Reason customer-config; $one; $one'; Says = 'returned 2 objects' }
        @{ Label = 'a string'; Body = '''done'''; Says = 'did not return a result object' }
        @{ Label = 'a number'; Body = '5'; Says = 'did not return a result object' }
        @{ Label = 'null'; Body = '$null'; Says = 'did not return a result object' }
        @{ Label = 'the result of another module'; Body = 'New-StageModuleResult -Stage $Context.Stage -ModuleId ''another-mod'' -CoverageState unavailable -Reason customer-config'; Says = 'module id of the result is not the id of the row' }
        @{ Label = 'a result of another stage'; Body = 'New-StageModuleResult -Stage scan -ModuleId ''@@ID@@'' -CoverageState unavailable -Reason customer-config'; Says = 'stage of the result is not the stage of the run' }
        @{ Label = 'an object that is no result'; Body = '@{ schemaVersion = ''2.0'' }'; Says = 'breaks the stage-result contract' }
        @{ Label = 'a result of an unknown schema version'; Body = '[pscustomobject]@{ schemaVersion = ''9.9'' }'; Says = 'breaks the stage-result contract' }
        @{ Label = 'a scan result of schemaVersion 1.0 in a stage that is not scan'; Body = 'New-ScanEngineResult -EngineId ''@@ID@@'' -EngineVersion ''1'' -Mode advisory -Required $false -StartedAt ([datetime]::UtcNow) -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason customer-config'; Says = 'only the stage scan takes one' }
        @{ Label = 'a finding in the category advisory from a module that is not ai-triage'; Body = 'New-StageModuleResult -Stage $Context.Stage -ModuleId ''@@ID@@'' -CoverageState complete -Scope @{ unit = ''restored-ref''; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } -Finding @(@{ id = ''f1''; severity = ''info''; category = ''advisory''; title = ''t'' })'; Says = 'reserved for ai-triage' }
    )

    # mode | required | state | the severities of the findings | the outcome | the reasons, for a module with the id m.
    $script:GateCase = @(
        @{ Mode = 'gate'; Required = $true; State = 'partial'; Severities = @(); Outcome = 'failed'; Reasons = @('required-incomplete:m') }
        @{ Mode = 'gate'; Required = $true; State = 'skipped'; Severities = @(); Outcome = 'failed'; Reasons = @('required-incomplete:m') }
        @{ Mode = 'gate'; Required = $true; State = 'unavailable'; Severities = @(); Outcome = 'failed'; Reasons = @('required-incomplete:m') }
        @{ Mode = 'gate'; Required = $true; State = 'complete'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'gate'; Required = $true; State = 'not-applicable'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'gate'; Required = $false; State = 'partial'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'gate'; Required = $false; State = 'unavailable'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'advisory'; Required = $true; State = 'unavailable'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'advisory'; Required = $true; State = 'partial'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'advisory'; Required = $true; State = 'skipped'; Severities = @(); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'gate'; Required = $false; State = 'complete'; Severities = @('high'); Outcome = 'failed'; Reasons = @('gate-finding:m') }
        @{ Mode = 'gate'; Required = $false; State = 'complete'; Severities = @('critical'); Outcome = 'failed'; Reasons = @('gate-finding:m') }
        @{ Mode = 'gate'; Required = $false; State = 'complete'; Severities = @('low', 'info', 'high'); Outcome = 'failed'; Reasons = @('gate-finding:m') }
        @{ Mode = 'gate'; Required = $false; State = 'complete'; Severities = @('medium'); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'gate'; Required = $false; State = 'complete'; Severities = @('low', 'info'); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'advisory'; Required = $false; State = 'complete'; Severities = @('critical'); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'advisory'; Required = $true; State = 'partial'; Severities = @('high'); Outcome = 'passed'; Reasons = @() }
        @{ Mode = 'gate'; Required = $true; State = 'partial'; Severities = @('high'); Outcome = 'failed'; Reasons = @('gate-finding:m', 'required-incomplete:m') }
        @{ Mode = 'gate'; Required = $true; State = 'not-applicable'; Severities = @('high'); Outcome = 'failed'; Reasons = @('gate-finding:m') }
    )

    # label | a result item that the gate refuses.
    $script:BadGateInput = @(
        @{ Label = 'a string'; Item = 'result' }
        @{ Label = 'a number'; Item = 5 }
        @{ Label = 'an object with no module'; Item = [pscustomobject]@{ mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'a module without an id'; Item = [pscustomobject]@{ module = [pscustomobject]@{ version = '1' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'an empty module id'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = '' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'a module id that is a number'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 5 }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'no mode'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'a mode of both'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'both'; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'a mode in another letter case'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'Gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'required as text'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = 'true'; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'no required flag'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; coverage = [pscustomobject]@{ state = 'complete' } } }
        @{ Label = 'no coverage'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true } }
        @{ Label = 'a coverage state that is unknown'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'done' } } }
        @{ Label = 'a coverage state in another letter case'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'Complete' } } }
        @{ Label = 'a finding without a severity'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f' }) } }
        @{ Label = 'a finding of an unknown severity'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ severity = 'urgent' }) } }
        @{ Label = 'a finding of a severity in capitals'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ severity = 'HIGH' }) } }
        @{ Label = 'a finding that is a string'; Item = [pscustomobject]@{ module = [pscustomobject]@{ id = 'm' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @('high') } }
    )
}

if ($SetupPhase -eq 'Discovery' -and $SetupPart -eq 'Context') {
    # What a mocked Resolve-TwinContext answers when New-StageContext cannot use it: nothing, no VnetId, a VnetId that is no usable text.
    $script:TwinAnswerCase = @(
        @{ Label = 'null'; Answer = $null }
        @{ Label = 'an object without VnetId'; Answer = [pscustomobject]@{ Region = 'x' } }
        @{ Label = 'a VnetId that is null'; Answer = [pscustomobject]@{ VnetId = $null } }
        @{ Label = 'a VnetId that is not a string'; Answer = [pscustomobject]@{ VnetId = 5 } }
        @{ Label = 'an empty VnetId'; Answer = [pscustomobject]@{ VnetId = '' } }
    )

    # What the list of networks of the twin group answers when Resolve-TwinContext must leave VnetId null.
    $vnetBase = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks'
    $script:VnetListCase = @(
        @{ Label = 'no network'; Response = [pscustomobject]@{ value = @() } }
        @{ Label = 'two networks'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = "$vnetBase/a" }, [pscustomobject]@{ id = "$vnetBase/b" }) } }
        @{ Label = 'one network and a nextLink'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = "$vnetBase/a" }); nextLink = 'https://management.azure.com/next' } }
        @{ Label = 'no network and a nextLink'; Response = [pscustomobject]@{ value = @(); nextLink = 'https://management.azure.com/next' } }
        @{ Label = 'nothing at all'; Response = $null }
        @{ Label = 'a string'; Response = 'networks' }
        @{ Label = 'an object without value'; Response = [pscustomobject]@{ other = 1 } }
        @{ Label = 'a value that is not a list'; Response = [pscustomobject]@{ value = 'x' } }
        @{ Label = 'one item without an id'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ name = 'a' }) } }
        @{ Label = 'one item with an empty id'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = '' }) } }
        @{ Label = 'one item that is null'; Response = [pscustomobject]@{ value = @($null) } }
        @{ Label = 'one network of another group'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/a' }) } }
        @{ Label = 'one network of another subscription'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/a' }) } }
        @{ Label = 'one id that is a subnet'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = "$vnetBase/a/subnets/s" }) } }
        @{ Label = 'one id of another resource type'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Storage/storageAccounts/a' }) } }
        @{ Label = 'one id with a query string'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = "$vnetBase/a?x=1" }) } }
        @{ Label = 'one id that ends with a line feed'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = "$vnetBase/a`n" }) } }
        @{ Label = 'one id that is not a string'; Response = [pscustomobject]@{ value = @([pscustomobject]@{ id = 5 }) } }
    )
}

if ($SetupPhase -eq 'Discovery' -and $SetupPart -eq 'Run') {
    # What timeoutMinutes of a row may hold and still leave the 15 minutes.
    $script:TimeoutFallbackCase = @(
        @{ Label = 'zero'; Value = 0 }, @{ Label = 'negative'; Value = -5 }, @{ Label = 'text'; Value = 'soon' }, @{ Label = 'null'; Value = $null }, @{ Label = 'not a number'; Value = [double]::NaN }, @{ Label = 'a boolean'; Value = $true }
    )

    # An input of Get-StageGateOutcome that holds no result.
    $script:EmptyGateInputCase = @(
        @{ Label = 'an empty list'; Empty = @() }
        @{ Label = 'null'; Empty = $null }
    )

    # What a row does to coverage.incomplete: the id is listed when the row has a result (it ran, or it is switched off and recommended),
    # is recommended or enabled, has a weight above 0 and a state that is neither complete nor not-applicable. HasWeight false leaves the member out of the row;
    # a weight that is no finite number of a number type counts as 1 (the reading of the scan foundation's Get-ScanEngineRow). State is the state of the module that runs.
    $script:IncompleteCase = @(
        @{ Label = 'enabled, recommended, weight 3, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 3; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, weight 1, unavailable'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 1; State = 'unavailable'; Listed = $true }
        @{ Label = 'enabled, recommended, weight 0, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 0; State = 'partial'; Listed = $false }
        @{ Label = 'enabled, recommended, weight 0, unavailable'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 0; State = 'unavailable'; Listed = $false }
        @{ Label = 'enabled, recommended, a weight below 0, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = -1; State = 'partial'; Listed = $false }
        @{ Label = 'enabled, recommended, no weight member, partial'; Enabled = $true; Recommended = $true; HasWeight = $false; Weight = 0; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight that is text, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 'heavy'; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight that is the text 0, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = '0'; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight that is null, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = $null; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight that is a boolean, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = $true; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight that is not a number, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = [double]::NaN; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight of positive infinity, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = [double]::PositiveInfinity; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight of negative infinity, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = [double]::NegativeInfinity; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a weight of [uint64]::MaxValue, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = [uint64]::MaxValue; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a big integer above [long]::MaxValue, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = [System.Numerics.BigInteger]::Pow(2, 70); State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, a big integer that no double holds, partial'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = [System.Numerics.BigInteger]::Pow(10, 400); State = 'partial'; Listed = $true }
        @{ Label = 'enabled, recommended, weight 2, complete'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 2; State = 'complete'; Listed = $false }
        @{ Label = 'enabled, recommended, weight 2, not-applicable'; Enabled = $true; Recommended = $true; HasWeight = $true; Weight = 2; State = 'not-applicable'; Listed = $false }
        @{ Label = 'enabled, not recommended, weight 1, partial'; Enabled = $true; Recommended = $false; HasWeight = $true; Weight = 1; State = 'partial'; Listed = $true }
        @{ Label = 'enabled, not recommended, weight 1, complete'; Enabled = $true; Recommended = $false; HasWeight = $true; Weight = 1; State = 'complete'; Listed = $false }
        @{ Label = 'switched off, recommended, weight 2 (a skipped result)'; Enabled = $false; Recommended = $true; HasWeight = $true; Weight = 2; State = 'skipped'; Listed = $true }
        @{ Label = 'switched off, recommended, weight 0 (a skipped result)'; Enabled = $false; Recommended = $true; HasWeight = $true; Weight = 0; State = 'skipped'; Listed = $false }
        @{ Label = 'switched off, recommended, no weight member (a skipped result)'; Enabled = $false; Recommended = $true; HasWeight = $false; Weight = 0; State = 'skipped'; Listed = $true }
    )
}

# ---- BeforeAll: the variables, the stand-in, the imports and the functions of the tests ----

if ($SetupPhase -eq 'Run') {
    # Recorded before the first import: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibRoot 'StageOrchestrator.psm1'
    $script:Fixture = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'surface' 'stage-surface.json')) | ConvertFrom-Json -Depth 20
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' '_common.ps1')
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Context') {
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules' 'lib' 'Find-HandBuiltStageContext.ps1')
}

if ($SetupPhase -eq 'Run') {
    # A fail-closed stand-in at global scope: Mock -ModuleName only finds a command that is visible from the module scope, and a call that
    # escapes a mock stops here instead of reaching a real az.
    function global:az { $global:LASTEXITCODE = 99; throw 'az was called without a mock' }
    # The fake az, the mocks of az and the runs of the plan script set $global:LASTEXITCODE: the value that was there is given back in AfterAll.
    $exitCodeVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $script:ExitCodeBefore = [pscustomobject]@{ Defined = ($null -ne $exitCodeVariable); Value = $(if ($null -ne $exitCodeVariable) { $exitCodeVariable.Value } else { $null }) }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Context') {
    # No -Force on any of these: a mock in a module scope must survive an import, and a second load would replace the module that the others hold.
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module $script:ModulePath -ErrorAction Stop
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Run') {
    # No -Force on any of these: a mock in a module scope must survive an import, and a second load would replace the module that the others hold.
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
    Import-Module $script:ModulePath -ErrorAction Stop
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Plan') {
    # No -Force on any of these: a mock in a module scope must survive an import, and a second load would replace the module that the others hold.
    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module $script:ModulePath -ErrorAction Stop
}

if ($SetupPhase -eq 'Run') {
    $script:SubscriptionId = '00000000-0000-0000-0000-000000000000'
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Context') {
    # The wrong values of each extension key, by its type; the ranges themselves come from the fixture.
    $script:WrongExtensionValue = @{
        int        = @('60', 60.5, $true, $null, [long]60, @(60), [pscustomobject]@{ a = 1 })
        string     = @(5, $true, $null, @('aks'), [char]'a', [pscustomobject]@{ a = 1 })
        'string[]' = @('10.0.0.0/16', 5, $true, $null, @(5), @($null), [pscustomobject]@{ a = 1 })
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -in 'Context', 'Run') {
    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script; $null }
        catch { $_ }
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Context') {
    function Get-BaseArgument {
        # The eight mandatory parameters, valid. A new hashtable on every call.
        [ordered]@{
            Stage          = 'restore'
            RunId          = 'run-test-1'
            SubscriptionId = $script:SubscriptionId
            Region         = 'westeurope'
            SourceCellRg   = 'rg-cell-source'
            TwinRg         = 'rg-twin-validation'
            CellType       = 'validation-twin'
            ArtifactsDir   = (Join-Path $TestDrive 'artifacts')
        }
    }

    function Get-ValidRef {
        [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Compute/virtualMachines/vm1' }
    }

    function Get-ValidCleanupRef {
        [pscustomobject]@{ kind = 'role-assignment'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments/abc'; createdByRunId = 'run-test-1'; jobId = 'job-1' }
    }

    function Get-ExtensionRow {
        # The fixture rows of one stage, in list order.
        param([Parameter(Mandatory)][string]$Stage)
        @($script:Fixture.extensionKeys | Where-Object { $_.stage -ceq $Stage })
    }

    function Get-ValidExtensionValue {
        # A value inside the range of a fixture row, other than its default when the row allows one.
        param([Parameter(Mandatory)][object]$Row)
        switch ($Row.type) {
            'int' { [int]$Row.range.max }
            'string' {
                if ($Row.range.PSObject.Properties['values']) { [string]@($Row.range.values)[-1] } else { 'x' * [int]$Row.range.maxLength }
            }
            'string[]' { [string[]]@('10.0.0.0/16', 'fd00::/8') }
            default { [pscustomobject]@{ Any = 'thing' } }
        }
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Run') {
    # ---- helpers of the run of the modules
    function Get-TestCulture {
        # The culture of that name, or the invariant culture where the runtime has no culture data (invariant globalization): the test then
        # asserts the same order and proves less, and does not fail for the lack of the data.
        param([Parameter(Mandatory)][string]$Name)
        try { [System.Globalization.CultureInfo]::new($Name) } catch { [System.Globalization.CultureInfo]::InvariantCulture }
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -in 'Run', 'Plan') {
    function Reset-Work {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        # TestDrive lives as long as a Describe, so a file that one test writes would be seen by the next: every test gets a folder of its own.
        $script:Work = Join-Path $TestDrive ('work-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Work -Force
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Run') {
    function New-ModuleDir {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        # An empty folder for module scripts under the folder of the test.
        param([string]$Name = ([guid]::NewGuid().ToString('N')))
        $path = Join-Path $script:Work "modules-$Name"
        $null = New-Item -ItemType Directory -Path $path -Force
        $path
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -in 'Run', 'Plan') {
    function Set-ModuleScript {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        # Writes <Id>.ps1 with the stage-module entrypoint. The body and the preflight body can use $Context, $Options and the commands of the two
        # libraries, which the script imports itself. The default preflight passes.
        param(
            [Parameter(Mandatory)][string]$Root,
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][string]$Body,
            [string]$PreflightBody = 'return @([pscustomobject]@{ id = ''prereq''; ok = $true; kind = ''customer-config''; message = ''ready'' })'
        )
        $lines = @(
            '[CmdletBinding()]'
            'param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)'
            'Set-StrictMode -Version Latest'
            '$ErrorActionPreference = ''Stop'''
            "Import-Module '$(Join-Path $script:LibRoot 'ScanEngine.Common.psm1')'"
            "Import-Module '$(Join-Path $script:LibRoot 'StageModule.Common.psm1')'"
            'if ($Preflight) {'
            $PreflightBody.Replace('@@ID@@', $Id)
            '}'
            $Body.Replace('@@ID@@', $Id)
        )
        [System.IO.File]::WriteAllText((Join-Path $Root "$Id.ps1"), ($lines -join "`n"), [System.Text.UTF8Encoding]::new($false))
    }

    function Get-ResultBody {
        # A body that returns a valid native result of the stage of the context. The scope and the reason fit the state.
        param(
            [Parameter(Mandatory)][string]$Id,
            [ValidateSet('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')][string]$State = 'complete',
            [string]$Finding = ''
        )
        $arguments = switch ($State) {
            'complete' { '-CoverageState complete -Scope @{ unit = ''restored-ref''; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }' }
            'partial' { '-CoverageState partial -Reason timeout -Scope @{ unit = ''restored-ref''; total = 4; inspected = 2; skipped = 0; timedOut = 2; failed = 0 }' }
            'skipped' { '-CoverageState skipped -Reason disabled' }
            'unavailable' { '-CoverageState unavailable -Reason customer-config' }
            'not-applicable' { '-CoverageState not-applicable -Reason no-matching-workload' }
        }
        $findingText = if ($Finding) { " -Finding @(@{ id = 'f1'; severity = '$Finding'; category = 'posture'; title = 't' })" } else { '' }
        "New-StageModuleResult -Stage `$Context.Stage -ModuleId '$Id' $arguments$findingText"
    }

    function New-RunContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        # A stage context from New-StageContext (Resolve-TwinContext must be mocked by the caller).
        param(
            [string]$Stage = 'protect',
            [object]$DeadlineUtc = $null,
            [string]$ArtifactsDir = (Join-Path $script:Work 'run-artifacts')
        )
        $arguments = @{ Stage = $Stage; RunId = 'run-test-1'; SubscriptionId = $script:SubscriptionId; Region = 'westeurope'; SourceCellRg = 'rg-cell-source'; TwinRg = 'rg-twin-validation'; CellType = 'validation-twin'; ArtifactsDir = $ArtifactsDir }
        if ($null -ne $DeadlineUtc) { $arguments['DeadlineUtc'] = $DeadlineUtc }
        New-StageContext @arguments
    }
}

if ($SetupPhase -eq 'Run' -and $SetupPart -eq 'Run') {
    function New-Row {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        # A row of the profile, as Resolve-StageProfile writes it: recommended and weight come after class. A row is recommended unless the test
        # says it is not (the descriptor of a module that is on by default recommends it), and has the weight 1.
        param(
            [Parameter(Mandatory)][string]$Id,
            [string]$Stage = 'protect',
            [bool]$Enabled = $true,
            [string]$Mode = 'advisory',
            [bool]$Required = $false,
            [string]$Class = '',
            [string]$Source = 'default',
            [object]$Options = $null,
            [bool]$Recommended = $true,
            [object]$Weight = 1.0
        )
        $table = if ($null -ne $Options) { $Options } else { [ordered]@{} }
        [pscustomobject][ordered]@{ id = $Id; stage = $Stage; enabled = $Enabled; mode = $Mode; required = $Required; options = $table; source = $Source; reason = $null; class = $Class; recommended = $Recommended; weight = $Weight }
    }

    function Get-TreeListing {
        # Every file and folder under a path, as sorted full names; an empty list when the path is not there.
        param([Parameter(Mandatory)][string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return @() }
        @(Get-ChildItem -LiteralPath $Path -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
    }
}

# ---- AfterAll: what BeforeAll changed in the process, given back ----

if ($SetupPhase -eq 'Teardown') {
    Remove-Item -Path 'Function:\az' -ErrorAction SilentlyContinue
    if ($script:ExitCodeBefore.Defined) { $global:LASTEXITCODE = $script:ExitCodeBefore.Value }
    else { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
    # A shared library that another file loaded stays, with the instance that its dependents hold: the one-process run of tests/unit must see the module table as it was.
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported unless they are in the top-level table.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}
