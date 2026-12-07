#Requires -Version 7.4

# The set-up that the parts of the install tests share. This is NOT a test file (Pester finds *.Tests.ps1 only): each part,
# ConnectInstall.<Part>.Tests.ps1, dot-sources it in a BeforeAll of its own and calls Exit-InstallSupport in its AfterAll. It loads ConnectInstall.psm1 under the
# offline guard, mocks every effect of the module (the seams, each one small function of the module that reaches the machine or Azure) with an answer that a test
# scripts, so that a seam that a test did not script and the module called anyway is recorded and thrown, and keeps the one ordered log of what the module did.
# The plan files that the tests apply are written here from the Shared Contract and not by the code under test; the fixture step-contract.json is the one place that
# says which kind and which venue each step id has.
#
# What a part loads, the exit code it finds, the preference variables and the temp folder variables are put back by Exit-InstallSupport: CI runs every file of
# tests/unit in one Pester process.

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
$script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
$script:ModulePath = Join-Path $script:LibDir 'ConnectInstall.psm1'
$script:KitPath = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' '_common.ps1'
$script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'install'
$script:SchemaDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema'
$script:PlanSchemaPath = Join-Path $script:SchemaDir 'connect-install-plan.schema.json'
$script:ReportSchemaPath = Join-Path $script:SchemaDir 'connect-verification-report.schema.json'
$script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
$exitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
$script:ExitCodeBefore = [pscustomobject]@{ Set = ($null -ne $exitCode); Value = $(if ($null -ne $exitCode) { $exitCode.Value } else { 0 }) }
$script:TempBefore = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
$script:PreferenceBefore = @{ Verbose = $global:VerbosePreference; Debug = $global:DebugPreference; Information = $global:InformationPreference }

. $script:KitPath
$script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
Import-Module $script:ModulePath -ErrorAction Stop
# The two libraries that the module imports for itself are imported here too, so that a test can call Get-ConnectApiVersion and the real Azure door.
Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop

# The kind and venue of each step id come from the public fixture contract rather than from the module: the
# fixture step-contract.json says them once, and the schema tests and the plan tests read the same file.
$script:StepContract = [ordered]@{}
foreach ($row in @(([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'step-contract.json')) | ConvertFrom-Json -AsHashtable -Depth 5)['steps'])) {
    $script:StepContract[$row['id']] = @{ Kind = $row['kind']; RunsOn = $row['runsOn'] }
}

# Every function of the module that reaches the machine or Azure, and that a test therefore replaces.
$script:SeamName = @(
    'Invoke-ConnectNative', 'Get-ConnectSignedInSubscription', 'Get-ConnectInstallerSignature', 'Get-ConnectMarsState', 'Invoke-ConnectMarsRegistration'
    'Invoke-ConnectMarsEncryption', 'Read-ConnectOwnerEntry', 'Test-ConnectOwnerPresent', 'Wait-ConnectPoll', 'Get-ConnectGeneratedPassphrase'
    'Get-ConnectGatewayState', 'Get-ConnectSecretAttribute', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectKeyVaultSecretPut', 'Get-ConnectAgentShow'
    'Get-ConnectAgentCheck', 'Get-ConnectDefenderTier'
)

function Get-Failure {
    param([Parameter(Mandatory)][scriptblock]$Script)
    try { [void](& $Script) }
    catch { return $_ }
    $null
}

# ---- the seams ----

function Reset-InstallState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $script:Log = [System.Collections.Generic.List[string]]::new()
    $script:Call = [System.Collections.Generic.List[object]]::new()
    $script:Answer = @{}
    $script:Unscripted = [System.Collections.Generic.List[string]]::new()
}

# What every mock does: it logs the call, and answers what the test scripted for that seam. A seam that no test scripted is recorded and thrown, so that the
# module can never reach the machine or Azure by a route that a test forgot.
function Invoke-SeamStub {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable]$Bound)
    $script:Log.Add($Name)
    $script:Call.Add([pscustomobject]@{ Seam = $Name; Bound = $Bound })
    if (-not $script:Answer.ContainsKey($Name)) {
        $script:Unscripted.Add($Name)
        throw [System.InvalidOperationException]::new("The seam $Name was called and the test scripted no answer for it.")
    }
    $answer = $script:Answer[$Name]
    if ($answer -is [scriptblock]) { & $answer $Bound } else { $answer }
}

