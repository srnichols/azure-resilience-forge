# Test support of the replication-restore group failure matrix. Dot-source it from a test file in BeforeAll, after tests/replication-restore/_common.ps1, tests/replication-restore/AsrTestSupport.ps1 and
# tests/replication-restore/fixtures/modules/asr-test-failover/Support.ps1 (it reuses Get-AsrModuleConstant, Get-AsrTestId and New-TfContext), and after the module tests/replication-restore/AsrServiceFake.psm1 is
# imported. It defines functions only and nothing runs when it is loaded. It sits under the fixture folder of the matrix; the tests read only its *.json files as fixtures. It holds no world of its own: the service is the module AsrServiceFake, and this file only wires it to the commands of the product.
#
#   New-MatrixCase          a case: a timeline, a context with a folder of leases of its own, a service with the recovery group, the log of the executor calls and the list of the unanswered
#                           calls that the case means (Meant: "METHOD path"), which Assert-NoUnmeantUnanswered lets through.
#   Install-MatrixMock      the Mocks of one case, each behind a default Mock that throws where the matrix asks for one: the door of the client and of the Resource Graph reader (the service),
#                           the clock (the module and the script of the provider), the core pre-flight of the stage-module framework (a stand-in that passes) and the spy around the real cleanup executor.
#   Add-MatrixItem          an item of the service, and its id.
#   Invoke-MatrixProvider   the real provider script over the case: {Result, Error}, the error being what the script threw.
#   Get-MatrixExecutorCall  the calls of the cleanup executor that the spy recorded, optionally of one site (script, RestoreProvider, AsrCleanupGuard).
#   Get-MatrixRefOf         the cleanup ref of an item in a result.
#   Install-MatrixSpy       recording Mocks (they call the real command) around Add-RestoreCleanupRef, Set-RestoreCleanupProof and Start-AsrTestFailover, each entry carrying the number of calls
#                           that the service had received when the command was entered and when it returned: the order of the calls is read from those numbers, not from the text of a script.
#   Install-MatrixRestoreProviderMock  the clock and the stand-in for the core checks in the module RestoreProvider, for a provider that Invoke-RestoreProvider runs (it runs the script in the session
#                           state of that module, where the Mocks of the test scope are not seen).
#   Set-MatrixManifest, Invoke-MatrixFramework  the options of spec.restore in the context, and the real Invoke-RestoreProvider over the case: {Result, Error}.
#   Get-MatrixSpyCall       the entries of the spies, optionally of one command.
#   Get-MatrixWriteCall     the calls of the service that are no read: no GET and no Resource Graph read.
#   Get-MatrixStartCall     the POSTs that start a test failover, and Get-MatrixCleanupCall those that start its cleanup.
#   Invoke-MatrixDrillStep  the end-of-drill call of the driver: the real executor over the refs of a result, with the DEFAULT budget.
#   New-MatrixNextContext   the context of the next run of the same twin: another run id over the same folder of leases.
#   Get-MatrixC203Problem   what Test-Json finds wrong with a provider result against the restore-provider-result schema.
#   Get-MatrixAuditContext  the context of the case with no deadline, for the reads that audit it afterwards.
#   Get-ItemSummary         the summary of a replicated item as the modules read it, and Start-TestFailoverOf a test failover of an item through the real client.
#   Get-Thrown              the ErrorRecord that a script block throws, or $null.

Set-StrictMode -Version Latest

function Get-Thrown {
    # The ErrorRecord that a script block throws, or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock]$Script)

    try { $null = & $Script } catch { return $_ }
    $null
}

