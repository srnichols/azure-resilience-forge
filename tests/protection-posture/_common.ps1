#Requires -Version 7.4

# Shared helpers of the protection-posture tests. Dot-source this file; it is not a module:
#     . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' '_common.ps1')        from a test in tests/unit/protection-posture
# It dot-sources the shared helpers of the core-security tests (Enter-NoAzureGuard and Exit-NoAzureGuard stay unmodified and no second guard is written
# here), defines functions only and changes no environment variable: nothing else runs when it is loaded.
#
#   Get-PostureInterface / Test-PostureInterface
#                             the table of the six internal interfaces of the posture reader (PIF-1 to PIF-6: Get-VaultFacts, Read-PostureBaseline, New-PostureFinding,
#                             Resolve-PostureOverride, Get-ProtectionPosture and Get-PostureGateDecision) and the check of a function against its row.
#   Install-PostureStubs / Uninstall-PostureStubs
#                             minimal stubs of the six interfaces for a test that runs a stage module when the real libraries are not loaded, and their removal.
#   Get-PostureModuleState / Remove-PostureOwnModule
#                             a test file that loads a lib module records the modules before it loads anything and removes only its own in AfterAll.

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')

function Get-PostureParameter {
    <#
    .SYNOPSIS
        One parameter of an interface row: its name, whether it is mandatory, whether it is a switch and its type when the contract pins one.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [switch]$Mandatory,
        [switch]$Switch,
        [string]$Type = ''
    )

    [pscustomobject]@{ Name = $Name; Mandatory = [bool]$Mandatory; Switch = [bool]$Switch; Type = $Type }
}

function Get-PostureInterface {
    <#
    .SYNOPSIS
        The contract of the six internal interfaces that the stage modules consume and the libraries implement: one row for each, in order.

    .DESCRIPTION
        Each row has Id (PIF-n), Name (the function), Parameter (in declaration order: Name, Mandatory, Switch, Type), Return (the members
        of the result, as paths: a dot goes into a member, [] takes the first item of a list), Allowed (the closed set of a member, by path)
        and SampleArgument (the arguments that Test-PostureInterface calls the function with when it is given no sample). A parameter that
        the contract writes without brackets is mandatory (PIF-3: Check, Vault and Baseline); only -Scope of
        PIF-5 has a pinned type. The table is what Test-PostureInterface checks the stubs and the real functions against.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()

    $row = {
        param([string]$Id, [string]$Name, [object[]]$Parameter, [string[]]$Return, [hashtable]$Allowed, [hashtable]$SampleArgument)
        [pscustomobject]@{ Id = $Id; Name = $Name; Parameter = $Parameter; Return = $Return; Allowed = $Allowed; SampleArgument = $SampleArgument }
    }
    $zero = [guid]::Empty.ToString()
    $sampleVault = [pscustomobject]@{ id = 'sample'; name = 'sample'; type = 'Microsoft.RecoveryServices/vaults'; location = 'westus'; subscriptionId = $zero; facts = [pscustomobject]@{}; readErrors = @() }
    $severity = @('critical', 'high', 'medium', 'low', 'info')
    $decision = @('pass', 'warn', 'block')

    & $row 'PIF-1' 'Get-VaultFacts' @(
        (Get-PostureParameter -Name 'Context' -Mandatory)
        (Get-PostureParameter -Name 'Options')
    ) @('vaults', 'coverage', 'vaults[].id', 'vaults[].name', 'vaults[].type', 'vaults[].location', 'vaults[].subscriptionId', 'vaults[].facts', 'vaults[].readErrors') @{} @{ Context = [pscustomobject]@{ RunId = 'sample' } }

    & $row 'PIF-2' 'Read-PostureBaseline' @(
        (Get-PostureParameter -Name 'Path' -Mandatory)
    ) @('id', 'version', 'checks') @{} @{ Path = 'sample.json' }

    & $row 'PIF-3' 'New-PostureFinding' @(
        (Get-PostureParameter -Name 'Check' -Mandatory)
        (Get-PostureParameter -Name 'Vault' -Mandatory)
        (Get-PostureParameter -Name 'Baseline' -Mandatory)
        (Get-PostureParameter -Name 'Preview' -Switch)
        (Get-PostureParameter -Name 'Detail')
    ) @('id', 'severity', 'category', 'title', 'remediation') @{ severity = $severity } @{ Check = 'vault-immutability.state'; Vault = $sampleVault; Baseline = [pscustomobject]@{ id = 'sample'; version = '1.0.0'; checks = @{} } }

    & $row 'PIF-4' 'Resolve-PostureOverride' @(
        (Get-PostureParameter -Name 'Findings' -Mandatory)
        (Get-PostureParameter -Name 'Overrides' -Mandatory)
        (Get-PostureParameter -Name 'NowUtc')
    ) @('findings', 'applied', 'rejected') @{} @{ Findings = @(); Overrides = @() }

    & $row 'PIF-5' 'Get-ProtectionPosture' @(
        (Get-PostureParameter -Name 'Scope' -Mandatory -Type 'System.Management.Automation.PSObject')
        (Get-PostureParameter -Name 'Baseline')
        (Get-PostureParameter -Name 'Context')
        (Get-PostureParameter -Name 'ModuleResults')
        (Get-PostureParameter -Name 'Profile')
    ) @('scope', 'checkedAt', 'baseline', 'baseline.id', 'baseline.version', 'vaults', 'items', 'items.total', 'items.protected', 'items.neverDrilled', 'items.lastDrillAt', 'findings', 'gate', 'gate.decision', 'gate.reasons') @{ 'gate.decision' = $decision } @{ Scope = [pscustomobject]@{ subscriptionId = $zero } }

    & $row 'PIF-6' 'Get-PostureGateDecision' @(
        (Get-PostureParameter -Name 'Results' -Mandatory)
        (Get-PostureParameter -Name 'Profile' -Mandatory)
        (Get-PostureParameter -Name 'Applied')
        (Get-PostureParameter -Name 'NowUtc')
    ) @('decision', 'reasons') @{ decision = $decision } @{ Results = @(); Profile = @() }
}