function Set-SeamAnswer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name, [Parameter(Mandatory)][AllowNull()][object]$Answer)
    if ($Name -cnotin $script:SeamName) { throw "unknown seam $Name" }
    $script:Answer[$Name] = $Answer
}

function Register-InstallSeam {
    <#
    .SYNOPSIS
        Mocks every seam of the module (call it from a BeforeAll: a mock that is made once lives for every test of the block, which is much faster than one in each test)
        and the one read of Azure that New-StageContext makes. -Real names the seams that a test wants to run as they are, because it hands them a fake az.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string[]]$Real = @())
    if (@($Real | Where-Object { $_ -cnotin $script:SeamName }).Count -gt 0) { throw 'unknown seam in -Real' }
    if ('Invoke-ConnectNative' -cnotin $Real) { Mock -ModuleName ConnectInstall Invoke-ConnectNative -MockWith { Invoke-SeamStub -Name 'Invoke-ConnectNative' -Bound $PesterBoundParameters } }
    if ('Get-ConnectSignedInSubscription' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectSignedInSubscription -MockWith { Invoke-SeamStub -Name 'Get-ConnectSignedInSubscription' -Bound $PesterBoundParameters } }
    if ('Get-ConnectInstallerSignature' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectInstallerSignature -MockWith { Invoke-SeamStub -Name 'Get-ConnectInstallerSignature' -Bound $PesterBoundParameters } }
    if ('Get-ConnectMarsState' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectMarsState -MockWith { Invoke-SeamStub -Name 'Get-ConnectMarsState' -Bound $PesterBoundParameters } }
    if ('Invoke-ConnectMarsRegistration' -cnotin $Real) { Mock -ModuleName ConnectInstall Invoke-ConnectMarsRegistration -MockWith { Invoke-SeamStub -Name 'Invoke-ConnectMarsRegistration' -Bound $PesterBoundParameters } }
    if ('Invoke-ConnectMarsEncryption' -cnotin $Real) { Mock -ModuleName ConnectInstall Invoke-ConnectMarsEncryption -MockWith { Invoke-SeamStub -Name 'Invoke-ConnectMarsEncryption' -Bound $PesterBoundParameters } }
    if ('Read-ConnectOwnerEntry' -cnotin $Real) { Mock -ModuleName ConnectInstall Read-ConnectOwnerEntry -MockWith { Invoke-SeamStub -Name 'Read-ConnectOwnerEntry' -Bound $PesterBoundParameters } }
    if ('Test-ConnectOwnerPresent' -cnotin $Real) { Mock -ModuleName ConnectInstall Test-ConnectOwnerPresent -MockWith { Invoke-SeamStub -Name 'Test-ConnectOwnerPresent' -Bound $PesterBoundParameters } }
    if ('Wait-ConnectPoll' -cnotin $Real) { Mock -ModuleName ConnectInstall Wait-ConnectPoll -MockWith { Invoke-SeamStub -Name 'Wait-ConnectPoll' -Bound $PesterBoundParameters } }
    if ('Get-ConnectGeneratedPassphrase' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectGeneratedPassphrase -MockWith { Invoke-SeamStub -Name 'Get-ConnectGeneratedPassphrase' -Bound $PesterBoundParameters } }
    if ('Get-ConnectGatewayState' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectGatewayState -MockWith { Invoke-SeamStub -Name 'Get-ConnectGatewayState' -Bound $PesterBoundParameters } }
    if ('Get-ConnectSecretAttribute' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectSecretAttribute -MockWith { Invoke-SeamStub -Name 'Get-ConnectSecretAttribute' -Bound $PesterBoundParameters } }
    if ('Get-ConnectKeyVaultSecretText' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectKeyVaultSecretText -MockWith { Invoke-SeamStub -Name 'Get-ConnectKeyVaultSecretText' -Bound $PesterBoundParameters } }
    if ('Invoke-ConnectKeyVaultSecretPut' -cnotin $Real) { Mock -ModuleName ConnectInstall Invoke-ConnectKeyVaultSecretPut -MockWith { Invoke-SeamStub -Name 'Invoke-ConnectKeyVaultSecretPut' -Bound $PesterBoundParameters } }
    if ('Get-ConnectAgentShow' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectAgentShow -MockWith { Invoke-SeamStub -Name 'Get-ConnectAgentShow' -Bound $PesterBoundParameters } }
    if ('Get-ConnectAgentCheck' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectAgentCheck -MockWith { Invoke-SeamStub -Name 'Get-ConnectAgentCheck' -Bound $PesterBoundParameters } }
    if ('Get-ConnectDefenderTier' -cnotin $Real) { Mock -ModuleName ConnectInstall Get-ConnectDefenderTier -MockWith { Invoke-SeamStub -Name 'Get-ConnectDefenderTier' -Bound $PesterBoundParameters } }
    # The context of the Azure calls is built by the real New-StageContext; its one read of Azure is replaced.
    Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { $script:Log.Add('Resolve-TwinContext'); [pscustomobject]@{ VnetId = $null } }
}