function New-MatrixCase {
    <#
    .SYNOPSIS
        A case: the timeline, the context (its own folder of leases under $TestDrive: a Describe-wide folder would leak a lease into the next test), the service with the recovery group
        rg-dr-test in eastus, the twin network of the context in eastus and the log of the executor calls.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$RunId = 'dr-20261110-0a1b2c3d', [Nullable[datetime]]$DeadlineUtc)

    $timeline = New-AsrFakeTimeline
    $context = New-TfContext -ArtifactsDir (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))) -DeadlineUtc $DeadlineUtc -RunId $RunId
    $service = New-AsrFakeService -Timeline $timeline -Context $context -Subscription (Get-AsrTestId -Kind 'subscription')
    Add-AsrFakeGroup -Service $service -Name 'rg-dr-test' -Location 'eastus'
    [pscustomobject]@{ Timeline = $timeline; Context = $context; Service = $service; Executor = [System.Collections.Generic.List[object]]::new(); Spy = [System.Collections.Generic.List[object]]::new(); Meant = [System.Collections.Generic.List[string]]::new(); Vault = (Get-AsrFakeVaultId -Service $service) }
}

function Install-MatrixExecutorSpy {
    <#
    .SYNOPSIS
        A recording Mock around the REAL Invoke-RestoreCleanup at the three places that call it (the script of the provider, RestoreProvider itself and AsrCleanupGuard): it records the
        bound parameters, the refs, the budget and the result, runs the real executor inside the window of one executor call (refs x (wait bound + margin) + margin seconds of fake time:
        the bound read from the client, never typed here) and returns what the real executor returned.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    $original = (Get-Module -Name RestoreProvider).ExportedFunctions['Invoke-RestoreCleanup']
    if ($null -eq $original) { throw 'RestoreProvider is not loaded, so there is no executor to wrap.' }
    $timeline = $Case.Timeline
    $log = $Case.Executor
    $wait = [int](Get-AsrModuleConstant -Name AsrCleanupWaitSeconds)
    $margin = [int](Get-AsrModuleConstant -Name AsrCleanupMarginSeconds)
    $enter = Get-Command -Name Enter-AsrFakeWindow
    $exit = Get-Command -Name Exit-AsrFakeWindow
    foreach ($site in @('script', 'RestoreProvider', 'AsrCleanupGuard')) {
        $label = $site
        $body = ({
                param($CleanupRefs, $Context, $HandlerRoot, $ProtectedResourceGroup, $BudgetSeconds, [switch]$WhatIf, [switch]$Confirm)
                $bound = @{}
                # -WhatIf and -Confirm are declared above, because a Mock hands its block only what the block declares: a spy that did not would run a call that asked for -WhatIf for real.
                foreach ($key in $PSBoundParameters.Keys) { $bound[$key] = $PSBoundParameters[$key] }
                $refs = @($CleanupRefs)
                $entry = [pscustomobject]@{ Site = $label; Index = $log.Count; At = $timeline.Now; Bound = [string[]]@($bound.Keys | Sort-Object); BudgetSeconds = $(if ($bound.ContainsKey('BudgetSeconds')) { $BudgetSeconds } else { $null }); RefCount = $refs.Count; Ref = $refs; Result = $null; Error = $null; Used = 0.0 }
                $log.Add($entry)
                & $enter -Timeline $timeline -Seconds ($refs.Count * ($wait + $margin) + $margin) -Label 'executor call'
                try { $entry.Result = & $original @bound; $entry.Result }
                catch { $entry.Error = $_; throw }
                finally { $entry.Used = & $exit -Timeline $timeline }
            }.GetNewClosure())
        if ($site -ceq 'script') { Mock -CommandName Invoke-RestoreCleanup -MockWith $body }
        else { Mock -CommandName Invoke-RestoreCleanup -ModuleName $site -MockWith $body }
    }
}