function Get-PostureStubSource {
    <#
    .SYNOPSIS
        The text of each stub, by function name: a function with the parameters of the contract that returns a minimal valid result.

    .DESCRIPTION
        The stage modules run against these stubs when the real libraries are not loaded, so each stub answers with the shape that the contract pins and
        nothing else: no Azure call, no file, no state. A stub is a script block text, so that Install-PostureStubs can define it and
        Uninstall-PostureStubs can tell it from a function that was defined again later.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $source = [ordered]@{}
    $source['Get-VaultFacts'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{})
$stubSubscription = [guid]::Empty.ToString()
[pscustomobject]@{
    vaults   = @([pscustomobject]@{ id = "/subscriptions/$stubSubscription/resourceGroups/rg-stub/providers/Microsoft.RecoveryServices/vaults/rsv-stub"; name = 'rsv-stub'; type = 'Microsoft.RecoveryServices/vaults'; location = 'westus'; subscriptionId = $stubSubscription; facts = [pscustomobject]@{}; readErrors = @() })
    coverage = [pscustomobject]@{ state = 'complete' }
}
'@
    $source['Read-PostureBaseline'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Path)
[pscustomobject]@{ id = 'forge-protection-baseline'; version = '1.0.0'; checks = @{} }
'@
    $source['New-PostureFinding'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][pscustomobject]$Baseline, [switch]$Preview, [string]$Detail)
$stubSeverity = if ($Preview) { 'medium' } else { 'info' }
[pscustomobject]@{ id = $Check; severity = $stubSeverity; category = 'posture'; title = 'stub finding'; remediation = 'stub remediation' }
'@
    $source['Resolve-PostureOverride'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Overrides, [datetime]$NowUtc)
[pscustomobject]@{ findings = $Findings; applied = @(); rejected = @() }
'@
    $source['Get-ProtectionPosture'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Scope, [string]$Baseline, [pscustomobject]$Context, [pscustomobject[]]$ModuleResults, [object[]]$Profile)
[pscustomobject]@{
    scope     = $Scope
    checkedAt = [datetime]::UtcNow.ToString('yyyy-MM-dd''T''HH:mm:ss''Z''', [System.Globalization.CultureInfo]::InvariantCulture)
    baseline  = [pscustomobject]@{ id = 'forge-protection-baseline'; version = '1.0.0' }
    vaults    = @()
    items     = [pscustomobject]@{ total = $null; protected = $null; neverDrilled = $null; lastDrillAt = $null }
    findings  = @()
    gate      = [pscustomobject]@{ decision = 'warn'; reasons = @('no-module-ran') }
}
'@
    $source['Get-PostureGateDecision'] = @'