function Reset-InstallRest {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][pscustomobject]$Mock)
    $Mock.Calls.Clear()
    $Mock.Routes.Clear()
    $Mock.Unmatched.Clear()
    if ($null -ne $Mock.PSObject.Properties['OnCall']) { $Mock.OnCall = $null }
}

function New-InstallRest {
    <#
    .SYNOPSIS
        The fake az of the kit (New-ConnectMock), with a hook: OnCall runs after each call that a route answered, so that a test can change the routes (a PUT after which the
        next GET answers differently). The real Invoke-ScanAzRest runs over it, so the address, the body and the refusals of the real door are exercised.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $state = [pscustomobject]@{
        Calls     = [System.Collections.Generic.List[object]]::new()
        Routes    = [System.Collections.Generic.List[hashtable]]::new()
        Unmatched = [System.Collections.Generic.List[string]]::new()
        OnCall    = $null
    }
    $handler = ${function:Invoke-ConnectMockAz}
    Mock az -ModuleName ScanEngine.Common -MockWith ({ $answer = & $handler $state @($args | ForEach-Object { "$_" }); if ($null -ne $state.OnCall) { & $state.OnCall $state }; $answer }.GetNewClosure())
    $state
}

function Add-InstallRoute {
    <#
    .SYNOPSIS
        Adds a route to a fake az, first when -First is given (so that it answers before the routes that are there), with the keys that Add-ConnectMockRoute stores.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [string]$Method = 'GET',
        [Parameter(Mandatory)][string]$PathPattern,
        [object]$Body = $null,
        [int]$Status = 0,
        [string]$Code = '',
        [switch]$First
    )
    $route = @{ Method = $Method; PathPattern = $PathPattern; BodyPattern = ''; Kind = $(if ($Status -gt 0) { 'status' } else { 'body' }); Body = $Body; Json = $null; Status = $Status; Code = $Code }
    if ($First) { $Mock.Routes.Insert(0, $route) } else { $Mock.Routes.Add($route) }
}

# The answers that a native-command seam gives: a missing tool, an exit code, some output lines.
function New-NativeResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([int]$ExitCode = 0, [string[]]$Output = @(), [switch]$Missing)
    [pscustomobject]@{ Missing = [bool]$Missing; ExitCode = $(if ($Missing) { -1 } else { $ExitCode }); Output = [string[]]$Output }
}

function Get-SeamCall {
    param([Parameter(Mandatory)][string]$Name)
    @($script:Call | Where-Object { $_.Seam -ceq $Name })
}

# ---- plan files, from the contract ----

function Get-InstallOption {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([hashtable]$Overwrite = @{}, [string[]]$Remove = @(), [string]$InstallerPath = (Join-Path $TestDrive 'MARSAgentInstaller.exe'))
    $option = @{
        authMethod           = 'device-code'
        subscriptionId       = [guid]::NewGuid().ToString()
        tenantId             = [guid]::NewGuid().ToString()
        resourceGroup        = 'rg-synthetic'
        location             = 'westus'
        gatewayName          = 'gw-synthetic'
        machineName          = 'host-synthetic'
        keyVaultName         = 'kv-synthetic'
        credentialSecretName = 'vault-credential'
        encryptionSecretName = 'mars-passphrase'
        installerPath        = $InstallerPath
        installerSigner      = 'CN=Synthetic Signer'
    }
    foreach ($key in $Overwrite.Keys) { $option[$key] = $Overwrite[$key] }
    foreach ($key in $Remove) { $option.Remove($key) }
    $option
}