function Install-MatrixMock {
    <#
    .SYNOPSIS
        Registers the Mocks of one case. Call it from BeforeEach, in the scope of the test (a Mock must run there). Invoke-ScanAzGraph stays real, so the real query text is what the
        service answers.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    $door = Get-AsrFakeRequestBody -Service $Case.Service
    foreach ($module in @('AsrReplication', 'ScanQuery')) {
        Mock -CommandName Invoke-ScanAzRest -ModuleName $module -MockWith { throw 'Invoke-ScanAzRest was called with no service behind it' }
        Mock -CommandName Invoke-ScanAzRest -ModuleName $module -MockWith $door
    }
    $now = Get-AsrFakeNowBody -Timeline $Case.Timeline
    $sleep = Get-AsrFakeSleepBody -Timeline $Case.Timeline
    Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith $now
    Mock -CommandName Start-AsrSleep -ModuleName AsrReplication -MockWith $sleep
    Mock -CommandName Get-AsrNow -MockWith $now
    Mock -CommandName Start-AsrSleep -MockWith $sleep
    # The core checks of the pre-flight (target-vnet, region, role) are the stage-module framework's and read the twin network and the permissions of the account: a stand-in passes each id that the provider asks for.
    Mock -CommandName Test-RestorePreflight -MockWith { throw 'Test-RestorePreflight was called with no stand-in for this case' }
    Mock -CommandName Test-RestorePreflight -MockWith (Get-MatrixPreflightBody)
    Install-MatrixExecutorSpy -Case $Case
}

function Get-MatrixPreflightBody {
    # The body of the stand-in for the core checks of the stage-module framework (Test-RestorePreflight): every id that the provider asks for passes.
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param()

    {
        param($Context, $Checks)
        $null = $Context
        [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $(if ($_ -is [string]) { $_ } else { [string]$_['Id'] }); state = 'pass'; reason = $null } }) }
    }
}

function Install-MatrixRestoreProviderMock {
    <#
    .SYNOPSIS
        The Mocks for a provider that Invoke-RestoreProvider runs: the function runs the script in the session state of RestoreProvider, where the Mocks of the test scope are not seen, so the clock and the
        stand-in for the core checks are registered in that module as well (each behind a default Mock that throws). The cleanup executor is Mocked there by Install-MatrixMock.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    $now = Get-AsrFakeNowBody -Timeline $Case.Timeline
    $sleep = Get-AsrFakeSleepBody -Timeline $Case.Timeline
    Mock -CommandName Get-AsrNow -ModuleName RestoreProvider -MockWith $now
    Mock -CommandName Start-AsrSleep -ModuleName RestoreProvider -MockWith $sleep
    Mock -CommandName Test-RestorePreflight -ModuleName RestoreProvider -MockWith { throw 'Test-RestorePreflight was called with no stand-in for this case' }
    Mock -CommandName Test-RestorePreflight -ModuleName RestoreProvider -MockWith (Get-MatrixPreflightBody)
}

function Set-MatrixManifest {
    # The options of spec.restore of the manifest in the context (the vault, and what the case adds): Invoke-RestoreProvider reads the options of the provider there.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [hashtable]$Option = @{})

    $options = [ordered]@{ vaultId = $Case.Vault }
    foreach ($key in $Option.Keys) { $options[$key] = $Option[$key] }
    $Case.Context.Manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = [pscustomobject]$options } } }
}

function Invoke-MatrixFramework {
    # The real Invoke-RestoreProvider over the case: the pre-flight, the provider, and after a failure the second cleanup of the framework. Returns {Result, Error}: what it returned and what it
    # threw (a RestoreProviderError holds the partial result in Exception.Result and the reason in Exception.Reason).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Case, [hashtable]$Option = @{}, [string]$ProviderId = 'asr-test-failover')

    Set-MatrixManifest -Case $Case -Option $Option
    $plan = [pscustomobject]@{ chosen = $ProviderId; chosenKind = 'native'; skipped = @() }
    $result = $null
    $thrown = $null
    try { $result = Invoke-RestoreProvider -Plan $plan -Context $Case.Context }
    catch { $thrown = $_ }
    [pscustomobject]@{ Result = $result; Error = $thrown }
}

function Assert-NoUnmeantUnanswered {
    # Fails when the service had no route for a call that the case did not mean: a handler turns the throw of such a call into failed(handler-error) and the case would pass for the wrong
    # reason. Call it from AfterEach.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    $unmeant = @(Get-AsrFakeUnanswered -Service $Case.Service | Where-Object { $Case.Meant -cnotcontains $_ })
    if ($unmeant.Count -gt 0) { throw ('the fake service had no answer for a call that the case did not mean: ' + ($unmeant -join '; ')) }
}