[CmdletBinding()]
param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Profile, [object[]]$Applied = @(), [datetime]$NowUtc)
if (@($Results).Count -eq 0) { return [pscustomobject]@{ decision = 'warn'; reasons = @('no-module-ran') } }
[pscustomobject]@{ decision = 'pass'; reasons = @() }
'@
    $source
}

function Install-PostureStubs {
    <#
    .SYNOPSIS
        Defines the stub of each interface that no function of that name implements yet, in the global scope, and returns what it did.

    .DESCRIPTION
        A stage-module script resolves Get-VaultFacts and the others by name and imports the real libraries only when a name is not
        defined, so a stub that is defined here is what the stage modules run against. A function that is already defined (the real one, once the libraries are loaded) is never replaced: it is listed in Skipped. Pass the result to Uninstall-PostureStubs in an AfterAll block, because
        one Pester process runs the whole unit tree and a global function that a file leaves behind is seen by every later file.

    .OUTPUTS
        Installed (the names that were defined), Skipped (the names that were already defined) and Source (the text of every stub, which
        Uninstall-PostureStubs compares with before it removes anything).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $source = Get-PostureStubSource
    $installed = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $source.Keys) {
        if ($null -ne (Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue)) { $skipped.Add($name); continue }
        Set-Item -LiteralPath "Function:\global:$name" -Value ([scriptblock]::Create([string]$source[$name]))
        $installed.Add($name)
    }
    [pscustomobject]@{ Installed = $installed.ToArray(); Skipped = $skipped.ToArray(); Source = $source }
}

function Uninstall-PostureStubs {
    <#
    .SYNOPSIS
        Removes the stubs that Install-PostureStubs defined, and only those.

    .DESCRIPTION
        A function that has the name of a stub but another text was defined again after the install (the real one, or a test's own) and is
        left alone. It is idempotent: a name that is already gone is skipped. The plain path Function:\<name> is used on purpose:
        Function:\global:<name> removes nothing and says nothing.

    .PARAMETER State
        What Install-PostureStubs returned.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    foreach ($name in @($State.Installed)) {
        $command = @(Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue) | Select-Object -First 1
        if ($null -eq $command) { continue }
        if (-not [string]::Equals($command.ScriptBlock.ToString(), [string]$State.Source[$name], [System.StringComparison]::Ordinal)) { continue }
        Remove-Item -LiteralPath "Function:\$name" -Force -ErrorAction SilentlyContinue
        if ($null -ne (Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue)) {
            Write-Warning "The stub $name was not removed; remove it with Remove-Item -LiteralPath 'Function:\$name'."
        }
    }
}

function Get-PostureMemberProbe {
    <#
    .SYNOPSIS
        Reads one member of a result by a path (a dot goes into a member, [] takes the first item of a list); the name is matched ordinally.

    .OUTPUTS
        Found, Value and Reason (missing, not-a-list or no-item when it was not found). A member that holds $null is found.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Path)

    $current = $Value
    foreach ($segment in $Path.Split('.')) {
        $isList = $segment.EndsWith('[]', [System.StringComparison]::Ordinal)
        $name = if ($isList) { $segment.Substring(0, $segment.Length - 2) } else { $segment }
        $found = $false
        $next = $null
        if ($current -is [System.Collections.IDictionary]) {
            foreach ($key in $current.Keys) {
                if ([string]::Equals([string]$key, $name, [System.StringComparison]::Ordinal)) { $found = $true; $next = $current[$key]; break }
            }
        }
        elseif ($null -ne $current -and $current -isnot [string] -and $current -isnot [System.ValueType]) {
            foreach ($property in $current.PSObject.Properties) {
                if ([string]::Equals($property.Name, $name, [System.StringComparison]::Ordinal)) { $found = $true; $next = $property.Value; break }
            }
        }
        if (-not $found) { return [pscustomobject]@{ Found = $false; Value = $null; Reason = 'missing' } }
        $current = $next
        if ($isList) {
            if ($current -is [string] -or $current -is [System.Collections.IDictionary] -or $current -isnot [System.Collections.IEnumerable]) {
                return [pscustomobject]@{ Found = $false; Value = $null; Reason = 'not-a-list' }
            }
            $items = @($current)
            if ($items.Count -eq 0) { return [pscustomobject]@{ Found = $false; Value = $null; Reason = 'no-item' } }
            $current = $items[0]
        }
    }
    [pscustomobject]@{ Found = $true; Value = $current; Reason = '' }
}