function New-PlanFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param(
        [Parameter(Mandatory)][string[]]$Step,
        [AllowNull()][hashtable]$Option = $null,
        [hashtable]$Status = @{},
        [hashtable]$Venue = @{},
        [string]$PlanId = 'plan-20260101-0001'
    )
    $steps = foreach ($id in $Step) {
        $contract = $script:StepContract[$id]
        [ordered]@{
            id           = $id
            kind         = $contract.Kind
            runsOn       = $(if ($Venue.ContainsKey($id)) { $Venue[$id] } else { $contract.RunsOn })
            precondition = "pre $id"
            status       = $(if ($Status.ContainsKey($id)) { $Status[$id] } else { 'planned' })
            whatIf       = "do $id"
        }
    }
    $document = [ordered]@{ schemaVersion = '1.0.0'; planId = $PlanId; tier = 'A' }
    if ($null -ne $Option) { $document['options'] = $Option }
    $document['steps'] = @($steps)
    $directory = Join-Path $TestDrive ('plan-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory
    $path = Join-Path $directory 'plan.json'
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $document -Depth 10), [System.Text.UTF8Encoding]::new($false))
    $path
}

function Get-PlanHashOf {
    param([Parameter(Mandatory)][string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function New-InstallerFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $path = Join-Path $TestDrive 'MARSAgentInstaller.exe'
    if (-not (Test-Path -LiteralPath $path)) { [System.IO.File]::WriteAllBytes($path, [byte[]](1, 2, 3)) }
    $path
}

# ---- the world that a run finds ----

function New-GatewayState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([bool]$Exists = $true, [string]$Provisioning = '')
    [pscustomobject]@{ Exists = $Exists; Provisioning = $Provisioning; Id = $script:GatewayId }
}

# The states that the gateway shows, one for each read; the last one repeats.
function Set-GatewayState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory)][object[]]$State)
    $script:GatewayQueue = [System.Collections.Generic.Queue[object]]::new($State)
    $script:GatewayLast = $null
    Set-SeamAnswer 'Get-ConnectGatewayState' {
        if ($script:GatewayQueue.Count -gt 0) { $script:GatewayLast = $script:GatewayQueue.Dequeue() }
        $script:GatewayLast
    }
}

function New-World {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $script:Sub = [guid]::NewGuid().ToString()
    $script:Option = Get-InstallOption
    $script:GatewayId = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.HybridCompute/gateways/{2}' -f $script:Sub, $script:Option.resourceGroup, $script:Option.gatewayName
    Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
}

function Get-MarsState {
    param([object]$Supported = $true, [object]$Installed = $true, [object]$Registered = $true, [object]$EncryptionDone = $true, [object]$PolicyPresent = $true)
    [pscustomobject]@{ Supported = $Supported; Installed = $Installed; Registered = $Registered; EncryptionDone = $EncryptionDone; PolicyPresent = $PolicyPresent }
}

# A refusal or a failure of Azure in the real shape: the real Azure door runs over the fake az and raises ScanAzRestFailed with this status and service code.
function Invoke-RestFailure {
    param([Parameter(Mandatory)][int]$Status, [Parameter(Mandatory)][string]$Code)
    Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'restfailure-probe' -Status $Status -Code $Code -First
    Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/restfailure-probe?api-version=2020-01-01'
}

# ---- one run, and everything that it said ----