function Add-MatrixItem {
    # An item of the service of a case; the parameters are those of Add-AsrFakeItem. Returns the id of the item.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Case, [string]$Name = 'vm-app-01', [hashtable]$Parameter = @{})

    Add-AsrFakeItem -Service $Case.Service -Name $Name @Parameter
}

function Invoke-MatrixProvider {
    # The real provider script over the case, with the options that the case needs (the vault, nothing else by default) and, for the next run of the twin, the context of that run. Returns
    # {Result, Error}: what the script returned and what it threw.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Case, [hashtable]$Option = @{}, [Parameter(Mandatory)][string]$ProviderPath, [pscustomobject]$Context, [switch]$Preflight)

    $options = @{ vaultId = $Case.Vault }
    foreach ($key in $Option.Keys) { $options[$key] = $Option[$key] }
    $stage = $(if ($PSBoundParameters.ContainsKey('Context')) { $Context } else { $Case.Context })
    $result = $null
    $thrown = $null
    try { $result = $(if ($Preflight) { & $ProviderPath -Context $stage -Options $options -Preflight } else { & $ProviderPath -Context $stage -Options $options }) }
    catch { $thrown = $_ }
    [pscustomobject]@{ Result = $result; Error = $thrown }
}

function Install-MatrixSpy {
    <#
    .SYNOPSIS
        Recording Mocks around the three commands of the provider whose order is fixed: Add-RestoreCleanupRef, Start-AsrTestFailover and Set-RestoreCleanupProof. Each Mock calls the real
        command and records {Name, Entry, Exit, Bound, Result, Error}: Entry and Exit are the number of calls that the service had received when the command was entered and when it left,
        so "before the start POST" is Exit less than or equal to the index of that POST, and "before the first poll" is a number that a job read has not reached.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The service and the log are read by the script blocks that are built from text and closed over them.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    $service = $Case.Service
    $log = $Case.Spy
    $spied = @(
        @{ Name = 'Add-RestoreCleanupRef'; Module = 'RestoreProvider'; Param = 'param($Context, $Kind, $ResourceId, $Proof)' }
        @{ Name = 'Set-RestoreCleanupProof'; Module = 'RestoreProvider'; Param = 'param($Context, $Kind, $ResourceId, $Proof)' }
        @{ Name = 'Start-AsrTestFailover'; Module = 'AsrReplication'; Param = 'param($Context, $ItemId, $NetworkId, $RecoveryPointId, $Kind)' }
    )
    foreach ($spy in $spied) {
        $name = [string]$spy.Name
        $original = (Get-Module -Name $spy.Module).ExportedFunctions[$name]
        if ($null -eq $original) { throw "The module $($spy.Module) is not loaded or does not export $name, so there is nothing to spy on." }
        $text = $spy.Param + @'

        $bound = @{}
        foreach ($key in $PSBoundParameters.Keys) { $bound[$key] = $PSBoundParameters[$key] }
        $entry = [pscustomobject]@{ Name = $name; Entry = $service.State.Calls.Count; Exit = $null; Bound = $bound; Result = $null; Error = $null }
        $log.Add($entry)
        try { $entry.Result = & $original @bound; $entry.Result }
        catch { $entry.Error = $_; throw }
        finally { $entry.Exit = $service.State.Calls.Count }
'@
        $body = [scriptblock]::Create($text).GetNewClosure()
        Mock -CommandName $name -MockWith $body
    }
}

function Get-MatrixSpyCall {
    # The entries that the spies of the command recorded, in order, or all of them.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [string]$Name)

    foreach ($entry in @($Case.Spy)) {
        if ($PSBoundParameters.ContainsKey('Name') -and $entry.Name -cne $Name) { continue }
        $entry
    }
}

function Get-MatrixWriteCall {
    # The calls of the service that are no read: neither a GET nor the Resource Graph POST (a read).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    @(Get-AsrFakeCall -Service $Case.Service | Where-Object { $_.Method -cne 'GET' -and $_.Path -notlike '*/providers/Microsoft.ResourceGraph/*' })
}