function Test-PostureInterface {
    <#
    .SYNOPSIS
        Checks the functions of the interfaces against the contract: parameter names, mandatory flags, switches, the pinned type and the
        members of the result. It runs against the stubs and against the real functions.

    .DESCRIPTION
        For each row it finds the function by name (a missing one is a problem), compares every declared parameter with the contract (a
        parameter that is missing, an extra one, a flipped mandatory flag, a switch that is not a switch, the wrong type of -Scope), then
        takes a result and checks that every member of the row's Return list is there (a nested member through the first item of the list;
        a list with no item cannot be checked, which is a problem, never a pass) and that the members with a closed set hold a value of it.
        The result is the one the function returns for the row's sample arguments, or for the arguments of -Sample, or -Sample's own
        Result, which is how a test hands over what a real function returned over fixtures without a call that would read Azure.
        The verdict is an object and not a list, so that an empty list of problems is never unrolled.

    .PARAMETER Interface
        The rows to check; all six of Get-PostureInterface when it is not given. A test passes a row with another Name to check a probe.

    .PARAMETER Sample
        By interface id: @{ 'PIF-1' = @{ Argument = @{ ... } } } to call the function with those arguments, or @{ Result = <a value> } to
        check that value without calling the function.

    .OUTPUTS
        Passed (bool) and Problem (string[], each starting with the interface id).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [pscustomobject[]]$Interface,
        [hashtable]$Sample = @{}
    )

    $rows = if ($PSBoundParameters.ContainsKey('Interface')) { @($Interface) } else { @(Get-PostureInterface) }
    $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
    $sameName = { param([string]$Left, [string]$Right) [string]::Equals($Left, $Right, [System.StringComparison]::OrdinalIgnoreCase) }
    $problems = [System.Collections.Generic.List[string]]::new()

    foreach ($row in $rows) {
        $command = @(Get-Command -Name $row.Name -CommandType Function -ErrorAction SilentlyContinue) | Select-Object -First 1
        if ($null -eq $command) { $problems.Add(('{0}: the function {1} is not defined.' -f $row.Id, $row.Name)); continue }

        $expectedName = @($row.Parameter | ForEach-Object { $_.Name })
        foreach ($expected in $row.Parameter) {
            $actual = $null
            foreach ($key in $command.Parameters.Keys) { if (& $sameName $key $expected.Name) { $actual = $command.Parameters[$key] } }
            if ($null -eq $actual) { $problems.Add(('{0}: {1} lacks the parameter {2}.' -f $row.Id, $row.Name, $expected.Name)); continue }
            $mandatory = @($actual.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0
            if ($mandatory -ne $expected.Mandatory) {
                $problems.Add(('{0}: the parameter {1} of {2} is {3}, and the contract says it is {4}.' -f $row.Id, $expected.Name, $row.Name, $(if ($mandatory) { 'mandatory' } else { 'optional' }), $(if ($expected.Mandatory) { 'mandatory' } else { 'optional' })))
            }
            if ([bool]$actual.SwitchParameter -ne $expected.Switch) {
                $problems.Add(('{0}: the parameter {1} of {2} {3} a switch, and the contract says it {4}.' -f $row.Id, $expected.Name, $row.Name, $(if ($actual.SwitchParameter) { 'is' } else { 'is not' }), $(if ($expected.Switch) { 'is one' } else { 'is not one' })))
            }
            if ($expected.Type.Length -gt 0 -and -not [string]::Equals($actual.ParameterType.FullName, $expected.Type, [System.StringComparison]::Ordinal)) {
                $problems.Add(('{0}: the parameter {1} of {2} has the type {3}, and the contract pins {4}.' -f $row.Id, $expected.Name, $row.Name, $actual.ParameterType.FullName, $expected.Type))
            }
        }
        foreach ($declared in @($command.Parameters.Keys)) {
            if (@($common | Where-Object { & $sameName $_ $declared }).Count -gt 0) { continue }
            if (@($expectedName | Where-Object { & $sameName $_ $declared }).Count -eq 0) {
                $problems.Add(('{0}: {1} has the parameter {2}, which the contract does not list.' -f $row.Id, $row.Name, $declared))
            }
        }

        $sampleEntry = if ($Sample.ContainsKey($row.Id)) { $Sample[$row.Id] } else { $null }
        $haveResult = $false
        $result = $null
        if ($null -ne $sampleEntry -and $sampleEntry.ContainsKey('Result')) { $result = $sampleEntry['Result']; $haveResult = $true }
        else {
            $arguments = if ($null -ne $sampleEntry -and $sampleEntry.ContainsKey('Argument')) { $sampleEntry['Argument'] } else { $row.SampleArgument }
            $given = if ($null -ne $arguments) { @($arguments.Keys | ForEach-Object { [string]$_ }) } else { @() }
            # A call that leaves out a mandatory parameter makes an interactive host stop and ask for it; the checker says so and does not call.
            $missing = @($command.Parameters.Values | Where-Object {
                    $parameter = $_
                    @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 -and
                    @($given | Where-Object { & $sameName $_ $parameter.Name }).Count -eq 0
                } | ForEach-Object { $_.Name })
            if ($missing.Count -gt 0) { $problems.Add(('{0}: {1} was not called: the mandatory parameter {2} is not in the sample arguments, and a call would ask for it.' -f $row.Id, $row.Name, ($missing -join ', '))) }
            else {
                try { $result = & $row.Name @arguments; $haveResult = $true }
                catch { $problems.Add(('{0}: calling {1} with the sample arguments raised {2}.' -f $row.Id, $row.Name, $_.Exception.GetType().Name)) }
            }
        }
        if (-not $haveResult) { continue }
        if ($null -eq $result) { $problems.Add(('{0}: {1} returned nothing.' -f $row.Id, $row.Name)); continue }
        if ($result -is [System.Array]) { $problems.Add(('{0}: {1} returned more than one object.' -f $row.Id, $row.Name)); continue }

        foreach ($path in $row.Return) {
            $probe = Get-PostureMemberProbe -Value $result -Path $path
            if ($probe.Found) { continue }
            if ($probe.Reason -ceq 'missing') { $problems.Add(('{0}: the result of {1} has no member {2}.' -f $row.Id, $row.Name, $path)) }
            elseif ($probe.Reason -ceq 'no-item') { $problems.Add(('{0}: the result of {1} cannot be checked for {2}: the list has no item.' -f $row.Id, $row.Name, $path)) }
            else { $problems.Add(('{0}: the result of {1} has {2} that is not a list.' -f $row.Id, $row.Name, $path)) }
        }
        foreach ($path in @($row.Allowed.Keys)) {
            $probe = Get-PostureMemberProbe -Value $result -Path $path
            if (-not $probe.Found) { continue }
            $allowed = @($row.Allowed[$path])
            $inSet = $probe.Value -is [string] -and @($allowed | Where-Object { [string]::Equals($_, $probe.Value, [System.StringComparison]::Ordinal) }).Count -gt 0
            if (-not $inSet) { $problems.Add(('{0}: the member {1} of the result of {2} is not one of {3}.' -f $row.Id, $path, $row.Name, ($allowed -join ', '))) }
        }
    }
    [pscustomobject]@{ Passed = ($problems.Count -eq 0); Problem = $problems.ToArray() }
}