function Invoke-InstallCapture {
    <#
    .SYNOPSIS
        Runs a script block with every stream merged and returns { Result, Failure, Text }: the objects that the block wrote to the success stream, the terminating
        error if it threw, and the text of every record of every stream (the error, warning, verbose, debug and information streams, and the success objects as JSON).
    #>
    param([Parameter(Mandatory)][scriptblock]$Script)
    $global:VerbosePreference = 'Continue'
    $global:DebugPreference = 'Continue'
    $global:InformationPreference = 'Continue'
    $merged = @()
    $failure = $null
    try { $merged = @(& $Script *>&1) }
    catch { $failure = $_ }
    finally {
        $global:VerbosePreference = $script:PreferenceBefore.Verbose
        $global:DebugPreference = $script:PreferenceBefore.Debug
        $global:InformationPreference = $script:PreferenceBefore.Information
    }
    $result = [System.Collections.Generic.List[object]]::new()
    $text = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $merged) {
        if ($item -is [System.Management.Automation.ErrorRecord]) { $text.Add(($item | Out-String)); $text.Add([string]$item.Exception.Message) }
        elseif ($item -is [System.Management.Automation.WarningRecord] -or $item -is [System.Management.Automation.VerboseRecord] -or $item -is [System.Management.Automation.DebugRecord]) { $text.Add([string]$item.Message) }
        elseif ($item -is [System.Management.Automation.InformationRecord]) { $text.Add([string]$item.MessageData) }
        else { $result.Add($item); $text.Add((ConvertTo-Json -InputObject $item -Depth 8 -Compress)) }
    }
    if ($null -ne $failure) { $text.Add(($failure | Out-String)); $text.Add([string]$failure.Exception.Message) }
    [pscustomobject]@{ Result = $result.ToArray(); Failure = $failure; Text = [string[]]$text.ToArray() }
}

function Get-InstallRow {
    param([Parameter(Mandatory)][object]$Answer, [Parameter(Mandatory)][string]$Id)
    @($Answer.steps | Where-Object { $_.id -ceq $Id })[0]
}

function Invoke-Apply {
    <#
    .SYNOPSIS
        Applies a plan file with its own hash, without a prompt, and captures what the run said (see Invoke-InstallCapture).
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$RunsOn = 'all')
    $arguments = @{ PlanPath = $Path; ApprovedPlanSha256 = (Get-PlanHashOf -Path $Path); RunsOn = $RunsOn; Confirm = $false }
    Invoke-InstallCapture { Invoke-ConnectInstall @arguments }
}

function Get-RunAnswer {
    <#
    .SYNOPSIS
        The one answer of a captured run, or a failure that names the error when the run threw.
    #>
    param([Parameter(Mandatory)][object]$Run)
    if ($null -ne $Run.Failure) { throw "the run threw $($Run.Failure.FullyQualifiedErrorId): $($Run.Failure.Exception.Message)" }
    @($Run.Result)[0]
}

# ---- the folder that temporary files go to ----

function Enter-InstallTemp {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $directory = Join-Path $TestDrive ('tmp-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory
    $env:TMP = $directory
    $env:TEMP = $directory
    $env:TMPDIR = $directory
    $directory
}

function Exit-InstallTemp {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:TempBefore[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        else { Set-Item -LiteralPath "Env:$name" -Value $script:TempBefore[$name] }
    }
}

function ConvertTo-SecureTestText {
    [OutputType([System.Security.SecureString])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $secure = [System.Security.SecureString]::new()
    foreach ($character in $Text.ToCharArray()) { $secure.AppendChar($character) }
    $secure.MakeReadOnly()
    $secure
}

function ConvertFrom-SecureTestText {
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Security.SecureString]$Secure)
    $pointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

# A disposed secure string throws when a method reads it (its Length is cached and does not), and PowerShell may wrap the exception: the cause is looked at.
function Test-SecureStringDisposed {
    param([Parameter(Mandatory)][System.Security.SecureString]$Secure)
    try { [void]$Secure.IsReadOnly(); $false }
    catch { $_.Exception.GetBaseException() -is [System.ObjectDisposedException] }
}

function Get-LiveFile {
    param([Parameter(Mandatory)][string]$Directory)
    @(Get-ChildItem -LiteralPath $Directory -Recurse -File -Force)
}

function Exit-InstallSupport {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $global:VerbosePreference = $script:PreferenceBefore.Verbose
    $global:DebugPreference = $script:PreferenceBefore.Debug
    $global:InformationPreference = $script:PreferenceBefore.Information
    Exit-InstallTemp
    $global:LASTEXITCODE = $script:ExitCodeBefore.Value
    if (-not $script:ExitCodeBefore.Set) { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
    if ($null -ne $script:NoAzure) { Exit-NoAzureGuard -Saved $script:NoAzure }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -Root $script:RepoRoot
}