function Get-MatrixStartCall {
    # The POSTs that start a test failover (or, with -Migration, a test migration).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [switch]$Migration)

    @(Get-AsrFakeCall -Service $Case.Service -Method POST -PathPattern $(if ($Migration) { '/testMigrate\z' } else { '/testFailover\z' }))
}

function Get-MatrixCleanupCall {
    # The POSTs that start the cleanup of a test failover (or, with -Migration, of a test migration).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [switch]$Migration)

    @(Get-AsrFakeCall -Service $Case.Service -Method POST -PathPattern $(if ($Migration) { '/testMigrateCleanup\z' } else { '/testFailoverCleanup\z' }))
}

function Invoke-MatrixDrillStep {
    # The end-of-drill call of the driver: the real executor over the refs that the provider returned, with the DEFAULT budget (no -BudgetSeconds), in the phase drill.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ref, [pscustomobject]$Context)

    Set-AsrFakePhase -Service $Case.Service -Phase 'drill'
    $stage = $(if ($PSBoundParameters.ContainsKey('Context')) { $Context } else { $Case.Context })
    Invoke-RestoreCleanup -CleanupRefs @($Ref) -Context $stage
}

function New-MatrixNextContext {
    # The context of the next run of the same twin: another run id over the same folder of leases, with no ref of its own.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Case, [string]$RunId = 'dr-20261111-4d5e6f70')

    New-TfContext -ArtifactsDir $Case.Context.ArtifactsDir -RunId $RunId
}

function Get-MatrixC203Problem {
    # What Test-Json finds wrong with a provider result against the restore-provider-result schema (restore-provider-result.schema.json): nothing for a valid result.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$Result)

    $path = Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json'
    $problem = $null
    $null = Test-Json -Json (ConvertTo-Json -InputObject $Result -Depth 30 -Compress) -Schema ([System.IO.File]::ReadAllText($path)) -ErrorVariable problem -ErrorAction SilentlyContinue
    [string[]]@($problem | ForEach-Object { $_.Exception.Message })
}

function Get-MatrixAuditContext {
    # The context of the case for the reads that audit it afterwards (the guard, the leftover assertion): the same run and folder of leases, with no deadline, as the next run or an operator reads.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Case)

    $copy = $Case.Context.PSObject.Copy()
    $copy.DeadlineUtc = $null
    $copy
}

function Get-MatrixExecutorCall {
    # The calls of the cleanup executor that the spy recorded, in order, optionally those of one site.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [string]$Site)

    foreach ($entry in @($Case.Executor)) {
        if ($PSBoundParameters.ContainsKey('Site') -and $entry.Site -cne $Site) { continue }
        $entry
    }
}

function Get-MatrixRefOf {
    # The cleanup ref of an item in a result (or in a list of refs), or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object[]]$Ref, [Parameter(Mandatory)][string]$ItemId)

    foreach ($ref in @($Ref)) { if ($null -ne $ref -and [string]::Equals([string]$ref.resourceId, $ItemId, [System.StringComparison]::OrdinalIgnoreCase)) { return $ref } }
    $null
}

function Get-ItemSummary {
    # The summary that the client reads for a replicated item of the case, as the modules read it.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Case, [Parameter(Mandatory)][string]$ItemId)

    ConvertTo-AsrItemSummary -Item (Get-AsrReplicatedItem -Context $Case.Context -VaultId $Case.Vault -ItemId $ItemId)
}

function Start-TestFailoverOf {
    # A test failover of an item of the case through the real client (into the twin network of the context); returns the name of the job that the item confirmed.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Case, [Parameter(Mandatory)][string]$ItemId, [AllowNull()][object]$Point = $null)

    Start-AsrTestFailover -Context $Case.Context -ItemId $ItemId -NetworkId $Case.Context.Twin.VnetId -RecoveryPointId $Point -Kind 'a2a'
}