function Get-PostureModuleState {
    <#
    .SYNOPSIS
        The lib modules that other files of the same Pester process may hold and that are loaded now (name and path), for
        Remove-PostureOwnModule. A test file takes it in its BeforeAll, before it dot-sources anything that imports a module.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $state = @{}
    foreach ($loaded in @(Get-Module -All -Name ScanEngine.Common, ScanQuery, DrPipeline.Common, ScanJson, ForgeDevEnvironment -ErrorAction SilentlyContinue)) { $state[$loaded.Name] = $loaded.Path }
    $state
}

function Remove-PostureOwnModule {
    <#
    .SYNOPSIS
        Removes the lib modules that a test file loaded itself (the state of Get-PostureModuleState does not hold them) and leaves every other one.
    .DESCRIPTION
        CI runs every file of tests/unit in one Pester process: a lib module that is removed while another module still holds it orphans that module,
        and a later Mock -ModuleName reaches the new copy while the module in use keeps calling the old one. Remove-Module also takes the modules
        that the removed one imported, so a lib that was loaded before the file and is gone now is imported again, plainly, from its path.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$State)

    foreach ($name in 'ScanQuery', 'ScanEngine.Common', 'DrPipeline.Common', 'ScanJson', 'ForgeDevEnvironment') {
        if (-not $State.ContainsKey($name)) { Get-Module -All -Name $name -ErrorAction SilentlyContinue | Remove-Module -Force -ErrorAction SilentlyContinue }
        elseif ($null -eq (Get-Module -All -Name $name -ErrorAction SilentlyContinue)) { Import-Module -Name $State[$name] -ErrorAction Stop }
    }
}
