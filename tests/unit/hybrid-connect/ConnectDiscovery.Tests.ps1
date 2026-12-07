#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect discovery engine and report schema (read-only). This file pins the public contract and data shapes:
#   - connect-discovery-report.schema.json: ConnectDiscoveryReport 2.0, closed at every depth (so a partner member such as partnerDetected is refused wherever it
#     stands), enums for every state, nulls for what a half could not read, the rules of a check and of the coverage, and the secret shapes that a text refuses;
#   - ConnectDiscovery.psm1: Invoke-ConnectHostProbe (every host tool behind one function; a probe that throws becomes a check unavailable(engine-error)),
#     Invoke-ConnectAzureProbe (one machine; only GET and Resource Graph; a provider that is not registered is a finding and never an error),
#     Merge-ConnectDiscoveryReport, the standalone entry, the bounded read of a host report, and the findings of a report;
#   - the read-only proof: the Azure calls of a whole probe are GET and Resource Graph only (a mock that records every call), and the host calls are the read
#     verbs of one list plus azcmagent show and azcmagent check (a scan of the syntax tree fails on anything else);
#   - Get-ForgeHostDiscovery.ps1 and the stage module connect-discovery with its descriptor.
# Nothing here reaches Azure or a host tool: az is a stand-in that records every call (in the scope of ScanEngine.Common, where the real Invoke-ScanAzRest calls
# it), and every host function of the module is mocked. Every item-level fixture is synthetic (the dev subscription holds none of the hybrid items), and every
# secret-shaped sample is built at run time from pieces, because the secret scan reads every commit.

BeforeDiscovery {
    $script:GoodReportFile = @(
        @{ File = 'synthetic-report-host-only.json'; Why = 'the host-only case: a host with no Azure sign-in' }
        @{ File = 'synthetic-report-both-complete.json'; Why = 'both halves, no check unavailable' }
        @{ File = 'synthetic-report-azure-only.json'; Why = 'no host half: a host of nulls' }
        @{ File = 'synthetic-report-linux-bare.json'; Why = 'a Linux host with no agent and a probe that could not answer' }
    )
    $script:BadReportFile = @(
        @{ File = 'synthetic-bad-no-schema-version.json'; Why = 'no schemaVersion' }
        @{ File = 'synthetic-bad-partner-key.json'; Why = 'a partner key (the v1 key partnerDetected)' }
    )
    $script:TopLevelMember = @('schemaVersion', 'generatedAt', 'host', 'arc', 'connectivity', 'backup', 'defender', 'sources', 'limits', 'coverage') | ForEach-Object { @{ Member = $_ } }
    $script:ClosedObject = @(
        @{ Place = 'the top level'; Pointer = '' }
        @{ Place = 'host'; Pointer = 'host' }
        @{ Place = 'arc'; Pointer = 'arc' }
        @{ Place = 'connectivity'; Pointer = 'connectivity' }
        @{ Place = 'a check'; Pointer = 'connectivity.checks.0' }
        @{ Place = 'backup'; Pointer = 'backup' }
        @{ Place = 'mars'; Pointer = 'backup.mars' }
        @{ Place = 'mabs'; Pointer = 'backup.mabs' }
        @{ Place = 'defender'; Pointer = 'defender' }
        @{ Place = 'a source'; Pointer = 'sources.0' }
        @{ Place = 'a limit'; Pointer = 'limits.0' }
        @{ Place = 'coverage'; Pointer = 'coverage' }
    )
    $script:PartnerKey = @('partnerDetected', 'partners', 'Litware', 'partner') | ForEach-Object { @{ Key = $_ } }
    $script:WrongValue = @(
        @{ Case = 'schemaVersion 1.0.0 (the v1 report)'; Pointer = 'schemaVersion'; Bad = '1.0.0' }
        @{ Case = 'schemaVersion 2.0'; Pointer = 'schemaVersion'; Bad = '2.0' }
        @{ Case = 'schemaVersion with a trailing space'; Pointer = 'schemaVersion'; Bad = '2.0.0 ' }
        @{ Case = 'schemaVersion 2.0.1'; Pointer = 'schemaVersion'; Bad = '2.0.1' }
        @{ Case = 'generatedAt with an offset'; Pointer = 'generatedAt'; Bad = '2026-11-10T09:00:00+00:00' }
        @{ Case = 'generatedAt with no zone'; Pointer = 'generatedAt'; Bad = '2026-11-10T09:00:00' }
        @{ Case = 'generatedAt that is a date only'; Pointer = 'generatedAt'; Bad = '2026-11-10' }
        @{ Case = 'generatedAt with a trailing line feed'; Pointer = 'generatedAt'; Bad = "2026-11-10T09:00:00Z`n" }
        @{ Case = 'generatedAt with eight fraction digits'; Pointer = 'generatedAt'; Bad = '2026-11-10T09:00:00.12345678Z' }
        @{ Case = 'generatedAt with a dot and no digit'; Pointer = 'generatedAt'; Bad = '2026-11-10T09:00:00.Z' }
        @{ Case = 'generatedAt that is empty'; Pointer = 'generatedAt'; Bad = '' }
        @{ Case = 'host.os with a capital'; Pointer = 'host.os'; Bad = 'Windows' }
        @{ Case = 'host.os that is another system'; Pointer = 'host.os'; Bad = 'freebsd' }
        @{ Case = 'host.hypervisor that is not in the set'; Pointer = 'host.hypervisor'; Bad = 'kvm' }
        @{ Case = 'host.architecture with a capital'; Pointer = 'host.architecture'; Bad = 'X64' }
        @{ Case = 'host.architecture with a trailing line feed'; Pointer = 'host.architecture'; Bad = "x64`n" }
        @{ Case = 'host.isServerCore as text'; Pointer = 'host.isServerCore'; Bad = 'false' }
        @{ Case = 'arc.state with a capital'; Pointer = 'arc.state'; Bad = 'Connected' }
        @{ Case = 'arc.state that is not in the set'; Pointer = 'arc.state'; Bad = 'expired' }
        @{ Case = 'arc.resourceId that is no resource id'; Pointer = 'arc.resourceId'; Bad = 'host-example' }
        @{ Case = 'arc.resourceId with a trailing line feed'; Pointer = 'arc.resourceId'; Bad = "/subscriptions/s/resourceGroups/g/providers/Microsoft.HybridCompute/machines/m`n" }
        @{ Case = 'arc.gatewayId that is no resource id'; Pointer = 'arc.gatewayId'; Bad = 'gateway-example' }
        @{ Case = 'mars.installed as text'; Pointer = 'backup.mars.installed'; Bad = 'true' }
        @{ Case = 'mars.registered as a number'; Pointer = 'backup.mars.registered'; Bad = 1 }
        @{ Case = 'mars.vaultId that is no resource id'; Pointer = 'backup.mars.vaultId'; Bad = 'vault-example' }
        @{ Case = 'mars.lastBackupAt with an offset'; Pointer = 'backup.mars.lastBackupAt'; Bad = '2026-11-09T02:00:00+01:00' }
        @{ Case = 'mabs.installed as text'; Pointer = 'backup.mabs.installed'; Bad = 'yes' }
        @{ Case = 'defender.state with a capital'; Pointer = 'defender.state'; Bad = 'Enabled' }
        @{ Case = 'defender.state that is not in the set'; Pointer = 'defender.state'; Bad = 'on' }
        @{ Case = 'defender.state that is null (it has the word unknown)'; Pointer = 'defender.state'; Bad = $null }
        @{ Case = 'a check state with a capital'; Pointer = 'connectivity.checks.0.state'; Bad = 'Pass' }
        @{ Case = 'a check state that is not in the set'; Pointer = 'connectivity.checks.0.state'; Bad = 'passed' }
        @{ Case = 'a check reason that is null (it is a string, the empty string when none)'; Pointer = 'connectivity.checks.0.reason'; Bad = $null }
        @{ Case = 'a check id with a capital'; Pointer = 'connectivity.checks.0.id'; Bad = 'Endpoint-management' }
        @{ Case = 'a check id with a space'; Pointer = 'connectivity.checks.0.id'; Bad = 'endpoint management' }
        @{ Case = 'a check id with a trailing line feed'; Pointer = 'connectivity.checks.0.id'; Bad = "endpoint-management`n" }
        @{ Case = 'a check id that is empty'; Pointer = 'connectivity.checks.0.id'; Bad = '' }
        @{ Case = 'a check id of 101 characters'; Pointer = 'connectivity.checks.0.id'; Bad = ('a' * 101) }
        @{ Case = 'a source kind that is not in the set'; Pointer = 'sources.0.kind'; Bad = 'nas' }
        @{ Case = 'a source protocol that is not in the set'; Pointer = 'sources.1.protocol'; Bad = 'smb4' }
        @{ Case = 'a source file system that is not in the set'; Pointer = 'sources.0.fileSystem'; Bad = 'exfat' }
        @{ Case = 'a source name that is empty'; Pointer = 'sources.0.name'; Bad = '' }
        @{ Case = 'a limit id that is not in the set'; Pointer = 'limits.0.id'; Bad = 'arc-sql-vaulted' }
        @{ Case = 'coverage.state with a capital'; Pointer = 'coverage.state'; Bad = 'Partial' }
        @{ Case = 'coverage.state that is not in the set'; Pointer = 'coverage.state'; Bad = 'incomplete' }
        @{ Case = 'coverage.scope that is not in the set'; Pointer = 'coverage.scope'; Bad = 'everywhere' }
        @{ Case = 'coverage.reason that is a number'; Pointer = 'coverage.reason'; Bad = 5 }
        @{ Case = 'coverage.reason with a capital and a space'; Pointer = 'coverage.reason'; Bad = 'Customer Config' }
    )
    $script:NullMember = @(
        'host.os', 'host.osVersion', 'host.architecture', 'host.role', 'host.hypervisor', 'host.isServerCore',
        'arc.state', 'arc.agentVersion', 'arc.gatewayId', 'arc.resourceId',
        'backup.mars.installed', 'backup.mars.version', 'backup.mars.registered', 'backup.mars.vaultId', 'backup.mars.lastBackupAt',
        'backup.mabs.installed', 'backup.mabs.version'
    ) | ForEach-Object { @{ Pointer = $_ } }
    $script:SecretPlace = @(
        'host.osVersion', 'host.role', 'arc.agentVersion', 'backup.mars.version', 'backup.mabs.version', 'connectivity.checks.3.reason', 'sources.0.name'
    ) | ForEach-Object { @{ Pointer = $_ } }
    $script:SecretKind = @('jwt', 'sas', 'account-key', 'private-key', 'base64-200') | ForEach-Object { @{ Kind = $_ } }
    $script:CompleteCase = @(
        @{ Case = 'complete with a reason'; Reason = 'customer-config'; Scope = 'both' }
        @{ Case = 'complete for the host alone'; Reason = $null; Scope = 'host' }
        @{ Case = 'complete for the Azure half alone'; Reason = $null; Scope = 'azure' }
    )
    $script:ScopeValue = @('host', 'azure', 'both') | ForEach-Object { @{ Scope = $_ } }
    $script:StateWithoutReason = @('partial', 'skipped', 'unavailable', 'not-applicable') | ForEach-Object { @{ State = $_ } }
}

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'connect-discovery-report.schema.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'discovery' 'synthetic'
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')

    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'ConnectDiscovery.psm1'
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:HostScript = Join-Path $script:RepoRoot 'src' 'scripts' 'Get-ForgeHostDiscovery.ps1'

    # What the file loads and the exit code that it finds are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ExitCodeBefore = Get-ExitCodeState
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop
    $script:MachineId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example'
    $script:NilSubscription = [guid]::Empty.ToString()
    $script:SecondSubscription = [guid]::Empty.ToString().Substring(0, 35) + '1'
    $script:Context = [pscustomobject]@{ RunId = 'connect-test'; SubscriptionId = $script:SecondSubscription; DeadlineUtc = [datetime]::UtcNow.AddMinutes(30) }

    function Get-FixtureText {
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))
    }

    # A parsed copy that keeps every text a text (a JSON date would become a [datetime] through ConvertFrom-Json), edited by a script block and written back.
    function Edit-Json {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][scriptblock]$Edit)
        $rootNode = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
        & $Edit $rootNode
        $rootNode.ToJsonString()
    }

    # The same, for a list of changes: pointer to value, and a null value writes a JSON null.
    function Edit-JsonMany {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][hashtable]$Change)
        $rootNode = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
        foreach ($pointer in $Change.Keys) { Set-JsonMember -Root $rootNode -Pointer $pointer -Value $Change[$pointer] }
        $rootNode.ToJsonString()
    }

    # The report of the both-complete fixture with a different number of checks and of sources.
    function New-SizedReport {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][int]$CheckCount, [Parameter(Mandatory)][int]$SourceCount)
        $rootNode = [System.Text.Json.Nodes.JsonNode]::Parse((Get-FixtureText -Name 'synthetic-report-both-complete.json'))
        $list = $rootNode['connectivity']['checks'].AsArray()
        $list.Clear()
        for ($index = 0; $index -lt $CheckCount; $index++) { $list.Add([System.Text.Json.Nodes.JsonNode]::Parse('{"id":"endpoint-a","state":"pass","reason":""}')) }
        $items = $rootNode['sources'].AsArray()
        $items.Clear()
        for ($index = 0; $index -lt $SourceCount; $index++) { $items.Add([System.Text.Json.Nodes.JsonNode]::Parse('{"kind":"windows-volume","name":"D:"}')) }
        $rootNode.ToJsonString()
    }

    # A JsonObject or JsonArray is enumerable: it goes back through the pipeline whole only behind a comma, and the caller reads it with a plain assignment.
    function Get-JsonNode {
        param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Root, [Parameter(Mandatory)][AllowEmptyString()][string]$Pointer)
        $node = $Root
        if ($Pointer.Length -gt 0) {
            foreach ($segment in $Pointer.Split('.')) {
                if ($segment -match '^[0-9]+$') { $node = $node[[int]$segment] } else { $node = $node[$segment] }
            }
        }
        , $node
    }

    function Set-JsonMember {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Root, [Parameter(Mandatory)][string]$Pointer, [AllowNull()][object]$Value)
        $segments = @($Pointer.Split('.'))
        $parent = Get-JsonNode -Root $Root -Pointer (($segments | Select-Object -SkipLast 1) -join '.')
        $last = $segments[-1]
        $json = if ($null -eq $Value) { $null } else { [System.Text.Json.Nodes.JsonValue]::Create($Value) }
        if ($last -match '^[0-9]+$') { $parent[[int]$last] = $json } else { $parent[$last] = $json }
    }

    function Remove-JsonMember {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Root, [Parameter(Mandatory)][string]$Pointer)
        $segments = @($Pointer.Split('.'))
        $parent = Get-JsonNode -Root $Root -Pointer (($segments | Select-Object -SkipLast 1) -join '.')
        [void]$parent.AsObject().Remove($segments[-1])
    }

    function Test-ReportSchema {
        param([Parameter(Mandatory)][string]$Json)
        [bool](Test-Json -Json $Json -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }

    function New-SecretSample {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Kind)
        if ($Kind -ceq 'base64-200') {
            $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
            return -join (0..199 | ForEach-Object { $alphabet[$_ % 64] })
        }
        New-ConnectCanary -Kind $Kind
    }

    # The unique run of hex digits of a canary: a report that holds it has copied a secret.
    function Get-CanaryRun {
        param([Parameter(Mandatory)][string]$Canary)
        [regex]::Match($Canary, '[0-9a-f]{20,}').Value
    }

    function Get-CheckById {
        param([Parameter(Mandatory)][object]$Half, [Parameter(Mandatory)][string]$Id)
        @($Half.connectivity.checks | Where-Object { [string]::Equals($_.id, $Id, [System.StringComparison]::Ordinal) })
    }

    function ConvertTo-CheckText {
        param([Parameter(Mandatory)][object]$Half)
        (@($Half.connectivity.checks | ForEach-Object { '{0}:{1}:{2}' -f $_.id, $_.state, $_.reason }) -join '|')
    }

    function New-OsFact {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Override = @{})
        $fact = [ordered]@{ Os = 'windows'; OsVersion = '10.0.20348'; Architecture = 'X64'; ProductType = 3; InstallationType = 'Server'; Manufacturer = 'VMware, Inc.'; Model = 'VMware7,1' }
        foreach ($key in $Override.Keys) { $fact[$key] = $Override[$key] }
        [pscustomobject]$fact
    }

    # The answers of one whole Azure probe of the synthetic machine, from the synthetic fixtures. -Change replaces what a route answers: the key names the route and the value
    # holds Body, Json or Status with Code.
    function Get-AzureRoute {
        param([hashtable]$Change = @{})
        $route = [ordered]@{}
        foreach ($namespace in @('HybridCompute', 'RecoveryServices', 'Security', 'AzureStackHCI', 'SCVMM', 'AzureArcData', 'Network')) {
            $route["provider-$namespace"] = @{ Method = 'GET'; PathPattern = "/providers/Microsoft\.$namespace\?api-version="; Body = @{ namespace = "Microsoft.$namespace"; registrationState = 'Registered' } }
        }
        $route['machine'] = @{ Method = 'GET'; PathPattern = 'machines/host-example\?api-version='; Json = (Get-FixtureText -Name 'synthetic-arm-machine-connected.json') }
        $route['extensions'] = @{ Method = 'GET'; PathPattern = 'machines/host-example/extensions\?api-version='; Json = (Get-FixtureText -Name 'synthetic-arm-extensions-mde.json') }
        $route['pricings'] = @{ Method = 'GET'; PathPattern = '/providers/Microsoft\.Security/pricings\?api-version='; Body = @{ value = @(@{ name = 'VirtualMachines'; properties = @{ pricingTier = 'Standard' } }, @{ name = 'Containers'; properties = @{ pricingTier = 'Free' } }) } }
        $graph = '/providers/Microsoft\.ResourceGraph/resources'
        $route['vault'] = @{ Method = 'POST'; PathPattern = $graph; BodyPattern = 'recoveryservicesresources'; Json = (Get-FixtureText -Name 'synthetic-graph-vault-items.json') }
        $route['scvmm'] = @{ Method = 'POST'; PathPattern = $graph; BodyPattern = 'vmmservers'; Json = (Get-FixtureText -Name 'synthetic-graph-scvmm-arcsql.json') }
        $route['azurelocal'] = @{ Method = 'POST'; PathPattern = $graph; BodyPattern = 'azurestackhci'; Json = (Get-FixtureText -Name 'synthetic-graph-azure-local.json') }
        $route['expressroute'] = @{ Method = 'POST'; PathPattern = $graph; BodyPattern = 'expressroutecircuits'; Json = (Get-FixtureText -Name 'synthetic-graph-expressroute.json') }
        $route['vpn'] = @{ Method = 'POST'; PathPattern = $graph; BodyPattern = 'network/connections'; Json = (Get-FixtureText -Name 'synthetic-graph-vpn.json') }
        foreach ($key in $Change.Keys) {
            $entry = $route[$key]
            if (@('Body', 'Json', 'Status') | Where-Object { $Change[$key].ContainsKey($_) }) {
                foreach ($member in @('Body', 'Json', 'Status', 'Code')) { [void]$entry.Remove($member) }
            }
            foreach ($member in $Change[$key].Keys) { $entry[$member] = $Change[$key][$member] }
        }
        @($route.Values)
    }

    # A folder with an azcmagent that prints a synthetic fixture for show and another for check, whatever else it is asked (a stand-in for the agent of a host).
    function New-AgentFixtureStub {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Show, [Parameter(Mandatory)][string]$Check)
        [void][System.IO.Directory]::CreateDirectory($Directory)
        $showFile = Join-Path $Directory 'show.json'
        $checkFile = Join-Path $Directory 'check.json'
        [System.IO.File]::WriteAllText($showFile, (Get-FixtureText -Name $Show))
        [System.IO.File]::WriteAllText($checkFile, (Get-FixtureText -Name $Check))
        if ($IsWindows) {
            $lines = @('@echo off', ('if "%1"=="show" (type "{0}") else (type "{1}")' -f $showFile, $checkFile), 'exit /b 0')
            [System.IO.File]::WriteAllText((Join-Path $Directory 'azcmagent.cmd'), (($lines -join "`r`n") + "`r`n"))
        }
        else {
            $lines = @('#!/bin/sh', ("if [ `"`$1`" = `"show`" ]; then cat '{0}'; else cat '{1}'; fi" -f $showFile, $checkFile), 'exit 0')
            $path = Join-Path $Directory 'azcmagent'
            [System.IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"))
            [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        }
        $Directory
    }

    # Runs a script in a child PowerShell and returns { ExitCode, Output } (standard output and error together). -ExtraPath goes first on PATH,
    # and -WithoutAgent takes every folder that holds an azcmagent off PATH. The output of a live run holds values, so a test asserts on it and never prints it.
    function Invoke-ChildScript {
        param([Parameter(Mandatory)][string]$ScriptPath, [string[]]$Argument = @(), [string]$ExtraPath, [switch]$WithoutAgent)
        $savedPath = $env:PATH
        try {
            if ($WithoutAgent) {
                $kept = @($env:PATH -split [System.IO.Path]::PathSeparator | Where-Object { $_ -and -not (Test-Path -Path (Join-Path $_ 'azcmagent*')) })
                $env:PATH = $kept -join [System.IO.Path]::PathSeparator
            }
            if ($ExtraPath) { $env:PATH = $ExtraPath + [System.IO.Path]::PathSeparator + $env:PATH }
            $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $ScriptPath @Argument 2>&1
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (@($output | ForEach-Object { [string]$_ }) -join "`n") }
        }
        finally {
            $env:PATH = $savedPath
        }
    }

    # The six host seams of the module, each answering from $script:Seam (New-HostSeam) or throwing when its name is in Seam.Throw. Call it from a BeforeAll or a BeforeEach.
    function Register-HostSeamMock {
        Mock -ModuleName ConnectDiscovery Get-ConnectOsFact { if ($script:Seam.Throw -contains 'os') { throw $script:Seam.Message }; $script:Seam.Os }
        Mock -ModuleName ConnectDiscovery Invoke-ConnectAzcmagent {
            if ($script:Seam.Throw -contains "azcmagent-$Command") { throw $script:Seam.Message }
            if ([string]::Equals($Command, 'show', [System.StringComparison]::Ordinal)) { $script:Seam.Show } else { $script:Seam.Check }
        }
        Mock -ModuleName ConnectDiscovery Get-ConnectMarsFact { if ($script:Seam.Throw -contains 'mars') { throw $script:Seam.Message }; $script:Seam.Mars }
        Mock -ModuleName ConnectDiscovery Get-ConnectMabsFact { if ($script:Seam.Throw -contains 'mabs') { throw $script:Seam.Message }; $script:Seam.Mabs }
        Mock -ModuleName ConnectDiscovery Get-ConnectDefenderFact { if ($script:Seam.Throw -contains 'defender') { throw $script:Seam.Message }; $script:Seam.Defender }
        Mock -ModuleName ConnectDiscovery Get-ConnectSourceFact { if ($script:Seam.Throw -contains 'sources') { throw $script:Seam.Message }; $script:Seam.Source }
    }

    # A half that is written by hand, with the members that a merge reads; -Override replaces whole members and -Omit leaves members out (an Azure half has no host and no sources).
    function New-TestHalf {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Half = 'host', [string]$State = 'read', [string]$Reason = '', [hashtable]$Override = @{}, [string[]]$Omit = @())
        $built = [ordered]@{
            half         = $Half
            state        = $State
            reason       = $Reason
            host         = [ordered]@{ os = 'windows'; osVersion = '10.0.20348'; architecture = 'x64'; role = 'server'; hypervisor = 'vmware'; isServerCore = $false }
            arc          = [ordered]@{ state = 'connected'; agentVersion = '1.68.0.0'; gatewayId = $null; resourceId = $script:MachineId }
            connectivity = [ordered]@{ checks = @([pscustomobject]@{ id = 'endpoint-a-example'; state = 'pass'; reason = '' }) }
            backup       = [ordered]@{ mars = [ordered]@{ installed = $true; version = '2.0.9249.0'; registered = $true; vaultId = $null; lastBackupAt = '2026-11-09T02:00:00Z' }; mabs = [ordered]@{ installed = $null; version = $null } }
            defender     = [ordered]@{ state = 'enabled' }
            sources      = @([ordered]@{ kind = 'windows-volume'; name = 'D:'; fileSystem = 'ntfs' })
            limits       = @()
        }
        foreach ($key in $Override.Keys) { $built[$key] = $Override[$key] }
        foreach ($key in $Omit) { $built.Remove($key) }
        [pscustomobject]$built
    }

    function New-TestCheck {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$State, [string]$Reason = '')
        [pscustomobject]@{ id = $Id; state = $State; reason = $Reason }
    }

    # 'id:state:reason|id:state:reason' as check rows, for a table; read the result with a plain assignment.
    function ConvertFrom-CheckText {
        param([AllowEmptyString()][string]$Text)
        if ($Text.Length -eq 0) { return , @() }
        , @($Text.Split('|') | ForEach-Object { $part = $_.Split(':', 3); New-TestCheck -Id $part[0] -State $part[1] -Reason $part[2] })
    }

    # A valid host report in a file of the test drive, edited by a script block when one is given; returns the path.
    function New-HostReportFile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Name, [string]$Fixture = 'synthetic-report-host-only.json', [scriptblock]$Edit)
        $text = Get-FixtureText -Name $Fixture
        if ($null -ne $Edit) { $text = Edit-Json -Text $text -Edit $Edit }
        $path = Join-Path $TestDrive $Name
        [System.IO.File]::WriteAllText($path, $text)
        $path
    }

    # The answers of the synthetic machine for a standalone run: the twin read of New-StageContext, then every read of the Azure probe.
    function Get-StandaloneRoute {
        param([hashtable]$Change = @{})
        @(@{ Method = 'GET'; PathPattern = 'Microsoft\.Network/virtualNetworks'; Body = @{ value = @() } }) + @(Get-AzureRoute -Change $Change)
    }

    # What every host seam answers by default: a Windows server on VMware, a connected agent, one blocked endpoint, MARS installed, no MABS server, Defender running.
    function New-HostSeam {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        @{
            Throw    = @()
            Message  = 'a failure text that no report may repeat'
            Os       = New-OsFact
            Show     = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = (Get-FixtureText -Name 'synthetic-azcmagent-show-connected.json') }
            Check    = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = (Get-FixtureText -Name 'synthetic-azcmagent-check-direct.json') }
            Mars     = [pscustomobject]@{ ServiceFound = $true; AgentVersion = '2.0.9249.0'; Registered = $true; LastBackupUtc = [datetime]::SpecifyKind([datetime]'2026-11-09T02:00:00', [System.DateTimeKind]::Utc) }
            Mabs     = [pscustomobject]@{ ServerServiceFound = $false; AgentVersion = $null }
            Defender = [pscustomobject]@{ Found = $true; Running = $true }
            Source   = [pscustomobject]@{ Volumes = @([pscustomobject]@{ Name = 'D:'; FileSystem = 'ReFS' }); SmbShares = @([pscustomobject]@{ Name = 'Synthetic-Share' }); NfsShares = @(); Smb = [pscustomobject]@{ Smb1 = $false; Smb2 = $true } }
        }
    }
}

Describe 'connect-discovery-report.schema.json' {

    It 'declares the public schema $id from the path of the file' {
        $schema = $script:SchemaText | ConvertFrom-Json
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $script:SchemaPath).Replace('\', '/')
        $schema.'$id' | Should -BeExactly "https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/$relative"
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/connect-discovery-report.schema.json'
    }

    It 'is JSON Schema 2020-12 and closed at the top level' {
        $schema = $script:SchemaText | ConvertFrom-Json
        $schema.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $schema.additionalProperties | Should -BeFalse
        (@($schema.required) -join ',') | Should -BeExactly 'schemaVersion,generatedAt,host,arc,connectivity,backup,defender,sources,limits,coverage'
    }

    It 'holds the public vocabulary as closed sets, no value more and none less: <Place>' -ForEach @(
        @{ Place = 'host.os'; Def = 'host'; Member = 'os'; Expected = 'windows,linux,macos'; Nullable = $true }
        @{ Place = 'host.hypervisor'; Def = 'host'; Member = 'hypervisor'; Expected = 'hyper-v,vmware,none,unknown'; Nullable = $true }
        @{ Place = 'arc.state'; Def = 'arc'; Member = 'state'; Expected = 'connected,disconnected,absent'; Nullable = $true }
        @{ Place = 'the state of a check'; Def = 'check'; Member = 'state'; Expected = 'pass,fail,unavailable,not-applicable'; Nullable = $false }
        @{ Place = 'defender.state'; Def = 'defender'; Member = 'state'; Expected = 'enabled,not-enabled,unknown'; Nullable = $false }
        @{ Place = 'the kind of a source'; Def = 'source'; Member = 'kind'; Expected = 'smb-share,nfs-export,windows-volume,s3-bucket,unknown'; Nullable = $false }
        @{ Place = 'the protocol of a source'; Def = 'source'; Member = 'protocol'; Expected = 'smb1,smb2,smb3,nfs3,nfs4'; Nullable = $false }
        @{ Place = 'the file system of a source'; Def = 'source'; Member = 'fileSystem'; Expected = 'ntfs,refs,fat,other'; Nullable = $false }
        @{ Place = 'the id of a limit'; Def = 'limit'; Member = 'id'; Expected = 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route'; Nullable = $false }
        @{ Place = 'coverage.state'; Def = 'coverage'; Member = 'state'; Expected = 'complete,partial,skipped,unavailable,not-applicable'; Nullable = $false }
        @{ Place = 'coverage.scope'; Def = 'coverage'; Member = 'scope'; Expected = 'host,azure,both'; Nullable = $false }
    ) {
        $schema = $script:SchemaText | ConvertFrom-Json -AsHashtable -Depth 30
        $enum = @($schema['$defs'][$Def]['properties'][$Member]['enum'])
        [string[]]$values = @($enum | Where-Object { $null -ne $_ })
        [System.Array]::Sort($values, [System.StringComparer]::Ordinal)
        [string[]]$wanted = @($Expected -split ',')
        [System.Array]::Sort($wanted, [System.StringComparer]::Ordinal)
        ($values -join ',') | Should -BeExactly ($wanted -join ',')
        (@($enum | Where-Object { $null -eq $_ }).Count -gt 0) | Should -Be $Nullable
    }

    It 'refuses the empty object, so that a schema that cannot be read is not mistaken for one that accepts everything' {
        Test-ReportSchema -Json '{}' | Should -BeFalse
    }

    It 'accepts <File> (<Why>)' -ForEach $script:GoodReportFile {
        Test-ReportSchema -Json (Get-FixtureText -Name $File) | Should -BeTrue
    }

    It 'refuses <File> (<Why>)' -ForEach $script:BadReportFile {
        Test-ReportSchema -Json (Get-FixtureText -Name $File) | Should -BeFalse
    }

    It 'refuses a report with no <Member>' -ForEach $script:TopLevelMember {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Remove-JsonMember -Root $root -Pointer $Member }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'refuses an unknown member in <Place>, a partner member <Key> included' -ForEach @(foreach ($place in $script:ClosedObject) { foreach ($key in @('partnerDetected', 'partners', 'note')) { @{ Place = $place.Place; Pointer = $place.Pointer; Key = $key } } }) {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit {
            param($root)
            $target = Get-JsonNode -Root $root -Pointer $Pointer
            $target.AsObject().Add($Key, [System.Text.Json.Nodes.JsonValue]::Create($false))
        }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'refuses <Case>' -ForEach $script:WrongValue {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer $Pointer -Value $Bad }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'accepts null for <Pointer>: what a half could not read is null and never a guess' -ForEach $script:NullMember {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer $Pointer -Value $null }
        Test-ReportSchema -Json $json | Should -BeTrue
    }

    It 'refuses <Secret> in <Pointer>' -ForEach @(foreach ($place in $script:SecretPlace) { foreach ($kind in $script:SecretKind) { @{ Pointer = $place.Pointer; Secret = $kind.Kind } } }) {
        $sample = New-SecretSample -Kind $Secret
        $sample.Length | Should -BeLessOrEqual 200 -Because 'the sample must be refused for its shape and not for the length of the text'
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer $Pointer -Value $sample }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'keeps the limits of the secret shapes: a base64 run of 199 characters, a signature of 19 characters and a JWT-shaped text with a payload of 4 characters are text' -ForEach @(
        @{ Case = 'base64 of 199 characters'; Sample = ('A' * 199) }
        @{ Case = 'a signature of 19 characters'; Sample = ('sig=' + ('a' * 19)) }
        @{ Case = 'two parts of a JWT with a payload of 4 characters'; Sample = 'eyJabcdef.abcd.xxxxxxxx' }
        @{ Case = 'the word PRIVATE alone'; Sample = 'PRIVATE' }
        @{ Case = 'text of exactly 200 characters'; Sample = ('a b ' * 50) }
    ) {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer 'host.role' -Value $Sample }
        Test-ReportSchema -Json $json | Should -BeTrue
    }

    It 'refuses a secret shape in the last segment of <Pointer>: a JWT-shaped name and a run of 200 letters and digits' -ForEach @(
        @{ Pointer = 'arc.resourceId' }
        @{ Pointer = 'arc.gatewayId' }
        @{ Pointer = 'backup.mars.vaultId' }
    ) {
        $prefix = '/subscriptions/s/resourceGroups/g/providers/Microsoft.HybridCompute/machines/'
        $jwt = New-SecretSample -Kind 'jwt'
        foreach ($segment in @($jwt, ('a1B2' * 50))) {
            $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer $Pointer -Value ($prefix + $segment) }
            Test-ReportSchema -Json $json | Should -BeFalse
        }
        $plain = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer $Pointer -Value ($prefix + ('a1B2' * 49)) }
        Test-ReportSchema -Json $plain | Should -BeTrue -Because 'a run of 196 letters and digits is a name, not a secret'
    }

    It 'refuses a text of 201 characters' {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer 'host.role' -Value ('a b ' * 50 + 'c') }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'refuses a resource id of 601 characters and accepts one of 600' {
        $prefix = '/subscriptions/s/resourceGroups/g/providers/Microsoft.HybridCompute/machines/'
        $filler = 'ab-' * 300
        $ok = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer 'arc.resourceId' -Value ($prefix + $filler.Substring(0, 600 - $prefix.Length)) }
        $long = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer 'arc.resourceId' -Value ($prefix + $filler.Substring(0, 601 - $prefix.Length)) }
        Test-ReportSchema -Json $ok | Should -BeTrue
        Test-ReportSchema -Json $long | Should -BeFalse
    }

    It 'accepts a check with an empty reason in every state but unavailable, and requires a token reason when the state is unavailable' {
        $check = { param([string]$StateText, [string]$ReasonText) Edit-JsonMany -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Change @{ 'connectivity.checks.0.state' = $StateText; 'connectivity.checks.0.reason' = $ReasonText } }
        foreach ($state in @('pass', 'fail', 'not-applicable')) { Test-ReportSchema -Json (& $check $state '') | Should -BeTrue -Because "a check in the state $state may have an empty reason" }
        Test-ReportSchema -Json (& $check 'fail' 'one endpoint is blocked: a sentence is allowed') | Should -BeTrue
        Test-ReportSchema -Json (& $check 'unavailable' 'engine-error') | Should -BeTrue
        Test-ReportSchema -Json (& $check 'unavailable' '') | Should -BeFalse
        Test-ReportSchema -Json (& $check 'unavailable' 'Engine Error') | Should -BeFalse
        Test-ReportSchema -Json (& $check 'unavailable' "engine-error`n") | Should -BeFalse
    }

    It 'refuses <Case>: complete means both halves and no reason' -ForEach $script:CompleteCase {
        $json = Edit-JsonMany -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Change @{ 'coverage.reason' = $Reason; 'coverage.scope' = $Scope }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'refuses a coverage state of <State> with no reason, and accepts it with a token reason in every scope' -ForEach $script:StateWithoutReason {
        $make = { param($ReasonText, $ScopeText) Edit-JsonMany -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Change @{ 'coverage.state' = $State; 'coverage.reason' = $ReasonText; 'coverage.scope' = $ScopeText } }
        Test-ReportSchema -Json (& $make $null 'both') | Should -BeFalse
        foreach ($scopeName in @('host', 'azure', 'both')) { Test-ReportSchema -Json (& $make 'customer-config' $scopeName) | Should -BeTrue -Because "scope $scopeName" }
    }

    It 'refuses a list of limits that repeats an id' {
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer 'limits.1.id' -Value 'arc-sql-not-vaulted' }
        Test-ReportSchema -Json $json | Should -BeFalse
    }

    It 'refuses 201 checks and 501 sources, and accepts 200 and 500' {
        Test-ReportSchema -Json (New-SizedReport -CheckCount 200 -SourceCount 500) | Should -BeTrue
        Test-ReportSchema -Json (New-SizedReport -CheckCount 201 -SourceCount 500) | Should -BeFalse
        Test-ReportSchema -Json (New-SizedReport -CheckCount 200 -SourceCount 501) | Should -BeFalse
    }

    It 'refuses a connectivity member that is not a list, and a sources member that is an object' {
        $notList = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) $root['connectivity']['checks'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"id":"endpoint-a"}') }
        $object = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) $root['sources'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"kind":"smb-share","name":"x"}') }
        Test-ReportSchema -Json $notList | Should -BeFalse
        Test-ReportSchema -Json $object | Should -BeFalse
    }
}

Describe 'ConnectDiscovery.psm1 as a module' {

    It 'exports the eight functions of the engine and nothing else' {
        $module = Get-Module -Name ConnectDiscovery
        @($module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('Get-ConnectDiscoveryFinding', 'Invoke-ConnectAzureProbe', 'Invoke-ConnectDiscovery', 'Invoke-ConnectHostProbe', 'Merge-ConnectDiscoveryReport', 'Read-ConnectHostReport', 'Test-ConnectDiscoveryReport', 'Test-ConnectMachineResourceId')
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'has the parameters of <Function> that its callers pass: <Parameters> (mandatory: <Mandatory>)' -ForEach @(
        @{ Function = 'Invoke-ConnectHostProbe'; Parameters = ''; Mandatory = '' }
        @{ Function = 'Invoke-ConnectAzureProbe'; Parameters = 'Context,MachineResourceId'; Mandatory = 'Context' }
        @{ Function = 'Merge-ConnectDiscoveryReport'; Parameters = 'AzureHalf,GeneratedAt,HostHalf'; Mandatory = '' }
        @{ Function = 'Invoke-ConnectDiscovery'; Parameters = 'MachineResourceId,SkipAzureSide'; Mandatory = '' }
        @{ Function = 'Read-ConnectHostReport'; Parameters = 'Path'; Mandatory = 'Path' }
        @{ Function = 'Test-ConnectDiscoveryReport'; Parameters = 'Report'; Mandatory = 'Report' }
        @{ Function = 'Get-ConnectDiscoveryFinding'; Parameters = 'Report'; Mandatory = 'Report' }
        @{ Function = 'Test-ConnectMachineResourceId'; Parameters = 'Value'; Mandatory = '' }
    ) {
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $command = Get-Command -Name $Function -Module ConnectDiscovery
        (@($command.Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object) -join ',') | Should -BeExactly $Parameters
        $required = @($command.Parameters.Values | Where-Object { $_.Name -notin $common -and @($_.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 } | ForEach-Object { $_.Name } | Sort-Object)
        ($required -join ',') | Should -BeExactly $Mandatory
    }

    It 'holds the patterns of the schema for a resource id, a token and an architecture, so that what the module writes is what the schema reads' {
        $schema = $script:SchemaText | ConvertFrom-Json
        $module = Get-Module -Name ConnectDiscovery
        (& $module { $script:ResourceIdPattern }) | Should -BeExactly $schema.'$defs'.resourceId.pattern
        (& $module { $script:TokenRegex.ToString() }) | Should -BeExactly $schema.'$defs'.token.pattern
        (& $module { $script:ArchitectureRegex.ToString() }) | Should -BeExactly $schema.'$defs'.host.properties.architecture.anyOf[1].pattern
    }

    Context 'the call set that makes it read-only' {

        BeforeAll {
            $script:Tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
            $script:CommandName = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
            $script:DefinedName = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        }

        It 'calls no command that is not on the list of read verbs, the readers of Azure and the helpers of the group' {
            $allowed = @(
                'ConvertFrom-Json', 'ConvertTo-Json', 'ForEach-Object', 'Select-Object', 'Where-Object', 'Join-Path', 'Set-StrictMode', 'Export-ModuleMember', 'Import-Module',
                'Get-CimInstance', 'Get-Command', 'Get-Content', 'Get-Item', 'Get-ItemProperty', 'Get-Service', 'Get-Volume', 'Get-SmbShare', 'Get-SmbServerConfiguration', 'Get-NfsShare', 'Get-OBPolicy', 'Get-OBJob', 'Test-Path', 'Test-Json',
                'Invoke-ScanAzRest', 'Invoke-ScanAzGraph', 'Get-ConnectApiVersion', 'ConvertTo-ConnectBoundedText', 'New-ConnectCheck', 'Test-ConnectSecretFree', 'New-StageContext'
            )
            $unexpected = @($script:CommandName | Where-Object { $_ -notin $script:DefinedName -and $_ -cnotin $allowed } | Sort-Object -Unique)
            $unexpected | Should -Be @() -Because 'a command that is not on the list could change the host or Azure'
        }

        It 'starts no process and calls no az: the only program it runs is the agent, through one call operator' {
            @($script:CommandName | Where-Object { $_ -imatch '^(az|az\.cmd|Start-Process|Invoke-Expression|Invoke-Command|Invoke-RestMethod|Invoke-WebRequest|iex|icm)$' }).Count | Should -Be 0
            $operators = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $null -eq $node.GetCommandName() }, $true) | ForEach-Object { $_.Extent.Text })
            $operators.Count | Should -Be 2
            @($operators | Where-Object { $_ -like '& $tool.Source @arguments*' }).Count | Should -Be 1
            @($operators | Where-Object { $_ -ceq '& $Script' }).Count | Should -Be 1
        }

        It 'passes Invoke-ScanAzRest nothing but -Context and -Uri (the verb stays GET, and no body, header or query file goes out) and Invoke-ScanAzGraph nothing but -Context, -SubscriptionId and -Query' -ForEach @(
            @{ Reader = 'Invoke-ScanAzRest'; Names = 'Context,Uri' }
            @{ Reader = 'Invoke-ScanAzGraph'; Names = 'Context,Query,SubscriptionId' }
        ) {
            $calls = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq $Reader }, $true))
            $calls.Count | Should -BeGreaterThan 0
            foreach ($call in $calls) {
                $used = @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName } | Sort-Object)
                ($used -join ',') | Should -BeExactly $Names
            }
        }

        It 'writes nothing, deletes nothing and defines no class' {
            $writers = @('Write-Host', 'Write-Output', 'Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Warning', 'Write-Error', 'Out-Host', 'Out-File', 'Out-String', 'Set-Content', 'Add-Content', 'Tee-Object', 'Start-Transcript', 'New-Item', 'Copy-Item', 'Move-Item', 'Rename-Item', 'Remove-Item', 'Set-Item', 'Set-ItemProperty', 'New-ItemProperty')
            @($script:CommandName | Where-Object { $_ -in $writers }).Count | Should -Be 0
            @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeDefinitionAst] }, $true)).Count | Should -Be 0
        }

        It 'imports its libraries plainly, with no -Force and no -Global' {
            $imports = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true))
            $imports.Count | Should -BeGreaterThan 0
            foreach ($import in $imports) {
                $names = @($import.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
                @($names | Where-Object { $_ -imatch '^(Force|Global)$' }).Count | Should -Be 0
            }
        }

        It 'holds no empty catch block, no GUID that is not the all-zero GUID and no partner or vendor name' {
            $tree = $script:Tree
            $empty = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true))
            $empty.Count | Should -Be 0
            $guids = @([regex]::Matches($script:ModuleText, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value } | Where-Object { $_ -ne '00000000-0000-0000-0000-000000000000' })
            $guids | Should -Be @()
            $script:ModuleText | Should -Not -Match '(?i)Litware|Tailspin|Proseware|Wingtip|Fabrikam|partnerDetected'
        }
    }
}

Describe 'Invoke-ConnectHostProbe' {

    BeforeAll {
        Register-HostSeamMock
    }

    BeforeEach {
        $script:Seam = New-HostSeam
    }

    It 'reads a Windows server on VMware with a connected agent into the half of the host' {
        $half = Invoke-ConnectHostProbe
        $half.half | Should -BeExactly 'host'
        $half.state | Should -BeExactly 'read'
        $half.reason | Should -BeExactly ''
        $half.host.os | Should -BeExactly 'windows'
        $half.host.osVersion | Should -BeExactly '10.0.20348'
        $half.host.architecture | Should -BeExactly 'x64'
        $half.host.role | Should -BeExactly 'server'
        $half.host.hypervisor | Should -BeExactly 'vmware'
        $half.host.isServerCore | Should -BeFalse
        $half.arc.state | Should -BeExactly 'connected'
        $half.arc.agentVersion | Should -BeExactly '1.68.0.0'
        $half.arc.gatewayId | Should -BeNull
        $half.arc.resourceId | Should -BeExactly $script:MachineId
        $half.backup.mars.installed | Should -BeTrue
        $half.backup.mars.version | Should -BeExactly '2.0.9249.0'
        $half.backup.mars.registered | Should -BeTrue
        $half.backup.mars.vaultId | Should -BeNull
        $half.backup.mars.lastBackupAt | Should -BeExactly '2026-11-09T02:00:00Z'
        $half.backup.mabs.installed | Should -BeNull
        $half.backup.mabs.version | Should -BeNull
        $half.defender.state | Should -BeExactly 'enabled'
        @($half.limits).Count | Should -Be 0
    }

    It 'lists the checks in the order of the probes: the endpoints, the gateway set, then what could not be read' {
        $half = Invoke-ConnectHostProbe
        ConvertTo-CheckText -Half $half | Should -BeExactly 'endpoint-management-azure-com:pass:|endpoint-gbl-his-arc-azure-com:pass:|endpoint-login-microsoftonline-com:fail:unreachable|endpoint-gateway-set:not-applicable:no-gateway|probe-mabs:not-applicable:none-found'
    }

    It 'lists the sources that the host can ingest from: its volumes, then its SMB shares, then its NFS exports' {
        $script:Seam.Source = [pscustomobject]@{ Volumes = @([pscustomobject]@{ Name = 'D:'; FileSystem = 'NTFS' }); SmbShares = @([pscustomobject]@{ Name = 'Synthetic-Share' }); NfsShares = @([pscustomobject]@{ Name = 'export-example' }); Smb = $null }
        $half = Invoke-ConnectHostProbe
        $half.sources.Count | Should -Be 3
        ($half.sources | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.kind, $_.name, $_.Contains('fileSystem'), $_.Contains('protocol') }) | Should -Be @('windows-volume|D:|True|False', 'smb-share|Synthetic-Share|False|False', 'nfs-export|export-example|False|False')
        $half.sources[0].fileSystem | Should -BeExactly 'ntfs'
    }

    It 'asks the agent for show once and for check once, and for nothing else' {
        [void](Invoke-ConnectHostProbe)
        Should -Invoke -CommandName Invoke-ConnectAzcmagent -ModuleName ConnectDiscovery -Times 1 -Exactly -ParameterFilter { $Command -ceq 'show' }
        Should -Invoke -CommandName Invoke-ConnectAzcmagent -ModuleName ConnectDiscovery -Times 1 -Exactly -ParameterFilter { $Command -ceq 'check' }
        Should -Invoke -CommandName Invoke-ConnectAzcmagent -ModuleName ConnectDiscovery -Times 2 -Exactly
    }

    It 'reads a host with no agent as arc.state absent and never runs the connectivity check' {
        $script:Seam.Show = [pscustomobject]@{ Found = $false; ExitCode = $null; Text = '' }
        $half = Invoke-ConnectHostProbe
        $half.arc.state | Should -BeExactly 'absent'
        $half.arc.agentVersion | Should -BeNull
        $half.arc.resourceId | Should -BeNull
        @($half.connectivity.checks | Where-Object { $_.id -like 'endpoint-*' }).Count | Should -Be 0
        Should -Invoke -CommandName Invoke-ConnectAzcmagent -ModuleName ConnectDiscovery -Times 0 -Exactly -ParameterFilter { $Command -ceq 'check' }
    }

    It 'reads the status <Status> of azcmagent show as <State>' -ForEach @(
        @{ Status = 'Connected'; State = 'connected' }
        @{ Status = 'connected'; State = 'connected' }
        @{ Status = ' Connected '; State = 'connected' }
        @{ Status = 'Disconnected'; State = 'disconnected' }
        @{ Status = 'Expired'; State = 'disconnected' }
        @{ Status = 'a word that no document names'; State = 'disconnected' }
    ) {
        $script:Seam.Show = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = (@{ status = $Status } | ConvertTo-Json -Compress) }
        $half = Invoke-ConnectHostProbe
        $half.arc.state | Should -BeExactly $State
        $half.arc.agentVersion | Should -BeNull -Because 'a member that azcmagent show did not print is unknown'
        $half.arc.resourceId | Should -BeNull
    }

    It 'reads the Learn sample that holds a status and a heartbeat only: the state, and nulls for the rest' {
        $script:Seam.Show = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = (Get-FixtureText -Name 'synthetic-azcmagent-show-status-only.json') }
        $half = Invoke-ConnectHostProbe
        $half.arc.state | Should -BeExactly 'disconnected'
        $half.arc.agentVersion | Should -BeNull
        $half.arc.gatewayId | Should -BeNull
        $half.arc.resourceId | Should -BeNull
    }

    It 'turns <Case> into the check probe-arc unavailable(engine-error) and an arc.state that is null, never a guess' -ForEach @(
        @{ Case = 'an empty answer'; Answer = '' }
        @{ Case = 'a blank answer'; Answer = '   ' }
        @{ Case = 'text that is not JSON'; Answer = 'not json' }
        @{ Case = 'a JSON list'; Answer = '[]' }
        @{ Case = 'a JSON string'; Answer = '"text"' }
        @{ Case = 'a JSON object with no status'; Answer = '{}' }
        @{ Case = 'a status that is a number'; Answer = '{"status":5}' }
        @{ Case = 'a status that is blank'; Answer = '{"status":"  "}' }
        @{ Case = 'a status that is null'; Answer = '{"status":null}' }
    ) {
        $script:Seam.Show = [pscustomobject]@{ Found = $true; ExitCode = 1; Text = $Answer }
        $half = Invoke-ConnectHostProbe
        $half.arc.state | Should -BeNull
        $arcCheck = @(Get-CheckById -Half $half -Id 'probe-arc')
        $arcCheck.Count | Should -Be 1
        $arcCheck[0].state | Should -BeExactly 'unavailable'
        $arcCheck[0].reason | Should -BeExactly 'engine-error'
    }

    It 'keeps a resource id that azcmagent printed only when it has the shape that the schema allows, and reads no other value of it' -ForEach @(
        @{ Printed = '"host-example"'; Expected = $null }
        @{ Printed = '"/subscriptions/s/resourceGroups/g/providers/Microsoft.HybridCompute/machines/host-example"'; Expected = '/subscriptions/s/resourceGroups/g/providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Printed = '5'; Expected = $null }
        @{ Printed = 'null'; Expected = $null }
    ) {
        $script:Seam.Show = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = ('{"status":"Connected","resourceId":' + $Printed + '}') }
        $half = Invoke-ConnectHostProbe
        $half.arc.resourceId | Should -BeExactly $Expected
    }

    It 'reads the connectivity check <Case> as <Expected>' -ForEach @(
        @{ Case = 'of a direct connection with one blocked endpoint'; Fixture = 'synthetic-azcmagent-check-direct.json'; Expected = 'endpoint-management-azure-com:pass:|endpoint-gbl-his-arc-azure-com:pass:|endpoint-login-microsoftonline-com:fail:unreachable|endpoint-gateway-set:not-applicable:no-gateway|probe-mabs:not-applicable:none-found' }
        @{ Case = 'through a gateway'; Fixture = 'synthetic-azcmagent-check-gateway.json'; Expected = 'endpoint-management-azure-com:pass:|endpoint-gbl-his-arc-azure-com:pass:|endpoint-login-microsoftonline-com:pass:|endpoint-gateway-set:pass:|probe-mabs:not-applicable:none-found' }
    ) {
        $script:Seam.Check = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = (Get-FixtureText -Name $Fixture) }
        ConvertTo-CheckText -Half (Invoke-ConnectHostProbe) | Should -BeExactly $Expected
    }

    It 'reads the check text <Text> as <Expected>' -ForEach @(
        @{ Text = '[{"endpoint":"a.example","reachable":true,"usedGateway":true},{"endpoint":"b.example","reachable":false,"usedGateway":true}]'; Expected = 'endpoint-a-example:pass:|endpoint-b-example:fail:unreachable|endpoint-gateway-set:fail:unreachable' }
        @{ Text = '[{"endpoint":"a.example","reachable":"maybe","usedGateway":true}]'; Expected = 'endpoint-a-example:unavailable:engine-error|endpoint-gateway-set:unavailable:engine-error' }
        @{ Text = '[{"endpoint":"a.example","usedGateway":false}]'; Expected = 'endpoint-a-example:unavailable:engine-error|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '[{"endpoint":"a.example","reachable":1}]'; Expected = 'endpoint-a-example:unavailable:engine-error|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '[{"endpoint":"a.example","reachable":"true"},{"endpoint":"b.example","reachable":"FALSE"}]'; Expected = 'endpoint-a-example:pass:|endpoint-b-example:fail:unreachable|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '{"results":[{"endpoint":"a.example","reachable":true}]}'; Expected = 'endpoint-a-example:pass:|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '{"checks":[{"endpoint":"a.example","reachable":true}]}'; Expected = 'endpoint-a-example:pass:|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '{"endpoints":[{"endpoint":"a.example","reachable":true}]}'; Expected = 'endpoint-a-example:pass:|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '[{"url":"https://A.Example/x?y","isReachable":true,"viaGateway":true}]'; Expected = 'endpoint-a-example-x-y:pass:|endpoint-gateway-set:pass:' }
        @{ Text = '[{"address":"a.example","success":true},{"name":"b.example","success":true}]'; Expected = 'endpoint-a-example:pass:|endpoint-b-example:pass:|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '[{"endpoint":"a.example","reachable":true},{"endpoint":"a.example","reachable":false}]'; Expected = 'endpoint-a-example:pass:|endpoint-a-example-2:fail:unreachable|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '[{"reachable":true}]'; Expected = 'probe-connectivity:unavailable:engine-error|endpoint-gateway-set:not-applicable:no-gateway' }
        @{ Text = '[{"endpoint":"---","reachable":true}]'; Expected = 'probe-connectivity:unavailable:engine-error|endpoint-gateway-set:not-applicable:no-gateway' }
    ) {
        $script:Seam.Check = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = $Text }
        $half = Invoke-ConnectHostProbe
        (ConvertTo-CheckText -Half $half) -replace '\|probe-mabs:not-applicable:none-found$', '' | Should -BeExactly $Expected
    }

    It 'turns the unreadable check text <Case> into one check probe-connectivity unavailable(engine-error) and no pass' -ForEach @(
        @{ Case = 'an empty answer'; Text = '' }
        @{ Case = 'a blank answer'; Text = '  ' }
        @{ Case = 'text that is not JSON'; Text = 'nope' }
        @{ Case = 'an empty list'; Text = '[]' }
        @{ Case = 'an object with no list'; Text = '{}' }
        @{ Case = 'an object with an empty list'; Text = '{"results":[]}' }
    ) {
        $script:Seam.Check = [pscustomobject]@{ Found = $true; ExitCode = 1; Text = $Text }
        $half = Invoke-ConnectHostProbe
        $connectivity = @(Get-CheckById -Half $half -Id 'probe-connectivity')
        $connectivity.Count | Should -Be 1
        $connectivity[0].state | Should -BeExactly 'unavailable'
        $connectivity[0].reason | Should -BeExactly 'engine-error'
        @($half.connectivity.checks | Where-Object { $_.state -ceq 'pass' }).Count | Should -Be 0
    }

    It 'cuts the slug of an endpoint to 60 characters and never ends it with a hyphen' {
        $name = ('a' * 59) + '.example.com'
        $script:Seam.Check = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = ('[{"endpoint":"' + $name + '","reachable":true}]') }
        $half = Invoke-ConnectHostProbe
        $first = $half.connectivity.checks[0].id
        $first | Should -BeExactly ('endpoint-' + ('a' * 59))
        $first.Length | Should -BeLessOrEqual 100
    }

    It 'turns a failed <Probe> probe into the check probe-<Name> unavailable(engine-error), copies nothing of the failure and still reads the other probes' -ForEach @(
        @{ Probe = 'operating system'; Seam = 'os'; Name = 'os' }
        @{ Probe = 'agent show'; Seam = 'azcmagent-show'; Name = 'arc' }
        @{ Probe = 'agent check'; Seam = 'azcmagent-check'; Name = 'connectivity' }
        @{ Probe = 'MARS'; Seam = 'mars'; Name = 'mars' }
        @{ Probe = 'MABS'; Seam = 'mabs'; Name = 'mabs' }
        @{ Probe = 'Defender'; Seam = 'defender'; Name = 'defender' }
        @{ Probe = 'sources'; Seam = 'sources'; Name = 'sources' }
    ) {
        $canary = New-SecretSample -Kind 'jwt'
        $script:Seam.Throw = @($Seam)
        $script:Seam.Message = "the probe failed with $canary"
        $half = Invoke-ConnectHostProbe
        $half.state | Should -BeExactly 'read'
        $failed = @(Get-CheckById -Half $half -Id "probe-$Name")
        $failed.Count | Should -Be 1
        $failed[0].state | Should -BeExactly 'unavailable'
        $failed[0].reason | Should -BeExactly 'engine-error'
        @($half.connectivity.checks | Where-Object { $_.reason -ceq 'engine-error' }).Count | Should -Be 1
        (ConvertTo-Json -InputObject $half -Depth 10) | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
        if ($Name -cne 'os') { $half.host.os | Should -BeExactly 'windows' }
        if ($Name -cne 'defender') { $half.defender.state | Should -BeExactly 'enabled' }
        if ($Name -cne 'mars') { $half.backup.mars.installed | Should -BeTrue }
    }

    It 'leaves the members of a failed probe null, and Defender unknown' -ForEach @(
        @{ Seam = 'os'; Place = 'host.os'; Expected = $null }
        @{ Seam = 'azcmagent-show'; Place = 'arc.state'; Expected = $null }
        @{ Seam = 'mars'; Place = 'backup.mars.installed'; Expected = $null }
        @{ Seam = 'defender'; Place = 'defender.state'; Expected = 'unknown' }
    ) {
        $script:Seam.Throw = @($Seam)
        $half = Invoke-ConnectHostProbe
        $node = $half
        foreach ($segment in $Place.Split('.')) { $node = $node.$segment }
        if ($null -eq $Expected) { $node | Should -BeNull } else { $node | Should -BeExactly $Expected }
    }

    It 'reads the operating system facts of <Case>' -ForEach @(
        @{ Case = 'Windows Server on VMware'; Fact = @{}; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'server'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'Windows Server Core on Hyper-V'; Fact = @{ InstallationType = 'Server Core'; Manufacturer = 'Microsoft Corporation'; Model = 'Virtual Machine' }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'server'; Hypervisor = 'hyper-v'; Core = $true }
        @{ Case = 'a Windows workstation on a physical machine'; Fact = @{ ProductType = 1; InstallationType = 'Client'; Manufacturer = 'Dell Inc.'; Model = 'Latitude' }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'workstation'; Hypervisor = 'none'; Core = $false }
        @{ Case = 'a domain controller'; Fact = @{ ProductType = 2 }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'domain-controller'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'a product type that is not known'; Fact = @{ ProductType = 9 }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'unknown'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'a product type that is text'; Fact = @{ ProductType = '3' }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'unknown'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'a Windows host with no installation type'; Fact = @{ InstallationType = $null }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'server'; Hypervisor = 'vmware'; Core = $null }
        @{ Case = 'a Microsoft machine that is not virtual'; Fact = @{ Manufacturer = 'Microsoft Corporation'; Model = 'Surface Laptop' }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'server'; Hypervisor = 'none'; Core = $false }
        @{ Case = 'a host that gave neither manufacturer nor model'; Fact = @{ Manufacturer = $null; Model = $null }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x64'; Role = 'server'; Hypervisor = $null; Core = $false }
        @{ Case = 'Linux on KVM'; Fact = @{ Os = 'linux'; OsVersion = '6.8.0.0'; Architecture = 'Arm64'; ProductType = $null; InstallationType = $null; Manufacturer = 'QEMU'; Model = 'Standard PC (Q35 + ICH9, 2009)' }; Os = 'linux'; Version = '6.8.0.0'; Arch = 'arm64'; Role = 'unknown'; Hypervisor = 'unknown'; Core = $null }
        @{ Case = 'Linux on VMware'; Fact = @{ Os = 'linux'; ProductType = $null; InstallationType = $null }; Os = 'linux'; Version = '10.0.20348'; Arch = 'x64'; Role = 'unknown'; Hypervisor = 'vmware'; Core = $null }
        @{ Case = 'macOS'; Fact = @{ Os = 'macos'; ProductType = $null; InstallationType = $null; Manufacturer = 'Apple Inc.'; Model = 'Mac14,2' }; Os = 'macos'; Version = '10.0.20348'; Arch = 'x64'; Role = 'unknown'; Hypervisor = 'none'; Core = $null }
        @{ Case = 'a family that is not known'; Fact = @{ Os = 'freebsd' }; Os = $null; Version = '10.0.20348'; Arch = 'x64'; Role = $null; Hypervisor = 'vmware'; Core = $null }
        @{ Case = 'a family written with a capital'; Fact = @{ Os = 'Windows' }; Os = $null; Version = '10.0.20348'; Arch = 'x64'; Role = $null; Hypervisor = 'vmware'; Core = $null }
        @{ Case = 'an architecture of x86_64'; Fact = @{ Architecture = 'x86_64' }; Os = 'windows'; Version = '10.0.20348'; Arch = 'x86_64'; Role = 'server'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'an architecture of 16 characters'; Fact = @{ Architecture = ('a' * 16) }; Os = 'windows'; Version = '10.0.20348'; Arch = ('a' * 16); Role = 'server'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'an architecture of 17 characters'; Fact = @{ Architecture = ('a' * 17) }; Os = 'windows'; Version = '10.0.20348'; Arch = $null; Role = 'server'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'an architecture with a space'; Fact = @{ Architecture = 'x 64' }; Os = 'windows'; Version = '10.0.20348'; Arch = $null; Role = 'server'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'an architecture that is empty'; Fact = @{ Architecture = '' }; Os = 'windows'; Version = '10.0.20348'; Arch = $null; Role = 'server'; Hypervisor = 'vmware'; Core = $false }
        @{ Case = 'a version that is empty'; Fact = @{ OsVersion = '  ' }; Os = 'windows'; Version = $null; Arch = 'x64'; Role = 'server'; Hypervisor = 'vmware'; Core = $false }
    ) {
        $script:Seam.Os = New-OsFact -Override $Fact
        $member = (Invoke-ConnectHostProbe).host
        $expected = [ordered]@{ os = $Os; osVersion = $Version; architecture = $Arch; role = $Role; hypervisor = $Hypervisor; isServerCore = $Core }
        foreach ($name in $expected.Keys) {
            if ($null -eq $expected[$name]) { $member[$name] | Should -BeNull -Because "host.$name" }
            else { $member[$name] | Should -BeExactly $expected[$name] -Because "host.$name" }
        }
    }

    It 'reads the same host under the culture <Culture>: a capital I in an endpoint, in an architecture and in a model' -ForEach @(
        @{ Culture = 'tr-TR' }
        @{ Culture = 'az-Latn-AZ' }
    ) {
        $script:Seam.Check = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = '[{"endpoint":"INFO.EXAMPLE","reachable":true}]' }
        $script:Seam.Os = New-OsFact -Override @{ Architecture = 'IA64'; Manufacturer = 'MICROSOFT CORPORATION'; Model = 'VIRTUAL MACHINE' }
        $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $half = Invoke-ConnectHostProbe
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
        $half.connectivity.checks[0].id | Should -BeExactly 'endpoint-info-example'
        $half.host.architecture | Should -BeExactly 'ia64'
        $half.host.hypervisor | Should -BeExactly 'hyper-v'
    }

    It 'cuts a version to 200 characters and redacts a secret in it' {
        $script:Seam.Os = New-OsFact -Override @{ OsVersion = ('1.' * 150) }
        (Invoke-ConnectHostProbe).host.osVersion.Length | Should -BeLessOrEqual 200
        $canary = New-SecretSample -Kind 'jwt'
        $script:Seam.Os = New-OsFact -Override @{ OsVersion = "10.0 $canary" }
        (Invoke-ConnectHostProbe).host.osVersion | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
    }

    It 'reads MARS as <Case>' -ForEach @(
        @{ Case = 'installed, registered, with a job in UTC'; Fact = @{ ServiceFound = $true; AgentVersion = '2.0.9249.0'; Registered = $true; LastBackupUtc = '2026-11-09T02:00:00Z' }; Installed = $true; Version = '2.0.9249.0'; Registered = $true; Last = '2026-11-09T02:00:00Z' }
        @{ Case = 'installed, with a policy that could not be read'; Fact = @{ ServiceFound = $true; AgentVersion = '2.0.9249.0'; Registered = $null; LastBackupUtc = $null }; Installed = $true; Version = '2.0.9249.0'; Registered = $null; Last = $null }
        @{ Case = 'installed, with a registration that is no boolean'; Fact = @{ ServiceFound = $true; AgentVersion = '2.0'; Registered = 'yes'; LastBackupUtc = $null }; Installed = $true; Version = '2.0'; Registered = $null; Last = $null }
        @{ Case = 'installed, with a job time that has no zone'; Fact = @{ ServiceFound = $true; AgentVersion = '2.0'; Registered = $true; LastBackupUtc = '2026-11-09T02:00:00' }; Installed = $true; Version = '2.0'; Registered = $true; Last = $null }
        @{ Case = 'installed, with a job time in an offset'; Fact = @{ ServiceFound = $true; AgentVersion = '2.0'; Registered = $true; LastBackupUtc = '2026-11-09T02:00:00+01:00' }; Installed = $true; Version = '2.0'; Registered = $true; Last = '2026-11-09T01:00:00Z' }
        @{ Case = 'not installed: whatever else the seam says is left unread'; Fact = @{ ServiceFound = $false; AgentVersion = '2.0'; Registered = $true; LastBackupUtc = '2026-11-09T02:00:00Z' }; Installed = $false; Version = $null; Registered = $null; Last = $null }
    ) {
        $script:Seam.Mars = [pscustomobject]$Fact
        $mars = (Invoke-ConnectHostProbe).backup.mars
        $mars.installed | Should -Be $Installed
        if ($null -eq $Version) { $mars.version | Should -BeNull } else { $mars.version | Should -BeExactly $Version }
        if ($null -eq $Registered) { $mars.registered | Should -BeNull } else { $mars.registered | Should -Be $Registered }
        if ($null -eq $Last) { $mars.lastBackupAt | Should -BeNull } else { $mars.lastBackupAt | Should -BeExactly $Last }
        $mars.vaultId | Should -BeNull
    }

    It 'reads a MARS job time that is a [datetime] of the kind <Kind> as <Expected>' -ForEach @(
        @{ Kind = 'Utc'; Expected = '2026-11-09T02:00:00Z' }
        @{ Kind = 'Unspecified'; Expected = $null }
    ) {
        $script:Seam.Mars = [pscustomobject]@{ ServiceFound = $true; AgentVersion = '2.0'; Registered = $true; LastBackupUtc = [datetime]::SpecifyKind([datetime]'2026-11-09T02:00:00', [System.DateTimeKind]$Kind) }
        $last = (Invoke-ConnectHostProbe).backup.mars.lastBackupAt
        if ($null -eq $Expected) { $last | Should -BeNull } else { $last | Should -BeExactly $Expected }
    }

    It 'converts a MARS job time of the kind Local to UTC' {
        $local = [datetime]::SpecifyKind([datetime]'2026-11-09T02:00:00', [System.DateTimeKind]::Local)
        $script:Seam.Mars = [pscustomobject]@{ ServiceFound = $true; AgentVersion = '2.0'; Registered = $true; LastBackupUtc = $local }
        (Invoke-ConnectHostProbe).backup.mars.lastBackupAt | Should -BeExactly $local.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }

    It 'reads a MABS server service as installed, and a miss as the check probe-mabs not-applicable(none-found) that lowers nothing, with installed null and never a confident false' {
        $script:Seam.Mabs = [pscustomobject]@{ ServerServiceFound = $true; AgentVersion = '5.0.123.0' }
        $half = Invoke-ConnectHostProbe
        $half.backup.mabs.installed | Should -BeTrue
        $half.backup.mabs.version | Should -BeExactly '5.0.123.0'
        @(Get-CheckById -Half $half -Id 'probe-mabs').Count | Should -Be 0

        $script:Seam.Mabs = [pscustomobject]@{ ServerServiceFound = $false; AgentVersion = $null }
        $half = Invoke-ConnectHostProbe
        $half.backup.mabs.installed | Should -BeNull
        $half.backup.mabs.version | Should -BeNull
        $miss = @(Get-CheckById -Half $half -Id 'probe-mabs')
        $miss.Count | Should -Be 1
        $miss[0].state | Should -BeExactly 'not-applicable'
        $miss[0].reason | Should -BeExactly 'none-found'
        @($half.connectivity.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0 -Because 'a host that is not a MABS server has nothing that it could not read'
    }

    It 'turns a MABS probe that throws into the check probe-mabs unavailable(engine-error) with installed null, and not into a miss' {
        $script:Seam.Throw = @('mabs')
        $half = Invoke-ConnectHostProbe
        $half.backup.mabs.installed | Should -BeNull
        $thrown = @(Get-CheckById -Half $half -Id 'probe-mabs')
        $thrown.Count | Should -Be 1
        $thrown[0].state | Should -BeExactly 'unavailable'
        $thrown[0].reason | Should -BeExactly 'engine-error'
    }

    It 'reads Defender as <State> when the sensor is found: <Found> and running: <Running>' -ForEach @(
        @{ Found = $true; Running = $true; State = 'enabled' }
        @{ Found = $true; Running = $false; State = 'not-enabled' }
        @{ Found = $false; Running = $false; State = 'not-enabled' }
        @{ Found = $false; Running = $true; State = 'not-enabled' }
    ) {
        $script:Seam.Defender = [pscustomobject]@{ Found = $Found; Running = $Running }
        (Invoke-ConnectHostProbe).defender.state | Should -BeExactly $State
    }

    It 'reads the file system <System> of a volume as <Mapped>' -ForEach @(
        @{ System = 'NTFS'; Mapped = 'ntfs' }
        @{ System = 'ntfs'; Mapped = 'ntfs' }
        @{ System = 'ReFS'; Mapped = 'refs' }
        @{ System = 'FAT'; Mapped = 'fat' }
        @{ System = 'FAT32'; Mapped = 'fat' }
        @{ System = 'exFAT'; Mapped = 'other' }
        @{ System = ''; Mapped = 'other' }
        @{ System = $null; Mapped = 'other' }
    ) {
        $script:Seam.Source = [pscustomobject]@{ Volumes = @([pscustomobject]@{ Name = 'E:'; FileSystem = $System }); SmbShares = @(); NfsShares = @(); Smb = $null }
        (Invoke-ConnectHostProbe).sources[0].fileSystem | Should -BeExactly $Mapped
    }

    It 'marks a share smb1 only when the server has SMB1 on and SMB2 off (Smb1 <Smb1>, Smb2 <Smb2>)' -ForEach @(
        @{ Smb1 = $true; Smb2 = $false; Protocol = 'smb1' }
        @{ Smb1 = $true; Smb2 = $true; Protocol = $null }
        @{ Smb1 = $false; Smb2 = $false; Protocol = $null }
        @{ Smb1 = $false; Smb2 = $true; Protocol = $null }
    ) {
        $script:Seam.Source = [pscustomobject]@{ Volumes = @(); SmbShares = @([pscustomobject]@{ Name = 'Synthetic-Share' }); NfsShares = @(); Smb = [pscustomobject]@{ Smb1 = $Smb1; Smb2 = $Smb2 } }
        $share = (Invoke-ConnectHostProbe).sources[0]
        if ($null -eq $Protocol) { $share.Contains('protocol') | Should -BeFalse } else { $share.protocol | Should -BeExactly $Protocol }
    }

    It 'leaves a share with no protocol when the SMB configuration could not be read' {
        $script:Seam.Source = [pscustomobject]@{ Volumes = @(); SmbShares = @([pscustomobject]@{ Name = 'Synthetic-Share' }); NfsShares = @(); Smb = $null }
        (Invoke-ConnectHostProbe).sources[0].Contains('protocol') | Should -BeFalse
    }

    It 'skips a source whose name is empty, blank or not text, and redacts a secret in a name' {
        $canary = New-SecretSample -Kind 'sas'
        $script:Seam.Source = [pscustomobject]@{ Volumes = @([pscustomobject]@{ Name = ''; FileSystem = 'NTFS' }, [pscustomobject]@{ Name = '  '; FileSystem = 'NTFS' }, [pscustomobject]@{ Name = $null; FileSystem = 'NTFS' }, [pscustomobject]@{ Name = 5; FileSystem = 'NTFS' }); SmbShares = @([pscustomobject]@{ Name = "share $canary" }); NfsShares = @(); Smb = $null }
        $half = Invoke-ConnectHostProbe
        $half.sources.Count | Should -Be 1
        $half.sources[0].kind | Should -BeExactly 'smb-share'
        $half.sources[0].name | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
    }

    It 'keeps 500 sources and cuts 501 to 500 with the check probe-sources unavailable(truncated)' {
        $make = { param([int]$Count) [pscustomobject]@{ Volumes = @(1..$Count | ForEach-Object { [pscustomobject]@{ Name = "V$_"; FileSystem = 'NTFS' } }); SmbShares = @(); NfsShares = @(); Smb = $null } }
        $script:Seam.Source = & $make 500
        $half = Invoke-ConnectHostProbe
        $half.sources.Count | Should -Be 500
        @(Get-CheckById -Half $half -Id 'probe-sources').Count | Should -Be 0

        $script:Seam.Source = & $make 501
        $half = Invoke-ConnectHostProbe
        $half.sources.Count | Should -Be 500
        $cut = @(Get-CheckById -Half $half -Id 'probe-sources')
        $cut.Count | Should -Be 1
        $cut[0].state | Should -BeExactly 'unavailable'
        $cut[0].reason | Should -BeExactly 'truncated'
    }

    It 'redacts a secret in the text that azcmagent show printed and in a version' {
        $canary = New-SecretSample -Kind 'account-key'
        $script:Seam.Show = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = ('{"status":"Connected","agentVersion":"1.0 ' + $canary.Replace("`n", ' ') + '"}') }
        $script:Seam.Mars = [pscustomobject]@{ ServiceFound = $true; AgentVersion = "2.0 $canary"; Registered = $true; LastBackupUtc = $null }
        $script:Seam.Mabs = [pscustomobject]@{ ServerServiceFound = $true; AgentVersion = "5.0 $canary" }
        $half = Invoke-ConnectHostProbe
        (ConvertTo-Json -InputObject $half -Depth 10) | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
    }
}

Describe 'Invoke-ConnectAzcmagent, the one place that starts the agent' {

    BeforeAll {
        function New-AgentStub {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Directory, [int]$ExitCode = 0, [string]$BigFile)
            [void][System.IO.Directory]::CreateDirectory($Directory)
            if ($IsWindows) {
                $lines = @('@echo off')
                if ($BigFile) { $lines += ('type "{0}"' -f $BigFile) } else { $lines += 'echo %*' }
                $lines += 'echo error text on standard error 1>&2'
                $lines += ('exit /b {0}' -f $ExitCode)
                [System.IO.File]::WriteAllText((Join-Path $Directory 'azcmagent.cmd'), (($lines -join "`r`n") + "`r`n"))
            }
            else {
                $lines = @('#!/bin/sh')
                if ($BigFile) { $lines += ("cat '{0}'" -f $BigFile) } else { $lines += 'echo "$@"' }
                $lines += 'echo error text on standard error 1>&2'
                $lines += ('exit {0}' -f $ExitCode)
                $path = Join-Path $Directory 'azcmagent'
                [System.IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"))
                [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
            }
            $Directory
        }

        function Invoke-AgentWithPath {
            param([Parameter(Mandatory)][string]$PathValue, [Parameter(Mandatory)][string]$Word)
            $before = $env:PATH
            try {
                $env:PATH = $PathValue
                InModuleScope ConnectDiscovery -Parameters @{ Word = $Word } -ScriptBlock { Invoke-ConnectAzcmagent -Command $Word }
            }
            finally { $env:PATH = $before }
        }
    }

    It 'refuses the command word <Label> with ConnectConfigError before it looks the tool up' -ForEach @(
        @{ Label = 'config'; Word = 'config' }
        @{ Label = 'connect'; Word = 'connect' }
        @{ Label = 'disconnect'; Word = 'disconnect' }
        @{ Label = 'a capital SHOW'; Word = 'SHOW' }
        @{ Label = 'Show'; Word = 'Show' }
        @{ Label = 'show with a trailing space'; Word = 'show ' }
        @{ Label = 'show with a flag'; Word = 'show -j' }
        @{ Label = 'check with a flag'; Word = 'check --json' }
        @{ Label = 'an empty word'; Word = '' }
        @{ Label = 'a null word'; Word = $null }
    ) {
        Mock -ModuleName ConnectDiscovery Get-Command { throw 'the tool was looked up' }
        { InModuleScope ConnectDiscovery -Parameters @{ Word = $Word } -ScriptBlock { Invoke-ConnectAzcmagent -Command $Word } } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'runs <Printed> for the word <Word>, returns the exit code and the standard output only' -ForEach @(
        @{ Word = 'show'; Printed = 'show -j' }
        @{ Word = 'check'; Printed = 'check --json' }
    ) {
        $stub = New-AgentStub -Directory (Join-Path $TestDrive "stub-$Word") -ExitCode 3
        $answer = Invoke-AgentWithPath -PathValue ($stub + [System.IO.Path]::PathSeparator + $env:PATH) -Word $Word
        $answer.Found | Should -BeTrue
        $answer.ExitCode | Should -Be 3
        $answer.Text.Trim() | Should -BeExactly $Printed
    }

    It 'answers Found false, with no exit code and no text, on a host that has no agent' {
        $empty = Join-Path $TestDrive 'no-agent'
        [void][System.IO.Directory]::CreateDirectory($empty)
        $answer = Invoke-AgentWithPath -PathValue $empty -Word 'show'
        $answer.Found | Should -BeFalse
        $answer.ExitCode | Should -BeNull
        $answer.Text | Should -BeExactly ''
    }

    It 'cuts the text to 256 KiB' {
        $big = Join-Path $TestDrive 'big.txt'
        [System.IO.File]::WriteAllText($big, ('x' * 300000))
        $stub = New-AgentStub -Directory (Join-Path $TestDrive 'stub-big') -BigFile $big
        $answer = Invoke-AgentWithPath -PathValue ($stub + [System.IO.Path]::PathSeparator + $env:PATH) -Word 'show'
        $answer.Text.Length | Should -Be 262144
    }
}

Describe 'the machine of a report (ConvertTo-ConnectMachineScope)' {

    It 'reads the id of an Arc-enabled server <Case> as subscription <Subscription>, group <Group> and name <Name>' -ForEach @(
        @{ Case = 'as it is written'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example'; Subscription = '00000000-0000-0000-0000-000000000000'; Group = 'rg-example'; Name = 'host-example' }
        @{ Case = 'in capitals, with a subscription that has letters'; Id = '/SUBSCRIPTIONS/' + [guid]::Empty.ToString().Replace('0', 'A') + '/RESOURCEGROUPS/rg-example/PROVIDERS/MICROSOFT.HYBRIDCOMPUTE/MACHINES/host-example'; Subscription = [guid]::Empty.ToString().Replace('0', 'a'); Group = 'rg-example'; Name = 'host-example' }
        @{ Case = 'with a group that holds parentheses and dots'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg(example).1/providers/Microsoft.HybridCompute/machines/host-example'; Subscription = '00000000-0000-0000-0000-000000000000'; Group = 'rg(example).1'; Name = 'host-example' }
        @{ Case = 'with a name of 254 characters'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/' + ('a' * 254); Subscription = '00000000-0000-0000-0000-000000000000'; Group = 'rg-example'; Name = ('a' * 254) }
        @{ Case = 'with a name that has dots and underscores'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host.example_01'; Subscription = '00000000-0000-0000-0000-000000000000'; Group = 'rg-example'; Name = 'host.example_01' }
    ) {
        $scope = InModuleScope ConnectDiscovery -Parameters @{ Id = $Id } -ScriptBlock { ConvertTo-ConnectMachineScope -MachineResourceId $Id }
        $scope.SubscriptionId | Should -BeExactly $Subscription
        $scope.ResourceGroup | Should -BeExactly $Group
        $scope.Name | Should -BeExactly $Name
        $scope.ResourceId | Should -BeExactly $Id
    }

    It 'refuses <Case> with ConnectConfigError, and Test-ConnectMachineResourceId says false' -ForEach @(
        @{ Case = 'a name that is no id'; Id = 'host-example' }
        @{ Case = 'an empty id'; Id = '' }
        @{ Case = 'a virtual machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Compute/virtualMachines/vm-example' }
        @{ Case = 'a subscription that is no GUID'; Id = '/subscriptions/s/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a subscription of 35 characters'; Id = '/subscriptions/' + [guid]::Empty.ToString().Substring(0, 35) + '/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a subscription of 37 characters'; Id = '/subscriptions/' + [guid]::Empty.ToString() + '0/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a trailing line feed'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example`n" }
        @{ Case = 'a trailing slash'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example/' }
        @{ Case = 'a child resource'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example/extensions/x' }
        @{ Case = 'a query string'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example?api-version=1' }
        @{ Case = 'a leading space'; Id = ' /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a group of one dot'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/./providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a group of two dots'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/../providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a group that ends with a dot'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example./providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'a group of 91 characters'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/' + ('g' * 91) + '/providers/Microsoft.HybridCompute/machines/host-example' }
        @{ Case = 'no name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/' }
        @{ Case = 'a name with a space'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host example' }
        @{ Case = 'a name that starts with a hyphen'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/-host' }
        @{ Case = 'a name of 255 characters'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/' + ('a' * 255) }
    ) {
        { InModuleScope ConnectDiscovery -Parameters @{ Id = $Id } -ScriptBlock { ConvertTo-ConnectMachineScope -MachineResourceId $Id } } | Should -Throw -ErrorId 'ConnectConfigError'
        (InModuleScope ConnectDiscovery -Parameters @{ Id = $Id } -ScriptBlock { Test-ConnectMachineResourceId -Value $Id }) | Should -BeFalse
    }
}

Describe 'Invoke-ConnectAzureProbe' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'is unavailable(customer-config) with <Case> machine, reads nothing and leaves one check, probe-azure' -ForEach @(
        @{ Case = 'a null'; Machine = $null }
        @{ Case = 'an empty'; Machine = '' }
    ) {
        $mock = New-ConnectMock
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $Machine
        $half.half | Should -BeExactly 'azure'
        $half.state | Should -BeExactly 'unavailable'
        $half.reason | Should -BeExactly 'customer-config'
        ConvertTo-CheckText -Half $half | Should -BeExactly 'probe-azure:unavailable:customer-config'
        $half.arc.state | Should -BeNull
        $half.arc.resourceId | Should -BeNull
        $half.defender.state | Should -BeExactly 'unknown'
        $half.backup.mars.registered | Should -BeNull
        @($half.limits).Count | Should -Be 0
        @($mock.Calls).Count | Should -Be 0
    }

    It 'refuses the id <Id> with ConnectConfigError before any call' -ForEach @(
        @{ Id = 'host-example' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Compute/virtualMachines/vm-example' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/../providers/Microsoft.HybridCompute/machines/host-example' }
    ) {
        $mock = New-ConnectMock -Route (Get-AzureRoute)
        { Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $Id } | Should -Throw -ErrorId 'ConnectConfigError'
        @($mock.Calls).Count | Should -Be 0
    }

    It 'reads the synthetic machine: its Arc resource, its providers, Defender, the vault that protects it, the networks and the platforms around it' {
        $mock = New-ConnectMock -Route (Get-AzureRoute)
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.half | Should -BeExactly 'azure'
        $half.state | Should -BeExactly 'read'
        $half.reason | Should -BeExactly ''
        $half.arc.state | Should -BeExactly 'connected'
        $half.arc.agentVersion | Should -BeExactly '1.68.0.0'
        $half.arc.gatewayId | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/gateways/gateway-example'
        $half.arc.resourceId | Should -BeExactly $script:MachineId
        $half.backup.mars.registered | Should -BeTrue
        $half.backup.mars.vaultId | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example'
        $half.backup.mars.lastBackupAt | Should -BeExactly '2026-11-09T02:00:00Z'
        $half.defender.state | Should -BeExactly 'enabled'
        (@($half.limits) -join ',') | Should -BeExactly 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route'
        ConvertTo-CheckText -Half $half | Should -BeExactly 'provider-microsoft-hybridcompute:pass:|provider-microsoft-recoveryservices:pass:|provider-microsoft-security:pass:|provider-microsoft-azurestackhci:pass:|provider-microsoft-scvmm:pass:|provider-microsoft-azurearcdata:pass:|provider-microsoft-network:pass:|vault-protection:pass:|network-expressroute:pass:|network-vpn:pass:'
        Assert-NoUnmatchedCall -Mock $mock
    }

    It 'makes 15 reads and nothing else: ten GETs and five Resource Graph queries, every one in the subscription of the machine and not in that of the context' {
        $mock = New-ConnectMock -Route (Get-AzureRoute)
        [void](Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId)
        $calls = @(Get-ConnectMockCall -Mock $mock)
        $calls.Count | Should -Be 15
        (@($calls | ForEach-Object { $_.Method }) -join ',') | Should -BeExactly 'GET,GET,GET,GET,GET,GET,GET,GET,GET,GET,POST,POST,POST,POST,POST'
        Assert-NoWriteCall -Mock $mock
        Assert-NoUnmatchedCall -Mock $mock
        $resources = Get-ConnectApiVersion -Service 'resources'
        $hybrid = Get-ConnectApiVersion -Service 'hybridcompute'
        $expected = @(
            "/subscriptions/$script:NilSubscription/providers/Microsoft.HybridCompute?api-version=$resources"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.RecoveryServices?api-version=$resources"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.Security?api-version=$resources"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.AzureStackHCI?api-version=$resources"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.SCVMM?api-version=$resources"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.AzureArcData?api-version=$resources"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.Network?api-version=$resources"
            "${script:MachineId}?api-version=$hybrid"
            "${script:MachineId}/extensions?api-version=$hybrid"
            "/subscriptions/$script:NilSubscription/providers/Microsoft.Security/pricings?api-version=$(Get-ConnectApiVersion -Service 'defenderpricing')"
        )
        (@($calls | Select-Object -First 10 | ForEach-Object { $_.Url })) | Should -Be $expected
        foreach ($call in @($calls | Select-Object -Skip 10)) {
            $call.Url | Should -Match '/providers/Microsoft\.ResourceGraph/resources\?api-version='
            $body = $call.Body | ConvertFrom-Json
            (@($body.subscriptions) -join ',') | Should -BeExactly $script:NilSubscription
            $body.query | Should -Not -Match '(?i)\b(take|limit)\b' -Because 'a query with take or limit gets no skip token and cannot page'
        }
        $tables = @($calls | Select-Object -Skip 10 | ForEach-Object { ($_.Body | ConvertFrom-Json).query })
        $tables[0] | Should -Match 'recoveryservicesresources'
        $tables[1] | Should -Match 'microsoft\.scvmm/vmmservers'
        $tables[1] | Should -Match 'microsoft\.azurearcdata/sqlserverinstances'
        $tables[2] | Should -Match 'microsoft\.azurestackhci/clusters'
        $tables[3] | Should -Match 'microsoft\.network/expressroutecircuits'
        $tables[4] | Should -Match 'microsoft\.network/connections'
        (@($calls | ForEach-Object { $_.Url + ' ' + $_.Body }) -join "`n") | Should -Not -Match ([regex]::Escape($script:SecondSubscription))
    }

    It 'reads a provider that is <State> as <Expected> and goes on: a provider that is not registered is a finding and never an error' -ForEach @(
        @{ State = 'NotRegistered'; Answer = @{ registrationState = 'NotRegistered' }; Expected = 'provider-microsoft-hybridcompute:fail:not-registered' }
        @{ State = 'Unregistered'; Answer = @{ registrationState = 'Unregistered' }; Expected = 'provider-microsoft-hybridcompute:fail:not-registered' }
        @{ State = 'Registering'; Answer = @{ registrationState = 'Registering' }; Expected = 'provider-microsoft-hybridcompute:fail:registering' }
        @{ State = 'Unregistering'; Answer = @{ registrationState = 'Unregistering' }; Expected = 'provider-microsoft-hybridcompute:fail:unregistering' }
        @{ State = 'a state that no document names'; Answer = @{ registrationState = 'Weird' }; Expected = 'provider-microsoft-hybridcompute:unavailable:engine-error' }
        @{ State = 'registered in other letter case'; Answer = @{ registrationState = 'registered' }; Expected = 'provider-microsoft-hybridcompute:unavailable:engine-error' }
        @{ State = 'a number'; Answer = @{ registrationState = 5 }; Expected = 'provider-microsoft-hybridcompute:unavailable:engine-error' }
        @{ State = 'missing'; Answer = @{ namespace = 'Microsoft.HybridCompute' }; Expected = 'provider-microsoft-hybridcompute:unavailable:engine-error' }
    ) {
        $mock = New-ConnectMock -Route (Get-AzureRoute -Change @{ 'provider-HybridCompute' = @{ Body = $Answer } })
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.state | Should -BeExactly 'read'
        (ConvertTo-CheckText -Half $half).Split('|')[0] | Should -BeExactly $Expected
        @($half.connectivity.checks | Where-Object { $_.id -like 'provider-*' -and $_.state -ceq 'pass' }).Count | Should -Be 6
        @($mock.Calls).Count | Should -Be 15
    }

    It 'turns <Case> into the check <Id> unavailable(<Reason>), never an exception, and reads everything else' -ForEach @(
        @{ Case = 'a provider read that is denied (403)'; Key = 'provider-HybridCompute'; Status = 403; Code = 'AuthorizationFailed'; Id = 'provider-microsoft-hybridcompute'; Reason = 'role' }
        @{ Case = 'a provider read that is unauthorized (401)'; Key = 'provider-Network'; Status = 401; Code = 'InvalidAuthenticationToken'; Id = 'provider-microsoft-network'; Reason = 'role' }
        @{ Case = 'a provider read that fails (500)'; Key = 'provider-Security'; Status = 500; Code = 'InternalServerError'; Id = 'provider-microsoft-security'; Reason = 'engine-error' }
        @{ Case = 'a provider read that is throttled (429)'; Key = 'provider-SCVMM'; Status = 429; Code = 'TooManyRequests'; Id = 'provider-microsoft-scvmm'; Reason = 'engine-error' }
        @{ Case = 'a provider that the answer calls missing (404)'; Key = 'provider-AzureArcData'; Status = 404; Code = 'ResourceNotFound'; Id = 'provider-microsoft-azurearcdata'; Reason = 'engine-error' }
        @{ Case = 'a machine read that is denied (403)'; Key = 'machine'; Status = 403; Code = 'AuthorizationFailed'; Id = 'probe-arc'; Reason = 'role' }
        @{ Case = 'a machine read that fails (500)'; Key = 'machine'; Status = 500; Code = 'InternalServerError'; Id = 'probe-arc'; Reason = 'engine-error' }
        @{ Case = 'a machine read with a code that no list names (404)'; Key = 'machine'; Status = 404; Code = 'SomethingElse'; Id = 'probe-arc'; Reason = 'engine-error' }
        @{ Case = 'an extension read that is denied (403)'; Key = 'extensions'; Status = 403; Code = 'AuthorizationFailed'; Id = 'probe-arc-extensions'; Reason = 'role' }
        @{ Case = 'a Defender plan read that is denied (403)'; Key = 'pricings'; Status = 403; Code = 'AuthorizationFailed'; Id = 'probe-defender-plan'; Reason = 'role' }
        @{ Case = 'a vault query that is denied (403)'; Key = 'vault'; Status = 403; Code = 'AuthorizationFailed'; Id = 'vault-protection'; Reason = 'role' }
        @{ Case = 'a vault query that fails (500)'; Key = 'vault'; Status = 500; Code = 'InternalServerError'; Id = 'vault-protection'; Reason = 'engine-error' }
        @{ Case = 'an SCVMM and Arc SQL query that is denied (403)'; Key = 'scvmm'; Status = 403; Code = 'AuthorizationFailed'; Id = 'probe-scvmm-arcsql'; Reason = 'role' }
        @{ Case = 'an Azure Local query that is denied (403)'; Key = 'azurelocal'; Status = 403; Code = 'AuthorizationFailed'; Id = 'probe-azure-local'; Reason = 'role' }
        @{ Case = 'an ExpressRoute query that is denied (403)'; Key = 'expressroute'; Status = 403; Code = 'AuthorizationFailed'; Id = 'network-expressroute'; Reason = 'role' }
        @{ Case = 'a VPN query that is denied (403)'; Key = 'vpn'; Status = 403; Code = 'AuthorizationFailed'; Id = 'network-vpn'; Reason = 'role' }
    ) {
        $mock = New-ConnectMock -Route (Get-AzureRoute -Change @{ $Key = @{ Status = $Status; Code = $Code } })
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.state | Should -BeExactly 'read'
        $found = @(Get-CheckById -Half $half -Id $Id)
        $found.Count | Should -Be 1
        $found[0].state | Should -BeExactly 'unavailable'
        $found[0].reason | Should -BeExactly $Reason
        $expectedCalls = if ($Key -ceq 'machine') { 14 } else { 15 }
        @($mock.Calls).Count | Should -Be $expectedCalls -Because 'only a machine that was not read stops the read of its extensions'
        Assert-NoWriteCall -Mock $mock
    }

    It 'reads a machine that Azure does not know (<Code>) as arc.state absent, with no error, and skips its extensions' -ForEach @(
        @{ Status = 404; Code = 'ResourceNotFound' }
        @{ Status = 404; Code = 'ResourceGroupNotFound' }
        @{ Status = 404; Code = 'NoRegisteredProviderFound' }
        @{ Status = 409; Code = 'MissingSubscriptionRegistration' }
    ) {
        $mock = New-ConnectMock -Route (Get-AzureRoute -Change @{ machine = @{ Status = $Status; Code = $Code } })
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.arc.state | Should -BeExactly 'absent'
        $half.arc.agentVersion | Should -BeNull
        $half.arc.gatewayId | Should -BeNull
        $half.arc.resourceId | Should -BeNull
        @(Get-CheckById -Half $half -Id 'probe-arc').Count | Should -Be 0
        @($mock.Calls).Count | Should -Be 14
        @($mock.Calls | Where-Object { $_.Url -like '*/extensions?*' }).Count | Should -Be 0
    }

    It 'reads the machine <Case> as <State>' -ForEach @(
        @{ Case = 'of the disconnected fixture'; Fixture = 'synthetic-arm-machine-disconnected.json'; State = 'disconnected'; Gateway = $null }
        @{ Case = 'of the connected fixture'; Fixture = 'synthetic-arm-machine-connected.json'; State = 'connected'; Gateway = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/gateways/gateway-example' }
    ) {
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ machine = @{ Json = (Get-FixtureText -Name $Fixture) } }))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.arc.state | Should -BeExactly $State
        $half.arc.resourceId | Should -BeExactly $script:MachineId
        if ($null -eq $Gateway) { $half.arc.gatewayId | Should -BeNull } else { $half.arc.gatewayId | Should -BeExactly $Gateway }
    }

    It 'reads the machine answer <Answer> as the check probe-arc unavailable(engine-error) and an arc.state that is null' -ForEach @(
        @{ Answer = '{"properties":{}}' }
        @{ Answer = '{"properties":{"status":5}}' }
        @{ Answer = '{"properties":{"status":"  "}}' }
        @{ Answer = '{}' }
    ) {
        $mock = New-ConnectMock -Route (Get-AzureRoute -Change @{ machine = @{ Json = $Answer } })
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.arc.state | Should -BeNull
        $arcCheck = @(Get-CheckById -Half $half -Id 'probe-arc')
        $arcCheck.Count | Should -Be 1
        $arcCheck[0].reason | Should -BeExactly 'engine-error'
        @($mock.Calls).Count | Should -Be 14
    }

    It 'reads the Defender plan <Plan> with the extensions <Extension> as <State>' -ForEach @(
        @{ Plan = 'Standard'; Extension = 'with MDE.Windows'; Names = @('MDE.Windows'); Tier = 'Standard'; State = 'enabled' }
        @{ Plan = 'Free, which wins over the extension'; Extension = 'with MDE.Windows'; Names = @('MDE.Windows'); Tier = 'Free'; State = 'not-enabled' }
        @{ Plan = 'Standard'; Extension = 'with no MDE extension'; Names = @('AzureMonitorWindowsAgent'); Tier = 'Standard'; State = 'enabled' }
        @{ Plan = 'a number'; Extension = 'with MDE.Linux'; Names = @('MDE.Linux'); Tier = 5; State = 'enabled' }
        @{ Plan = 'a number'; Extension = 'with no MDE extension'; Names = @('AzureMonitorWindowsAgent'); Tier = 5; State = 'unknown' }
        @{ Plan = 'a number'; Extension = 'with mde.windows in lower case'; Names = @('mde.windows'); Tier = 5; State = 'unknown' }
        @{ Plan = 'a number'; Extension = 'with no extension at all'; Names = @(); Tier = 5; State = 'unknown' }
    ) {
        $extensions = @{ value = @($Names | ForEach-Object { @{ name = $_; properties = @{ provisioningState = 'Succeeded' } } }) }
        $pricing = @{ value = @(@{ name = 'VirtualMachines'; properties = @{ pricingTier = $Tier } }) }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ extensions = @{ Body = $extensions }; pricings = @{ Body = $pricing } }))
        (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId).defender.state | Should -BeExactly $State
    }

    It 'reads Defender as unknown when the plan list holds no VirtualMachines plan and no MDE extension, and from the extension when the plan list cannot be read' {
        $other = @{ value = @(@{ name = 'Containers'; properties = @{ pricingTier = 'Standard' } }) }
        $noMde = @{ value = @(@{ name = 'AzureMonitorWindowsAgent'; properties = @{} }) }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ pricings = @{ Body = $other }; extensions = @{ Body = $noMde } }))
        (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId).defender.state | Should -BeExactly 'unknown'

        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ pricings = @{ Status = 403; Code = 'AuthorizationFailed' } }))
        (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId).defender.state | Should -BeExactly 'enabled'

        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ pricings = @{ Status = 403; Code = 'AuthorizationFailed' }; extensions = @{ Body = $noMde } }))
        (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId).defender.state | Should -BeExactly 'unknown'
    }

    It 'matches the protected item of the vault to the machine: <Case>' -ForEach @(
        @{ Case = 'by the friendly name'; Item = @{ friendlyName = 'host-example'; containerName = 'other'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = '2026-11-09T02:00:00Z' }; Hit = $true }
        @{ Case = 'by the friendly name in capitals'; Item = @{ friendlyName = 'HOST-EXAMPLE'; containerName = 'other'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = '2026-11-09T02:00:00Z' }; Hit = $true }
        @{ Case = 'by a container name that starts with the name and a semicolon'; Item = @{ friendlyName = 'other'; containerName = 'host-example;rg-example;x'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = '2026-11-09T02:00:00Z' }; Hit = $true }
        @{ Case = 'by a container name that is the name'; Item = @{ friendlyName = 'other'; containerName = 'host-example'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = '2026-11-09T02:00:00Z' }; Hit = $true }
        @{ Case = 'not by a longer name that starts with it'; Item = @{ friendlyName = 'host-example-2'; containerName = 'host-example-2;rg;x'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = '2026-11-09T02:00:00Z' }; Hit = $false }
        @{ Case = 'not by a name that ends with it'; Item = @{ friendlyName = 'my-host-example'; containerName = 'my-host-example'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = '2026-11-09T02:00:00Z' }; Hit = $false }
    ) {
        $answer = @{ count = 1; data = @($Item); facets = @(); resultTruncated = 'false'; totalRecords = 1 }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ vault = @{ Body = $answer } }))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $check = @(Get-CheckById -Half $half -Id 'vault-protection')
        $check.Count | Should -Be 1
        if ($Hit) {
            $check[0].state | Should -BeExactly 'pass'
            $half.backup.mars.registered | Should -BeTrue
            $half.backup.mars.vaultId | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example'
        }
        else {
            $check[0].state | Should -BeExactly 'fail'
            $check[0].reason | Should -BeExactly 'no-vault-item'
            $half.backup.mars.registered | Should -BeNull
            $half.backup.mars.vaultId | Should -BeNull
            $half.backup.mars.lastBackupAt | Should -BeNull
        }
    }

    It 'reads the last backup time <Time> of a protected item as <Expected>' -ForEach @(
        @{ Time = '2026-11-09T02:00:00Z'; Expected = '2026-11-09T02:00:00Z' }
        @{ Time = '2026-11-09T02:00:00.1234567Z'; Expected = '2026-11-09T02:00:00Z' }
        @{ Time = '2026-11-09T03:00:00+01:00'; Expected = '2026-11-09T02:00:00Z' }
        @{ Time = '2026-11-09T02:00:00'; Expected = $null }
        @{ Time = 'yesterday'; Expected = $null }
        @{ Time = ''; Expected = $null }
        @{ Time = $null; Expected = $null }
    ) {
        $item = @{ friendlyName = 'host-example'; containerName = 'c'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/backupFabrics/Azure/protectionContainers/c/protectedItems/i'; lastBackupTime = $Time }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ vault = @{ Body = @{ count = 1; data = @($item); resultTruncated = 'false' } } }))
        $last = (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId).backup.mars.lastBackupAt
        if ($null -eq $Expected) { $last | Should -BeNull } else { $last | Should -BeExactly $Expected }
    }

    It 'leaves vaultId null when the id of the item has no fabric, and reads an empty answer as fail(no-vault-item) and a truncated one as unavailable(timeout)' {
        $item = @{ friendlyName = 'host-example'; containerName = 'c'; id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example/other'; lastBackupTime = '2026-11-09T02:00:00Z' }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ vault = @{ Body = @{ count = 1; data = @($item); resultTruncated = 'false' } } }))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $half.backup.mars.vaultId | Should -BeNull
        $half.backup.mars.registered | Should -BeTrue

        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ vault = @{ Body = @{ count = 0; data = @(); resultTruncated = 'false' } } }))
        $check = @(Get-CheckById -Half (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId) -Id 'vault-protection')
        ('{0}:{1}' -f $check[0].state, $check[0].reason) | Should -BeExactly 'fail:no-vault-item'

        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ vault = @{ Body = @{ count = 0; data = @(); resultTruncated = 'true' } } }))
        $check = @(Get-CheckById -Half (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId) -Id 'vault-protection')
        ('{0}:{1}' -f $check[0].state, $check[0].reason) | Should -BeExactly 'unavailable:timeout'
    }

    It 'adds the limits <Limits> for the rows <Case>, each once and in the fixed order' -ForEach @(
        @{ Case = 'of the SCVMM and Arc SQL query that are both counted'; Rows = @(@{ type = 'microsoft.azurearcdata/sqlserverinstances'; count_ = 3 }, @{ type = 'microsoft.scvmm/vmmservers'; count_ = 1 }); Azure = 0; Limits = 'scvmm-onboarding-ended,arc-sql-not-vaulted' }
        @{ Case = 'of the SCVMM query alone'; Rows = @(@{ type = 'microsoft.scvmm/vmmservers'; count_ = 2 }); Azure = 0; Limits = 'scvmm-onboarding-ended' }
        @{ Case = 'of the Arc SQL query alone'; Rows = @(@{ type = 'microsoft.azurearcdata/sqlserverinstances'; count_ = 1 }); Azure = 0; Limits = 'arc-sql-not-vaulted' }
        @{ Case = 'with a type in other letter case'; Rows = @(@{ type = 'Microsoft.SCVMM/vmmServers'; count_ = 1 }); Azure = 0; Limits = 'scvmm-onboarding-ended' }
        @{ Case = 'whose count is zero'; Rows = @(@{ type = 'microsoft.scvmm/vmmservers'; count_ = 0 }, @{ type = 'microsoft.azurearcdata/sqlserverinstances'; count_ = 0 }); Azure = 0; Limits = '' }
        @{ Case = 'whose count is text'; Rows = @(@{ type = 'microsoft.scvmm/vmmservers'; count_ = '2' }); Azure = 0; Limits = '' }
        @{ Case = 'of a query with no row'; Rows = @(); Azure = 0; Limits = '' }
        @{ Case = 'of an Azure Local cluster alone'; Rows = @(); Azure = 1; Limits = 'azure-local-mabs-route' }
        @{ Case = 'of two Azure Local clusters and an SCVMM server'; Rows = @(@{ type = 'microsoft.scvmm/vmmservers'; count_ = 1 }); Azure = 2; Limits = 'scvmm-onboarding-ended,azure-local-mabs-route' }
    ) {
        $clusters = @()
        if ($Azure -gt 0) { $clusters = @(1..$Azure | ForEach-Object { @{ id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.AzureStackHCI/clusters/c$_"; name = "c$_" } }) }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ scvmm = @{ Body = @{ count = @($Rows).Count; data = @($Rows); resultTruncated = 'false' } }; azurelocal = @{ Body = @{ count = $clusters.Count; data = $clusters; resultTruncated = 'false' } } }))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        (@($half.limits) -join ',') | Should -BeExactly $Limits
        @($half.connectivity.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
    }

    It 'reads the ExpressRoute circuits <Case> as <Expected>' -ForEach @(
        @{ Case = 'of the fixture (enabled and provisioned)'; Body = $null; Expected = 'network-expressroute:pass:' }
        @{ Case = 'when there is none'; Body = @{ count = 0; data = @(); resultTruncated = 'false' }; Expected = 'network-expressroute:not-applicable:none-found' }
        @{ Case = 'when the circuit is enabled and not provisioned'; Body = @{ count = 1; data = @(@{ name = 'c'; properties = @{ circuitProvisioningState = 'Enabled'; serviceProviderProvisioningState = 'NotProvisioned' } }); resultTruncated = 'false' }; Expected = 'network-expressroute:fail:not-provisioned' }
        @{ Case = 'when the circuit is provisioned and not enabled'; Body = @{ count = 1; data = @(@{ name = 'c'; properties = @{ circuitProvisioningState = 'Disabled'; serviceProviderProvisioningState = 'Provisioned' } }); resultTruncated = 'false' }; Expected = 'network-expressroute:fail:not-provisioned' }
        @{ Case = 'when one of two circuits is healthy'; Body = @{ count = 2; data = @(@{ name = 'a'; properties = @{ circuitProvisioningState = 'Disabled'; serviceProviderProvisioningState = 'NotProvisioned' } }, @{ name = 'b'; properties = @{ circuitProvisioningState = 'Enabled'; serviceProviderProvisioningState = 'Provisioned' } }); resultTruncated = 'false' }; Expected = 'network-expressroute:pass:' }
        @{ Case = 'when the answer is cut and has no circuit'; Body = @{ count = 0; data = @(); resultTruncated = 'true' }; Expected = 'network-expressroute:unavailable:timeout' }
        @{ Case = 'when the answer is cut and no circuit is healthy'; Body = @{ count = 1; data = @(@{ name = 'c'; properties = @{ circuitProvisioningState = 'Disabled'; serviceProviderProvisioningState = 'NotProvisioned' } }); resultTruncated = 'true' }; Expected = 'network-expressroute:unavailable:timeout' }
        @{ Case = 'when the answer is cut and a circuit is healthy'; Body = @{ count = 1; data = @(@{ name = 'c'; properties = @{ circuitProvisioningState = 'Enabled'; serviceProviderProvisioningState = 'Provisioned' } }); resultTruncated = 'true' }; Expected = 'network-expressroute:pass:' }
    ) {
        $change = @{}
        if ($null -ne $Body) { $change['expressroute'] = @{ Body = $Body } }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change $change))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $found = @(Get-CheckById -Half $half -Id 'network-expressroute')
        $found.Count | Should -Be 1
        ('{0}:{1}:{2}' -f $found[0].id, $found[0].state, $found[0].reason) | Should -BeExactly $Expected
    }

    It 'reads the VPN connections <Case> as <Expected>' -ForEach @(
        @{ Case = 'of the fixture (one connected, one not)'; Body = $null; Expected = 'network-vpn:pass:' }
        @{ Case = 'when there is none'; Body = @{ count = 0; data = @(); resultTruncated = 'false' }; Expected = 'network-vpn:not-applicable:none-found' }
        @{ Case = 'when none is connected'; Body = @{ count = 1; data = @(@{ name = 'a'; properties = @{ connectionStatus = 'NotConnected' } }); resultTruncated = 'false' }; Expected = 'network-vpn:fail:not-connected' }
        @{ Case = 'when the status is in other letter case'; Body = @{ count = 1; data = @(@{ name = 'a'; properties = @{ connectionStatus = 'connected' } }); resultTruncated = 'false' }; Expected = 'network-vpn:fail:not-connected' }
        @{ Case = 'when the answer is cut and has no connection'; Body = @{ count = 0; data = @(); resultTruncated = 'true' }; Expected = 'network-vpn:unavailable:timeout' }
        @{ Case = 'when the answer is cut and none is connected'; Body = @{ count = 1; data = @(@{ name = 'a'; properties = @{ connectionStatus = 'Unknown' } }); resultTruncated = 'true' }; Expected = 'network-vpn:unavailable:timeout' }
        @{ Case = 'when the answer is cut and one is connected'; Body = @{ count = 1; data = @(@{ name = 'a'; properties = @{ connectionStatus = 'Connected' } }); resultTruncated = 'true' }; Expected = 'network-vpn:pass:' }
    ) {
        $change = @{}
        if ($null -ne $Body) { $change['vpn'] = @{ Body = $Body } }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change $change))
        $found = @(Get-CheckById -Half (Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId) -Id 'network-vpn')
        $found.Count | Should -Be 1
        ('{0}:{1}:{2}' -f $found[0].id, $found[0].state, $found[0].reason) | Should -BeExactly $Expected
    }

    It 'reads a cut answer of the SCVMM and Azure Local queries as unavailable(timeout) and never as an absence' {
        $cut = @{ count = 0; data = @(); resultTruncated = 'true' }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ scvmm = @{ Body = $cut }; azurelocal = @{ Body = $cut } }))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        (@(Get-CheckById -Half $half -Id 'probe-scvmm-arcsql')[0]).reason | Should -BeExactly 'timeout'
        (@(Get-CheckById -Half $half -Id 'probe-azure-local')[0]).reason | Should -BeExactly 'timeout'
        @($half.limits).Count | Should -Be 0
    }

    It 'refuses every call once the deadline of the context has passed: every check is unavailable(timeout), nothing is sent and nothing throws' {
        $mock = New-ConnectMock -Route (Get-AzureRoute)
        $expired = [pscustomobject]@{ RunId = 'connect-test'; SubscriptionId = $script:SecondSubscription; DeadlineUtc = [datetime]::UtcNow.AddMinutes(-5) }
        $half = Invoke-ConnectAzureProbe -Context $expired -MachineResourceId $script:MachineId
        $half.state | Should -BeExactly 'read'
        @($mock.Calls).Count | Should -Be 0
        ConvertTo-CheckText -Half $half | Should -BeExactly 'provider-microsoft-hybridcompute:unavailable:timeout|provider-microsoft-recoveryservices:unavailable:timeout|provider-microsoft-security:unavailable:timeout|provider-microsoft-azurestackhci:unavailable:timeout|provider-microsoft-scvmm:unavailable:timeout|provider-microsoft-azurearcdata:unavailable:timeout|provider-microsoft-network:unavailable:timeout|probe-arc:unavailable:timeout|probe-defender-plan:unavailable:timeout|vault-protection:unavailable:timeout|probe-scvmm-arcsql:unavailable:timeout|probe-azure-local:unavailable:timeout|network-expressroute:unavailable:timeout|network-vpn:unavailable:timeout'
        $half.arc.state | Should -BeNull
        $half.defender.state | Should -BeExactly 'unknown'
    }

    It 'redacts a secret in the answer of the machine read' {
        $canary = New-SecretSample -Kind 'jwt'
        $machine = @{ id = $script:MachineId; name = 'host-example'; properties = @{ status = 'Connected'; agentVersion = "1.0 $canary"; gatewayResourceId = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/gateways/$canary" } }
        [void](New-ConnectMock -Route (Get-AzureRoute -Change @{ machine = @{ Body = $machine } }))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        (ConvertTo-Json -InputObject $half -Depth 10) | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
    }

    It 'makes the Azure half valid under the schema once it is merged with a host' {
        [void](New-ConnectMock -Route (Get-AzureRoute))
        $half = Invoke-ConnectAzureProbe -Context $script:Context -MachineResourceId $script:MachineId
        $report = Merge-ConnectDiscoveryReport -HostHalf $null -AzureHalf $half
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }
}

Describe 'Merge-ConnectDiscoveryReport' {

    BeforeAll {
        $script:Fixed = [datetime]::new(2026, 11, 10, 9, 5, 0, [System.DateTimeKind]::Utc)
        $script:VaultId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.RecoveryServices/vaults/vault-example'
        $script:OtherMachineId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/other-example'
    }

    It 'turns a host half alone into a host report that is partial for the reason customer-config (the host-only case)' {
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $null -GeneratedAt $script:Fixed
        (@($report.Keys) -join ',') | Should -BeExactly 'schemaVersion,generatedAt,host,arc,connectivity,backup,defender,sources,limits,coverage'
        $report.schemaVersion | Should -BeExactly '2.0.0'
        $report.generatedAt | Should -BeExactly '2026-11-10T09:05:00Z'
        $report.coverage.state | Should -BeExactly 'partial'
        $report.coverage.reason | Should -BeExactly 'customer-config'
        $report.coverage.scope | Should -BeExactly 'host'
        $report.host.os | Should -BeExactly 'windows'
        $report.host.isServerCore | Should -BeFalse
        $report.arc.resourceId | Should -BeExactly $script:MachineId
        $report.sources.Count | Should -Be 1
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'turns an Azure half alone into a report with a host of nulls and no sources, partial for the reason customer-config' {
        $azure = New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ backup = [ordered]@{ mars = [ordered]@{ registered = $true; vaultId = $script:VaultId; lastBackupAt = '2026-11-09T02:00:00Z' } } }
        $report = Merge-ConnectDiscoveryReport -HostHalf $null -AzureHalf $azure -GeneratedAt $script:Fixed
        foreach ($name in @('os', 'osVersion', 'architecture', 'role', 'hypervisor', 'isServerCore')) { $report.host[$name] | Should -BeNull -Because "host.$name" }
        $report.sources.Count | Should -Be 0
        $report.backup.mars.installed | Should -BeNull
        $report.backup.mars.version | Should -BeNull
        $report.backup.mars.registered | Should -BeTrue
        $report.backup.mars.vaultId | Should -BeExactly $script:VaultId
        $report.backup.mabs.installed | Should -BeNull
        $report.coverage.state | Should -BeExactly 'partial'
        $report.coverage.reason | Should -BeExactly 'customer-config'
        $report.coverage.scope | Should -BeExactly 'azure'
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'turns two halves with no unavailable check into a complete report of scope both, with no reason' {
        $azure = New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ connectivity = [ordered]@{ checks = @((New-TestCheck -Id 'provider-microsoft-hybridcompute' -State 'pass')) } }
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $azure -GeneratedAt $script:Fixed
        $report.coverage.state | Should -BeExactly 'complete'
        $report.coverage.reason | Should -BeNull
        $report.coverage.scope | Should -BeExactly 'both'
        (@($report.connectivity.checks | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'endpoint-a-example,provider-microsoft-hybridcompute'
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'works the coverage of two halves out from the checks, host checks first: <Case>' -ForEach @(
        @{ Case = 'a host check unavailable(role) comes before an Azure check unavailable(timeout)'; HostChecks = 'probe-os:unavailable:role'; AzureChecks = 'probe-arc:unavailable:timeout'; State = 'partial'; Reason = 'role' }
        @{ Case = 'only an Azure check is unavailable(timeout)'; HostChecks = 'endpoint-a:pass:'; AzureChecks = 'probe-arc:unavailable:timeout'; State = 'partial'; Reason = 'timeout' }
        @{ Case = 'only a host check is unavailable(customer-config)'; HostChecks = 'probe-x:unavailable:customer-config'; AzureChecks = 'provider-microsoft-network:pass:'; State = 'partial'; Reason = 'customer-config' }
        @{ Case = 'two host checks are unavailable and the first one decides'; HostChecks = 'probe-a:unavailable:timeout|probe-b:unavailable:role'; AzureChecks = 'provider-microsoft-network:pass:'; State = 'partial'; Reason = 'timeout' }
        @{ Case = 'a failed check lowers nothing'; HostChecks = 'endpoint-a:fail:unreachable'; AzureChecks = 'provider-microsoft-scvmm:fail:not-registered'; State = 'complete'; Reason = $null }
        @{ Case = 'a check that is not applicable lowers nothing'; HostChecks = 'endpoint-gateway-set:not-applicable:no-gateway'; AzureChecks = 'network-vpn:not-applicable:none-found'; State = 'complete'; Reason = $null }
        @{ Case = 'the check probe-mabs that found no MABS server lowers nothing'; HostChecks = 'endpoint-a:pass:|probe-mabs:not-applicable:none-found'; AzureChecks = 'provider-microsoft-network:pass:'; State = 'complete'; Reason = $null }
        @{ Case = 'the check probe-mabs that threw is unavailable(engine-error)'; HostChecks = 'endpoint-a:pass:|probe-mabs:unavailable:engine-error'; AzureChecks = 'provider-microsoft-network:pass:'; State = 'partial'; Reason = 'engine-error' }
        @{ Case = 'an unavailable check with an empty reason is engine-error'; HostChecks = 'probe-x:unavailable:'; AzureChecks = 'provider-microsoft-network:pass:'; State = 'partial'; Reason = 'engine-error' }
        @{ Case = 'an unavailable check with a reason that is no token is engine-error'; HostChecks = 'endpoint-a:pass:'; AzureChecks = 'probe-x:unavailable:Not A Token'; State = 'partial'; Reason = 'engine-error' }
        @{ Case = 'no check at all'; HostChecks = ''; AzureChecks = ''; State = 'complete'; Reason = $null }
    ) {
        $hostChecks = ConvertFrom-CheckText -Text $HostChecks
        $azureChecks = ConvertFrom-CheckText -Text $AzureChecks
        $hostHalf = New-TestHalf -Override @{ connectivity = [ordered]@{ checks = $hostChecks } }
        $azureHalf = New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ connectivity = [ordered]@{ checks = $azureChecks } }
        $report = Merge-ConnectDiscoveryReport -HostHalf $hostHalf -AzureHalf $azureHalf -GeneratedAt $script:Fixed
        $report.coverage.state | Should -BeExactly $State
        if ($null -eq $Reason) { $report.coverage.reason | Should -BeNull } else { $report.coverage.reason | Should -BeExactly $Reason }
        $report.coverage.scope | Should -BeExactly 'both'
        foreach ($row in @($report.connectivity.checks | Where-Object { $_.state -ceq 'unavailable' })) { $row.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$' -Because 'an unavailable check always has a token reason' }
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'leaves the check probe-azure and the reason of an Azure half that was unavailable(<Reason>), and reports the host alone' -ForEach @(
        @{ Reason = 'customer-config' }
        @{ Reason = 'role' }
        @{ Reason = 'timeout' }
        @{ Reason = 'engine-error' }
    ) {
        $azure = New-TestHalf -Half 'azure' -State 'unavailable' -Reason $Reason -Omit @('host', 'sources') -Override @{
            arc          = [ordered]@{ state = $null; agentVersion = $null; gatewayId = $null; resourceId = $null }
            connectivity = [ordered]@{ checks = @((New-TestCheck -Id 'probe-azure' -State 'unavailable' -Reason $Reason)) }
            backup       = [ordered]@{ mars = [ordered]@{ registered = $null; vaultId = $null; lastBackupAt = $null } }
            defender     = [ordered]@{ state = 'unknown' }
        }
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $azure -GeneratedAt $script:Fixed
        $report.coverage.scope | Should -BeExactly 'host'
        $report.coverage.state | Should -BeExactly 'partial'
        $report.coverage.reason | Should -BeExactly $Reason
        $left = @($report.connectivity.checks | Where-Object { $_.id -ceq 'probe-azure' })
        $left.Count | Should -Be 1
        $left[0].state | Should -BeExactly 'unavailable'
        $left[0].reason | Should -BeExactly $Reason
        $report.arc.state | Should -BeExactly 'connected' -Because 'the unavailable half contributes nothing, so the host decides'
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'refuses to report when no half was read: <Case>' -ForEach @(
        @{ Case = 'two nulls'; HostKind = 'none'; AzureKind = 'none' }
        @{ Case = 'an unavailable host half and no Azure half'; HostKind = 'unavailable'; AzureKind = 'none' }
        @{ Case = 'no host half and an unavailable Azure half'; HostKind = 'none'; AzureKind = 'unavailable' }
        @{ Case = 'two unavailable halves'; HostKind = 'unavailable'; AzureKind = 'unavailable' }
    ) {
        $hostHalf = if ($HostKind -ceq 'unavailable') { New-TestHalf -State 'unavailable' -Reason 'customer-config' } else { $null }
        $azureHalf = if ($AzureKind -ceq 'unavailable') { New-TestHalf -Half 'azure' -State 'unavailable' -Reason 'role' -Omit @('host', 'sources') } else { $null }
        { Merge-ConnectDiscoveryReport -HostHalf $hostHalf -AzureHalf $azureHalf } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'merges the state of the Arc agent: the host says <FromHost>, Azure says <FromAzure>, the report says <Expected>' -ForEach @(
        @{ FromHost = 'connected'; FromAzure = 'connected'; Expected = 'connected' }
        @{ FromHost = 'disconnected'; FromAzure = 'disconnected'; Expected = 'disconnected' }
        @{ FromHost = 'absent'; FromAzure = 'absent'; Expected = 'absent' }
        @{ FromHost = 'connected'; FromAzure = 'disconnected'; Expected = 'disconnected' }
        @{ FromHost = 'absent'; FromAzure = 'connected'; Expected = 'disconnected' }
        @{ FromHost = 'connected'; FromAzure = 'absent'; Expected = 'disconnected' }
        @{ FromHost = $null; FromAzure = 'connected'; Expected = 'connected' }
        @{ FromHost = 'disconnected'; FromAzure = $null; Expected = 'disconnected' }
        @{ FromHost = $null; FromAzure = 'absent'; Expected = 'absent' }
        @{ FromHost = ''; FromAzure = 'connected'; Expected = 'connected' }
        @{ FromHost = $null; FromAzure = $null; Expected = $null }
    ) {
        $merged = InModuleScope ConnectDiscovery -Parameters @{ A = $FromHost; B = $FromAzure } -ScriptBlock { Merge-ConnectArcState -HostState $A -AzureState $B }
        if ($null -eq $Expected) { $merged | Should -BeNull } else { $merged | Should -BeExactly $Expected }
    }

    It 'merges the state of Defender: the host says <FromHost>, Azure says <FromAzure>, the report says <Expected>' -ForEach @(
        @{ FromHost = 'enabled'; FromAzure = 'enabled'; Expected = 'enabled' }
        @{ FromHost = 'enabled'; FromAzure = 'not-enabled'; Expected = 'not-enabled' }
        @{ FromHost = 'not-enabled'; FromAzure = 'enabled'; Expected = 'not-enabled' }
        @{ FromHost = 'not-enabled'; FromAzure = 'not-enabled'; Expected = 'not-enabled' }
        @{ FromHost = 'enabled'; FromAzure = 'unknown'; Expected = 'enabled' }
        @{ FromHost = 'unknown'; FromAzure = 'enabled'; Expected = 'enabled' }
        @{ FromHost = 'unknown'; FromAzure = 'not-enabled'; Expected = 'not-enabled' }
        @{ FromHost = 'unknown'; FromAzure = 'unknown'; Expected = 'unknown' }
        @{ FromHost = $null; FromAzure = $null; Expected = 'unknown' }
        @{ FromHost = 'bogus'; FromAzure = 'enabled'; Expected = 'enabled' }
        @{ FromHost = 'Enabled'; FromAzure = 'Enabled'; Expected = 'unknown' }
    ) {
        $merged = InModuleScope ConnectDiscovery -Parameters @{ A = $FromHost; B = $FromAzure } -ScriptBlock { Merge-ConnectDefenderState -HostState $A -AzureState $B }
        $merged | Should -BeExactly $Expected
    }

    It 'takes the Azure value first and the host value next for agentVersion, gatewayId and resourceId, and null when neither has one' {
        $hostArc = [ordered]@{ state = 'connected'; agentVersion = '1.0.0.0'; gatewayId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/gateways/gateway-host'; resourceId = $script:OtherMachineId }
        $azureArc = [ordered]@{ state = 'connected'; agentVersion = '2.0.0.0'; gatewayId = $null; resourceId = $script:MachineId }
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ arc = $hostArc }) -AzureHalf (New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ arc = $azureArc }) -GeneratedAt $script:Fixed
        $report.arc.agentVersion | Should -BeExactly '2.0.0.0'
        $report.arc.resourceId | Should -BeExactly $script:MachineId
        $report.arc.gatewayId | Should -BeExactly $hostArc.gatewayId

        $nothing = [ordered]@{ state = $null; agentVersion = $null; gatewayId = $null; resourceId = $null }
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ arc = $nothing }) -AzureHalf (New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ arc = $nothing }) -GeneratedAt $script:Fixed
        $report.arc.state | Should -BeNull
        $report.arc.agentVersion | Should -BeNull
        $report.arc.gatewayId | Should -BeNull
        $report.arc.resourceId | Should -BeNull
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'fills the MARS members that the host did not read from Azure, and keeps what the host read: <Case>' -ForEach @(
        @{ Case = 'the host read nothing'; HostRegistered = $null; HostVault = $null; HostLast = $null; Registered = $true; Vault = 'AZURE'; Last = '2026-11-09T02:00:00Z' }
        @{ Case = 'the host read a registration of false and a time'; HostRegistered = $false; HostVault = $null; HostLast = '2026-11-08T00:00:00Z'; Registered = $false; Vault = 'AZURE'; Last = '2026-11-08T00:00:00Z' }
        @{ Case = 'the host read everything'; HostRegistered = $true; HostVault = 'HOST'; HostLast = '2026-11-07T00:00:00Z'; Registered = $true; Vault = 'HOST'; Last = '2026-11-07T00:00:00Z' }
    ) {
        $hostVaultId = if ($HostVault -ceq 'HOST') { $script:VaultId + '-host' } else { $null }
        $azureVault = $script:VaultId
        $mars = [ordered]@{ installed = $true; version = '2.0'; registered = $HostRegistered; vaultId = $hostVaultId; lastBackupAt = $HostLast }
        $azure = New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ backup = [ordered]@{ mars = [ordered]@{ registered = $true; vaultId = $azureVault; lastBackupAt = '2026-11-09T02:00:00Z' } } }
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ backup = [ordered]@{ mars = $mars; mabs = [ordered]@{ installed = $true; version = '5.0' } } }) -AzureHalf $azure -GeneratedAt $script:Fixed
        $report.backup.mars.installed | Should -BeTrue
        $report.backup.mars.version | Should -BeExactly '2.0'
        $report.backup.mars.registered | Should -Be $Registered
        $report.backup.mars.vaultId | Should -BeExactly $(if ($Vault -ceq 'HOST') { $script:VaultId + '-host' } else { $script:VaultId })
        $report.backup.mars.lastBackupAt | Should -BeExactly $Last
        $report.backup.mabs.installed | Should -BeTrue
        $report.backup.mabs.version | Should -BeExactly '5.0'
    }

    It 'lists the limits of both halves once each and in the fixed order, and drops an id that is not one of the three: <Case>' -ForEach @(
        @{ Case = 'strings of the Azure half in the wrong order'; HostLimits = @(); AzureLimits = @('arc-sql-not-vaulted', 'scvmm-onboarding-ended'); Expected = 'scvmm-onboarding-ended,arc-sql-not-vaulted' }
        @{ Case = 'objects of a host report and a string of Azure that repeat one id'; HostLimits = @(@{ id = 'azure-local-mabs-route' }); AzureLimits = @('azure-local-mabs-route'); Expected = 'azure-local-mabs-route' }
        @{ Case = 'an id that no list names'; HostLimits = @(@{ id = 'made-up' }); AzureLimits = @('made-up-too'); Expected = '' }
        @{ Case = 'all three from both halves'; HostLimits = @(@{ id = 'azure-local-mabs-route' }, @{ id = 'scvmm-onboarding-ended' }); AzureLimits = @('arc-sql-not-vaulted'); Expected = 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route' }
        @{ Case = 'no limit'; HostLimits = @(); AzureLimits = @(); Expected = '' }
    ) {
        $hostHalf = New-TestHalf -Override @{ limits = @($HostLimits | ForEach-Object { [pscustomobject]$_ }) }
        $azureHalf = New-TestHalf -Half 'azure' -Omit @('host', 'sources') -Override @{ limits = $AzureLimits }
        $report = Merge-ConnectDiscoveryReport -HostHalf $hostHalf -AzureHalf $azureHalf -GeneratedAt $script:Fixed
        (@($report.limits | ForEach-Object { $_.id }) -join ',') | Should -BeExactly $Expected
        foreach ($limit in @($report.limits)) { (@($limit.Keys) -join ',') | Should -BeExactly 'id' }
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'keeps the sources of the host half, with protocol and fileSystem only when it has them, and ignores the sources of an Azure half' {
        $sources = @(
            [pscustomobject]@{ kind = 'smb-share'; name = 'Synthetic-Share'; protocol = 'smb3' }
            [pscustomobject]@{ kind = 'windows-volume'; name = 'D:'; fileSystem = 'refs' }
            [pscustomobject]@{ kind = 'nfs-export'; name = 'export-example' }
        )
        $azure = New-TestHalf -Half 'azure' -Omit @('host') -Override @{ sources = @([pscustomobject]@{ kind = 'smb-share'; name = 'not-mine' }) }
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ sources = $sources }) -AzureHalf $azure -GeneratedAt $script:Fixed
        $report.sources.Count | Should -Be 3
        (@($report.sources | ForEach-Object { (@($_.Keys) -join ',') + '=' + $_.name }) -join ';') | Should -BeExactly 'kind,name,protocol=Synthetic-Share;kind,name,fileSystem=D:;kind,name=export-example'
    }

    It 'keeps 200 checks and cuts 201 to 200, in order, and the report stays valid' {
        $many = @(1..201 | ForEach-Object { New-TestCheck -Id "endpoint-n$_" -State 'pass' })
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ connectivity = [ordered]@{ checks = @($many | Select-Object -First 200) } }) -AzureHalf $null -GeneratedAt $script:Fixed
        $report.connectivity.checks.Count | Should -Be 200
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ connectivity = [ordered]@{ checks = $many } }) -AzureHalf $null -GeneratedAt $script:Fixed
        $report.connectivity.checks.Count | Should -Be 200
        $report.connectivity.checks[199].id | Should -BeExactly 'endpoint-n200'
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'keeps a reason that is text and redacts a secret in it' {
        $canary = New-SecretSample -Kind 'jwt'
        $checks = @((New-TestCheck -Id 'endpoint-a' -State 'fail' -Reason "blocked by $canary"), (New-TestCheck -Id 'endpoint-b' -State 'fail' -Reason ('x' * 250)))
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ connectivity = [ordered]@{ checks = $checks } }) -AzureHalf $null -GeneratedAt $script:Fixed
        (ConvertTo-Json -InputObject $report -Depth 10) | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
        $report.connectivity.checks[1].reason.Length | Should -BeLessOrEqual 200
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'writes generatedAt in UTC to the second, from a [datetime] of the kind <Kind>' -ForEach @(
        @{ Kind = 'Utc'; Expected = '2026-11-10T09:05:00Z' }
        @{ Kind = 'Local'; Expected = 'LOCAL' }
    ) {
        $stamp = [datetime]::SpecifyKind([datetime]'2026-11-10T09:05:00.789', [System.DateTimeKind]$Kind)
        $text = if ($Expected -ceq 'LOCAL') { $stamp.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) } else { $Expected }
        (Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $null -GeneratedAt $stamp).generatedAt | Should -BeExactly $text
    }

    It 'writes generatedAt as now when none is given' {
        $before = [datetime]::UtcNow.AddSeconds(-2)
        $text = (Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $null).generatedAt
        $after = [datetime]::UtcNow.AddSeconds(2)
        $text | Should -Match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
        $parsed = [datetime]::ParseExact($text, "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        $parsed | Should -BeGreaterOrEqual $before
        $parsed | Should -BeLessOrEqual $after
    }

    It 'reads the time <Case> as <Expected>' -ForEach @(
        @{ Case = 'text in UTC'; Value = '2026-11-09T02:00:00Z'; Expected = '2026-11-09T02:00:00Z' }
        @{ Case = 'text with seven fraction digits'; Value = '2026-11-09T02:00:00.1234567Z'; Expected = '2026-11-09T02:00:00Z' }
        @{ Case = 'text with one fraction digit'; Value = '2026-11-09T02:00:00.5Z'; Expected = '2026-11-09T02:00:00Z' }
        @{ Case = 'text with eight fraction digits'; Value = '2026-11-09T02:00:00.12345678Z'; Expected = $null }
        @{ Case = 'text with a positive offset'; Value = '2026-11-09T03:00:00+01:00'; Expected = '2026-11-09T02:00:00Z' }
        @{ Case = 'text with a negative offset'; Value = '2026-11-08T21:00:00-05:00'; Expected = '2026-11-09T02:00:00Z' }
        @{ Case = 'text with no zone'; Value = '2026-11-09T02:00:00'; Expected = $null }
        @{ Case = 'a date only'; Value = '2026-11-09'; Expected = $null }
        @{ Case = 'text with a space in place of the T'; Value = '2026-11-09 02:00:00Z'; Expected = $null }
        @{ Case = 'text with a trailing line feed'; Value = "2026-11-09T02:00:00Z`n"; Expected = $null }
        @{ Case = 'text with a month of 13'; Value = '2026-13-09T02:00:00Z'; Expected = $null }
        @{ Case = 'text that is not a time'; Value = 'yesterday'; Expected = $null }
        @{ Case = 'empty text'; Value = ''; Expected = $null }
        @{ Case = 'null'; Value = $null; Expected = $null }
        @{ Case = 'a number'; Value = 5; Expected = $null }
        @{ Case = 'a [datetime] of the kind Utc'; Value = [datetime]::new(2026, 11, 9, 2, 0, 0, [System.DateTimeKind]::Utc); Expected = '2026-11-09T02:00:00Z' }
        @{ Case = 'a [datetime] of the kind Unspecified'; Value = [datetime]::new(2026, 11, 9, 2, 0, 0, [System.DateTimeKind]::Unspecified); Expected = $null }
        @{ Case = 'a [datetimeoffset] of +01:00'; Value = [datetimeoffset]::new(2026, 11, 9, 3, 0, 0, [timespan]::FromHours(1)); Expected = '2026-11-09T02:00:00Z' }
    ) {
        $text = InModuleScope ConnectDiscovery -Parameters @{ Value = $Value } -ScriptBlock { ConvertTo-ConnectUtcText -Value $Value }
        if ($null -eq $Expected) { $text | Should -BeNull } else { $text | Should -BeExactly $Expected }
    }

    It 'converts a [datetime] of the kind Local to UTC' {
        $local = [datetime]::SpecifyKind([datetime]'2026-11-09T02:00:00', [System.DateTimeKind]::Local)
        $text = InModuleScope ConnectDiscovery -Parameters @{ Value = $local } -ScriptBlock { ConvertTo-ConnectUtcText -Value $Value }
        $text | Should -BeExactly $local.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }

    It 'writes the same text under the culture <Culture>' -ForEach @(
        @{ Culture = 'tr-TR' }
        @{ Culture = 'de-DE' }
        @{ Culture = 'ar-SA' }
        @{ Culture = 'th-TH' }
    ) {
        $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ backup = [ordered]@{ mars = [ordered]@{ installed = $true; version = '2.0'; registered = $true; vaultId = $null; lastBackupAt = [datetime]::new(2026, 11, 9, 2, 0, 0, [System.DateTimeKind]::Utc) }; mabs = [ordered]@{ installed = $null; version = $null } } }) -AzureHalf $null -GeneratedAt $script:Fixed
            $text = InModuleScope ConnectDiscovery -ScriptBlock { ConvertTo-ConnectUtcText -Value '2026-11-09T03:00:00.5+01:00' }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
        $report.generatedAt | Should -BeExactly '2026-11-10T09:05:00Z'
        $report.backup.mars.lastBackupAt | Should -BeExactly '2026-11-09T02:00:00Z'
        $text | Should -BeExactly '2026-11-09T02:00:00Z'
    }

    It 'writes a report with no partner key, no vendor name and no secret' {
        $azure = New-TestHalf -Half 'azure' -Omit @('host', 'sources')
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $azure -GeneratedAt $script:Fixed
        (ConvertTo-Json -InputObject $report -Depth 10) | Should -Not -Match '(?i)partner|Litware|Tailspin|Proseware|Wingtip|Fabrikam'
        (Test-ConnectSecretFree -InputObject $report).clean | Should -BeTrue
    }
}

Describe 'Test-ConnectDiscoveryReport' {

    It 'says valid for <File> and gives no error' -ForEach $script:GoodReportFile {
        $verdict = Test-ConnectDiscoveryReport -Report (Get-FixtureText -Name $File)
        $verdict.valid | Should -BeTrue
        @($verdict.errors).Count | Should -Be 0
    }

    It 'says not valid for <File> and names an error' -ForEach $script:BadReportFile {
        $verdict = Test-ConnectDiscoveryReport -Report (Get-FixtureText -Name $File)
        $verdict.valid | Should -BeFalse
        @($verdict.errors).Count | Should -BeGreaterThan 0
    }

    It 'reads a report that is an object, as the merge returns it' {
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf) -AzureHalf $null -GeneratedAt ([datetime]::new(2026, 11, 10, 9, 5, 0, [System.DateTimeKind]::Utc))
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'says not valid, with one error, for <Case>' -ForEach @(
        @{ Case = 'null'; Report = $null }
        @{ Case = 'an empty text'; Report = '' }
        @{ Case = 'a blank text'; Report = '   ' }
    ) {
        $verdict = Test-ConnectDiscoveryReport -Report $Report
        $verdict.valid | Should -BeFalse
        @($verdict.errors).Count | Should -Be 1
    }

    It 'says not valid for text that is not JSON, for an empty object and for an object with a member that the schema does not list' -ForEach @(
        @{ Report = 'not json' }
        @{ Report = '{}' }
        @{ Report = '[]' }
        @{ Report = '{"partnerDetected":true}' }
    ) {
        (Test-ConnectDiscoveryReport -Report $Report).valid | Should -BeFalse
    }

    It 'does not repeat a value of the report in its errors' {
        $canary = New-SecretSample -Kind 'jwt'
        $json = Edit-Json -Text (Get-FixtureText -Name 'synthetic-report-both-complete.json') -Edit { param($root) Set-JsonMember -Root $root -Pointer 'host.os' -Value $canary; Set-JsonMember -Root $root -Pointer 'schemaVersion' -Value $canary }
        $verdict = Test-ConnectDiscoveryReport -Report $json
        $verdict.valid | Should -BeFalse
        (@($verdict.errors) -join "`n") | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
    }

    It 'returns the errors as an array of strings' {
        $verdict = Test-ConnectDiscoveryReport -Report '{}'
        ($verdict.errors -is [string[]]) | Should -BeTrue
    }
}

Describe 'Read-ConnectHostReport' {

    It 'reads the synthetic host report as an object of scope host' {
        $path = New-HostReportFile -Name 'host.json'
        $report = Read-ConnectHostReport -Path $path
        $report.coverage.scope | Should -BeExactly 'host'
        $report.arc.resourceId | Should -BeExactly $script:MachineId
        $report.host.os | Should -BeExactly 'windows'
    }

    It 'reads a relative path, an upper-case extension and a file that starts with a byte order mark' {
        [void](New-HostReportFile -Name 'upper.JSON')
        Push-Location -LiteralPath $TestDrive
        try { (Read-ConnectHostReport -Path 'upper.JSON').coverage.scope | Should -BeExactly 'host' }
        finally { Pop-Location }
        $bom = Join-Path $TestDrive 'bom.json'
        [System.IO.File]::WriteAllText($bom, (Get-FixtureText -Name 'synthetic-report-host-only.json'), [System.Text.UTF8Encoding]::new($true))
        (Read-ConnectHostReport -Path $bom).coverage.scope | Should -BeExactly 'host'
    }

    It 'accepts a file of 262144 bytes and refuses one of 262145' {
        $text = Get-FixtureText -Name 'synthetic-report-host-only.json'
        $size = [System.Text.Encoding]::UTF8.GetByteCount($text)
        $edge = Join-Path $TestDrive 'edge.json'
        [System.IO.File]::WriteAllText($edge, $text + (' ' * (262144 - $size)))
        (Get-Item -LiteralPath $edge).Length | Should -Be 262144
        (Read-ConnectHostReport -Path $edge).coverage.scope | Should -BeExactly 'host'
        $over = Join-Path $TestDrive 'over.json'
        [System.IO.File]::WriteAllText($over, $text + (' ' * (262145 - $size)))
        { Read-ConnectHostReport -Path $over } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'refuses <Case> with ConnectConfigError, and the message names no path' -ForEach @(
        @{ Case = 'a null path'; Make = 'null' }
        @{ Case = 'an empty path'; Make = 'empty' }
        @{ Case = 'a blank path'; Make = 'blank' }
        @{ Case = 'a path that holds a character that a path cannot hold'; Make = 'nul' }
        @{ Case = 'a file that does not exist'; Make = 'missing' }
        @{ Case = 'a file that is not .json'; Make = 'extension' }
        @{ Case = 'a folder that is named like a report'; Make = 'folder' }
        @{ Case = 'text that is not JSON'; Make = 'notjson' }
        @{ Case = 'an empty JSON object'; Make = 'emptyobject' }
        @{ Case = 'a report of scope both'; Make = 'both' }
        @{ Case = 'a report with a partner key'; Make = 'partner' }
        @{ Case = 'a report with no schemaVersion'; Make = 'noversion' }
    ) {
        $secretName = 'name-that-must-not-appear'
        $path = switch ($Make) {
            'null' { $null }
            'empty' { '' }
            'blank' { '   ' }
            'nul' { $TestDrive + [System.IO.Path]::DirectorySeparatorChar + "$secretName`0.json" }
            'missing' { Join-Path $TestDrive "$secretName.json" }
            'extension' { New-HostReportFile -Name "$secretName.txt" }
            'folder' { $folder = Join-Path $TestDrive "$secretName.json"; [void][System.IO.Directory]::CreateDirectory($folder); $folder }
            'notjson' { $notJson = Join-Path $TestDrive "$secretName-text.json"; [System.IO.File]::WriteAllText($notJson, 'not json'); $notJson }
            'emptyobject' { $emptyObject = Join-Path $TestDrive "$secretName-empty.json"; [System.IO.File]::WriteAllText($emptyObject, '{}'); $emptyObject }
            'both' { New-HostReportFile -Name "$secretName-both.json" -Fixture 'synthetic-report-both-complete.json' }
            'partner' { New-HostReportFile -Name "$secretName-partner.json" -Fixture 'synthetic-bad-partner-key.json' }
            'noversion' { New-HostReportFile -Name "$secretName-noversion.json" -Fixture 'synthetic-bad-no-schema-version.json' }
        }
        $caught = $null
        try { [void](Read-ConnectHostReport -Path $path) } catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $caught.Exception.Message | Should -Not -Match ([regex]::Escape($secretName))
    }

    It 'refuses a report that holds a secret that the schema does not name, with ConnectSecretError' {
        $path = New-HostReportFile -Name 'secret.json' -Edit { param($root) Set-JsonMember -Root $root -Pointer 'host.role' -Value '<RSAKeyVaultCredentials>' }
        [System.IO.File]::ReadAllText($path) | Should -Not -Match '<RSAKeyVault' -Because 'the file spells the angle brackets as JSON escapes, so only a scan of the decoded values can find the shape'
        (Test-ConnectDiscoveryReport -Report ([System.IO.File]::ReadAllText($path))).valid | Should -BeTrue -Because 'the schema does not know this shape, so only the second gate can refuse it'
        { Read-ConnectHostReport -Path $path } | Should -Throw -ErrorId 'ConnectSecretError'
    }

    It 'merges the report that it read, writing its times as text in UTC and its scope as host' {
        $report = Read-ConnectHostReport -Path (New-HostReportFile -Name 'merge.json')
        $merged = Merge-ConnectDiscoveryReport -HostHalf $report -AzureHalf $null -GeneratedAt ([datetime]::new(2026, 11, 10, 9, 5, 0, [System.DateTimeKind]::Utc))
        $merged.backup.mars.lastBackupAt | Should -BeExactly '2026-11-09T02:00:00Z'
        $merged.coverage.scope | Should -BeExactly 'host'
        $merged.host.hypervisor | Should -BeExactly 'hyper-v'
        (@($merged.connectivity.checks | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'endpoint-management-azure-com,endpoint-gbl-his-arc-azure-com,endpoint-gateway-set'
        $merged.sources.Count | Should -Be 2
        (Test-ConnectDiscoveryReport -Report $merged).valid | Should -BeTrue
    }
}

Describe 'Get-ConnectDiscoveryFinding' {

    BeforeAll {
        $script:FindingChecks = 'endpoint-login-example:fail:unreachable|provider-microsoft-scvmm:fail:not-registered|vault-protection:fail:no-vault-item|probe-arc:unavailable:role|endpoint-ok:pass:|network-vpn:not-applicable:none-found'
    }

    It 'gives one finding for each check that failed or is unavailable and one for each limit, in the order of the report' {
        $checks = ConvertFrom-CheckText -Text $script:FindingChecks
        $half = New-TestHalf -Override @{ connectivity = [ordered]@{ checks = $checks }; limits = @([pscustomobject]@{ id = 'arc-sql-not-vaulted' }, [pscustomobject]@{ id = 'azure-local-mabs-route' }) }
        $report = Merge-ConnectDiscoveryReport -HostHalf $half -AzureHalf $null -GeneratedAt ([datetime]::new(2026, 11, 10, 9, 5, 0, [System.DateTimeKind]::Utc))
        $findings = @(Get-ConnectDiscoveryFinding -Report $report)
        (@($findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'check-endpoint-login-example,check-provider-microsoft-scvmm,check-vault-protection,check-probe-arc,limit-arc-sql-not-vaulted,limit-azure-local-mabs-route'
        (@($findings | ForEach-Object { $_.severity }) -join ',') | Should -BeExactly 'medium,low,low,low,info,info'
        foreach ($finding in $findings) {
            $finding.category | Should -BeExactly 'configuration'
            $finding.title | Should -Not -BeNullOrEmpty
            @($finding.Keys | Where-Object { $_ -cnotin @('id', 'severity', 'category', 'title', 'resourceRef', 'evidenceRef', 'remediation', 'confidence') }).Count | Should -Be 0
        }
        $findings[0].title | Should -Match 'endpoint-login-example'
        $findings[0].title | Should -Match 'unreachable'
        $findings[3].title | Should -Match 'probe-arc'
        $findings[3].title | Should -Match 'role'
    }

    It 'puts the machine in resourceRef of every check finding and a remediation on a provider finding only' {
        $checks = ConvertFrom-CheckText -Text $script:FindingChecks
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ connectivity = [ordered]@{ checks = $checks }; limits = @([pscustomobject]@{ id = 'arc-sql-not-vaulted' }) }) -AzureHalf $null -GeneratedAt ([datetime]::new(2026, 11, 10, 9, 5, 0, [System.DateTimeKind]::Utc))
        $findings = @(Get-ConnectDiscoveryFinding -Report $report)
        foreach ($finding in @($findings | Where-Object { $_.id -like 'check-*' })) { $finding.resourceRef | Should -BeExactly $script:MachineId }
        @($findings | Where-Object { $_.Contains('remediation') } | ForEach-Object { $_.id }) | Should -Be @('check-provider-microsoft-scvmm')
        @($findings | Where-Object { $_.id -like 'limit-*' -and $_.Contains('resourceRef') }).Count | Should -Be 0
    }

    It 'gives nothing for a check that passed or is not applicable, for a limit that no list names, for no report and for a report with no checks' {
        $checks = ConvertFrom-CheckText -Text 'endpoint-ok:pass:|network-vpn:not-applicable:none-found'
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ connectivity = [ordered]@{ checks = $checks } }) -AzureHalf $null -GeneratedAt ([datetime]::new(2026, 11, 10, 9, 5, 0, [System.DateTimeKind]::Utc))
        @(Get-ConnectDiscoveryFinding -Report $report).Count | Should -Be 0
        @(Get-ConnectDiscoveryFinding -Report ([pscustomobject]@{ limits = @([pscustomobject]@{ id = 'made-up' }) })).Count | Should -Be 0
        @(Get-ConnectDiscoveryFinding -Report $null).Count | Should -Be 0
        @(Get-ConnectDiscoveryFinding -Report ([pscustomobject]@{})).Count | Should -Be 0
    }

    It 'redacts a secret in the reason of a check and cuts a long reason' {
        $canary = New-SecretSample -Kind 'jwt'
        $report = [pscustomobject]@{ connectivity = [pscustomobject]@{ checks = @((New-TestCheck -Id 'endpoint-a' -State 'fail' -Reason "blocked by $canary"), (New-TestCheck -Id 'endpoint-b' -State 'fail' -Reason ('y' * 300))) } }
        $findings = @(Get-ConnectDiscoveryFinding -Report $report)
        $findings.Count | Should -Be 2
        ($findings | ForEach-Object { $_.title }) -join "`n" | Should -Not -Match ([regex]::Escape((Get-CanaryRun -Canary $canary)))
        $findings[1].title.Length | Should -BeLessThan 200
    }

    It 'gives no resourceRef when the machine of the report has no id' {
        $report = Merge-ConnectDiscoveryReport -HostHalf (New-TestHalf -Override @{ arc = [ordered]@{ state = 'absent'; agentVersion = $null; gatewayId = $null; resourceId = $null }; connectivity = [ordered]@{ checks = @((New-TestCheck -Id 'endpoint-a' -State 'fail' -Reason 'unreachable')) } }) -AzureHalf $null
        $findings = @(Get-ConnectDiscoveryFinding -Report $report)
        $findings.Count | Should -Be 1
        $findings[0].Contains('resourceRef') | Should -BeFalse
    }
}

Describe 'Invoke-ConnectDiscovery' {

    BeforeAll {
        Register-HostSeamMock
    }

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Seam = New-HostSeam
        $script:Captured = $null
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'reads the host alone under -SkipAzureSide: no context is built, nothing is read from Azure and the report is partial for customer-config' {
        $mock = New-ConnectMock -Route (Get-StandaloneRoute)
        Mock -ModuleName ConnectDiscovery Invoke-ConnectAzureProbe { throw 'the Azure half was read' }
        $report = Invoke-ConnectDiscovery -SkipAzureSide
        $report.coverage.scope | Should -BeExactly 'host'
        $report.coverage.state | Should -BeExactly 'partial'
        $report.coverage.reason | Should -BeExactly 'customer-config'
        @($mock.Calls).Count | Should -Be 0 -Because 'New-StageContext reads the twin network, so a call would show that a context was built'
        Should -Invoke -CommandName Invoke-ConnectAzureProbe -ModuleName ConnectDiscovery -Times 0 -Exactly
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
    }

    It 'passes the machine that the agent reported to the Azure probe through the stage context' {
        $mock = New-ConnectMock -Route (Get-StandaloneRoute)
        Mock -ModuleName ConnectDiscovery Invoke-ConnectAzureProbe { $script:Captured = @{ Context = $Context; Machine = $MachineResourceId }; New-TestHalf -Half 'azure' -Omit @('host', 'sources') }
        $report = Invoke-ConnectDiscovery
        $script:Captured.Machine | Should -BeExactly $script:MachineId
        $context = $script:Captured.Context
        $context.Stage | Should -BeExactly 'protect'
        $context.RunId | Should -Match '^connect-[0-9]{14}$'
        $context.Region | Should -BeExactly 'global'
        $context.SourceCellRg | Should -BeExactly 'connect-scope'
        $context.TwinRg | Should -BeExactly 'connect-no-twin'
        $context.CellType | Should -BeExactly 'validation-twin'
        $context.SubscriptionId | Should -BeExactly $script:NilSubscription
        $context.DeadlineUtc | Should -BeNull
        $context.ArtifactsDir | Should -BeLike ([System.IO.Path]::GetTempPath() + '*')
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse -Because 'nothing creates the folder, so nothing has to remove it'
        $report.coverage.scope | Should -BeExactly 'both'
        @($mock.Calls).Count | Should -Be 1 -Because 'only the twin read of New-StageContext'
        Assert-NoWriteCall -Mock $mock
        Assert-NoUnmatchedCall -Mock $mock
    }

    It 'prefers the machine that the caller names to the one that the agent reported' {
        $other = '/subscriptions/' + $script:SecondSubscription + '/resourceGroups/rg-other/providers/Microsoft.HybridCompute/machines/host-other'
        [void](New-ConnectMock -Route (Get-StandaloneRoute))
        Mock -ModuleName ConnectDiscovery Invoke-ConnectAzureProbe { $script:Captured = @{ Context = $Context; Machine = $MachineResourceId }; New-TestHalf -Half 'azure' -Omit @('host', 'sources') }
        [void](Invoke-ConnectDiscovery -MachineResourceId $other)
        $script:Captured.Machine | Should -BeExactly $other
        $script:Captured.Context.SubscriptionId | Should -BeExactly $script:SecondSubscription
    }

    It 'refuses a machine id that is not the id of an Arc-enabled server before it reads the host or Azure' {
        $mock = New-ConnectMock -Route (Get-StandaloneRoute)
        Mock -ModuleName ConnectDiscovery Invoke-ConnectHostProbe { throw 'the host was read' }
        { Invoke-ConnectDiscovery -MachineResourceId 'host-example' } | Should -Throw -ErrorId 'ConnectConfigError'
        Should -Invoke -CommandName Invoke-ConnectHostProbe -ModuleName ConnectDiscovery -Times 0 -Exactly
        @($mock.Calls).Count | Should -Be 0
    }

    It 'leaves the Azure half unavailable(customer-config), builds no context and reads nothing when <Case>' -ForEach @(
        @{ Case = 'the agent reported no machine'; ResourceId = $null }
        @{ Case = 'the agent reported an id that is not an Arc-enabled server'; ResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Compute/virtualMachines/vm-example' }
    ) {
        $mock = New-ConnectMock -Route (Get-StandaloneRoute)
        Mock -ModuleName ConnectDiscovery Invoke-ConnectAzureProbe { throw 'the Azure half was read' }
        $script:Seam.Show = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = ('{"status":"Connected","resourceId":' + $(if ($null -eq $ResourceId) { 'null' } else { '"' + $ResourceId + '"' }) + '}') }
        $report = Invoke-ConnectDiscovery
        $report.coverage.scope | Should -BeExactly 'host'
        $report.coverage.reason | Should -BeExactly 'customer-config'
        $left = @($report.connectivity.checks | Where-Object { $_.id -ceq 'probe-azure' })
        $left.Count | Should -Be 1
        $left[0].reason | Should -BeExactly 'customer-config'
        @($mock.Calls).Count | Should -Be 0
        Should -Invoke -CommandName Invoke-ConnectAzureProbe -ModuleName ConnectDiscovery -Times 0 -Exactly
    }

    It 'refuses to return a report that its own schema refuses' {
        [void](New-ConnectMock -Route (Get-StandaloneRoute))
        Mock -ModuleName ConnectDiscovery Merge-ConnectDiscoveryReport { [ordered]@{ schemaVersion = '2.0.0' } }
        { Invoke-ConnectDiscovery -SkipAzureSide } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'discovers the synthetic machine end to end: both halves, 16 reads, complete when a MABS server answers and nothing is unavailable' {
        $mock = New-ConnectMock -Route (Get-StandaloneRoute)
        $script:Seam.Mabs = [pscustomobject]@{ ServerServiceFound = $true; AgentVersion = '5.0.123.0' }
        $script:Seam.Check = [pscustomobject]@{ Found = $true; ExitCode = 0; Text = (Get-FixtureText -Name 'synthetic-azcmagent-check-gateway.json') }
        $report = Invoke-ConnectDiscovery
        $report.coverage.state | Should -BeExactly 'complete'
        $report.coverage.reason | Should -BeNull
        $report.coverage.scope | Should -BeExactly 'both'
        $report.arc.state | Should -BeExactly 'connected'
        $report.arc.resourceId | Should -BeExactly $script:MachineId
        $report.arc.gatewayId | Should -BeLike '*/gateways/gateway-example'
        $report.backup.mars.vaultId | Should -BeLike '*/vaults/vault-example'
        $report.backup.mabs.installed | Should -BeTrue
        $report.defender.state | Should -BeExactly 'enabled'
        (@($report.limits | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route'
        @($mock.Calls).Count | Should -Be 16
        Assert-NoWriteCall -Mock $mock
        Assert-NoUnmatchedCall -Mock $mock
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue
        (Test-ConnectSecretFree -InputObject $report).clean | Should -BeTrue
    }

    It 'is complete on a host that is not a MABS server when both halves are read: probe-mabs is not-applicable(none-found), mabs.installed stays null, and only a MABS probe that throws lowers the coverage' {
        $mock = New-ConnectMock -Route (Get-StandaloneRoute)
        $report = Invoke-ConnectDiscovery
        $report.coverage.state | Should -BeExactly 'complete'
        $report.coverage.reason | Should -BeNull
        $report.coverage.scope | Should -BeExactly 'both'
        $report.backup.mabs.installed | Should -BeNull
        $miss = @($report.connectivity.checks | Where-Object { $_.id -ceq 'probe-mabs' })
        $miss.Count | Should -Be 1
        $miss[0].state | Should -BeExactly 'not-applicable'
        $miss[0].reason | Should -BeExactly 'none-found'
        @($report.connectivity.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @(Get-ConnectDiscoveryFinding -Report $report | Where-Object { $_.id -ceq 'check-probe-mabs' }).Count | Should -Be 0 -Because 'a miss is not a finding'
        (Test-ConnectDiscoveryReport -Report $report).valid | Should -BeTrue

        $script:Seam.Throw = @('mabs')
        $thrown = Invoke-ConnectDiscovery
        $thrown.coverage.state | Should -BeExactly 'partial'
        $thrown.coverage.reason | Should -BeExactly 'engine-error'
        $thrown.backup.mabs.installed | Should -BeNull
        $failed = @($thrown.connectivity.checks | Where-Object { $_.id -ceq 'probe-mabs' })
        $failed.Count | Should -Be 1
        $failed[0].state | Should -BeExactly 'unavailable'
        $failed[0].reason | Should -BeExactly 'engine-error'
        @($mock.Calls).Count | Should -Be 32 -Because 'two whole runs, each of the twin read of New-StageContext and the 15 reads of the Azure half'
    }
}

Describe 'Get-ForgeHostDiscovery.ps1' {

    BeforeAll {
        $script:HostAst = [System.Management.Automation.Language.Parser]::ParseFile($script:HostScript, [ref]$null, [ref]$null)
        $script:HostText = [System.IO.File]::ReadAllText($script:HostScript)
    }

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'needs PowerShell 7.4 and no Az module, binds -WhatIf to the report file only, and imports the engine from the folder of the script' {
        $script:HostText | Should -Match '(?m)^#Requires -Version 7\.4\s*$'
        $script:HostText | Should -Not -Match '(?im)^\s*#Requires\s+-Modules'
        $script:HostText | Should -Match '\[CmdletBinding\(SupportsShouldProcess\)\]'
        $script:HostText | Should -Match "Join-Path \`$PSScriptRoot 'dr-pipeline' 'lib' 'ConnectDiscovery\.psm1'"
        $names = @($script:HostAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        @($names | Where-Object { $_ -imatch '^(az|az\.cmd|Connect-AzAccount|Invoke-AzRestMethod|Invoke-RestMethod|Invoke-WebRequest|Invoke-ScanAzRest|Invoke-ScanAzGraph|Start-Process|Write-Host)$' }).Count | Should -Be 0
        @($names | Where-Object { $_ -in @('Set-Content', 'Out-File', 'Add-Content', 'New-Item', 'Remove-Item') }).Count | Should -Be 1
    }

    It 'writes the report file only inside the ShouldProcess test' {
        $writer = @($script:HostAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Set-Content' }, $true))
        $writer.Count | Should -Be 1
        $parent = $writer[0].Parent
        while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.IfStatementAst]) { $parent = $parent.Parent }
        $parent | Should -Not -BeNullOrEmpty
        $parent.Clauses[0].Item1.Extent.Text | Should -Match 'PSCmdlet\.ShouldProcess'
    }

    It 'writes a host report that is valid, of scope host and partial for customer-config, from the agent that a stand-in prints, with exit code 0 and no call to az' {
        $stub = New-AgentFixtureStub -Directory (Join-Path $TestDrive 'agent-connected') -Show 'synthetic-azcmagent-show-connected.json' -Check 'synthetic-azcmagent-check-direct.json'
        $target = Join-Path $TestDrive 'host.json'
        $run = Invoke-ChildScript -ScriptPath $script:HostScript -Argument @('-OutputPath', $target) -ExtraPath $stub
        $run.ExitCode | Should -Be 0
        $run.Output | Should -Not -Match 'unmocked az call'
        Test-Path -LiteralPath $target | Should -BeTrue
        $text = [System.IO.File]::ReadAllText($target)
        (Test-ConnectDiscoveryReport -Report $text).valid | Should -BeTrue
        $report = $text | ConvertFrom-Json
        $report.coverage.scope | Should -BeExactly 'host'
        $report.coverage.state | Should -BeExactly 'partial'
        $report.coverage.reason | Should -BeExactly 'customer-config'
        $report.arc.state | Should -BeExactly 'connected'
        $report.arc.resourceId | Should -BeExactly $script:MachineId
        @($report.connectivity.checks | Where-Object { $_.id -like 'endpoint-*' }).Count | Should -BeGreaterThan 0
        (Test-ConnectSecretFree -InputObject $report).clean | Should -BeTrue
        $text | Should -Not -Match '(?i)partner|Litware|Tailspin|Proseware|Wingtip|Fabrikam'
        $half = Read-ConnectHostReport -Path $target
        $merged = Merge-ConnectDiscoveryReport -HostHalf $half -AzureHalf $null
        $merged.coverage.scope | Should -BeExactly 'host'
        (Test-ConnectDiscoveryReport -Report $merged).valid | Should -BeTrue
    }

    It 'refuses an output path that is not a .json file, with a non-zero exit code and no file' {
        $target = Join-Path $TestDrive 'host.txt'
        $run = Invoke-ChildScript -ScriptPath $script:HostScript -Argument @('-OutputPath', $target) -WithoutAgent
        $run.ExitCode | Should -Not -Be 0
        Test-Path -LiteralPath $target | Should -BeFalse
    }
}

Describe 'the descriptor of the stage module connect-discovery' {

    BeforeAll {
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'connect-discovery.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = $script:DescriptorText | ConvertFrom-Json
        $script:DescriptorSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    }

    It 'validates against the descriptor schema, and the schema refuses an empty object' {
        Test-Json -Json '{}' -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue | Should -BeFalse
        Test-Json -Json $script:DescriptorText -Schema $script:DescriptorSchemaText | Should -BeTrue
    }

    It 'says what the plan says: <Name> is <Expected>' -ForEach @(
        @{ Name = 'id'; Expected = 'connect-discovery' }
        @{ Name = 'stage'; Expected = 'protect' }
        @{ Name = 'class'; Expected = 'operator-tool' }
        @{ Name = 'maturity'; Expected = 'ga' }
        @{ Name = 'tier'; Expected = 'P2' }
        @{ Name = 'status'; Expected = 'in-development' }
        @{ Name = 'group'; Expected = 'hybrid-connect' }
        @{ Name = 'verdictSource'; Expected = 'source-side' }
    ) {
        $script:Descriptor.$Name | Should -BeExactly $Expected
    }

    It 'is native, weighs nothing, applies to the environment, bills nothing, reaches no host beyond the baseline and retires no term' {
        $script:Descriptor.native | Should -BeTrue
        $script:Descriptor.weight | Should -Be 0
        (@($script:Descriptor.appliesTo) -join ',') | Should -BeExactly 'environment'
        $script:Descriptor.billing.model | Should -BeExactly 'none'
        $script:Descriptor.billing.unit | Should -BeExactly 'none'
        @($script:Descriptor.egress).Count | Should -Be 0
        @($script:Descriptor.retires).Count | Should -Be 0
        (@($script:Descriptor.docs) -join ',') | Should -BeExactly 'S01,S05,S06'
        $script:Descriptor.implementation.script | Should -BeExactly 'connect-discovery.ps1'
    }

    It 'is disabled in the CELL type <Type>, never required, and advisory' -ForEach @(
        @{ Type = 'validation-twin' }
        @{ Type = 'recovery-twin-ephemeral' }
        @{ Type = 'recovery-twin-persistent' }
        @{ Type = 'forensic' }
        @{ Type = 'analytics' }
    ) {
        $row = $script:Descriptor.defaults.byCellType.$Type
        $row.enabled | Should -BeFalse
        $row.required | Should -BeFalse
        $row.mode | Should -BeExactly 'advisory'
    }

    It 'has the options machineResourceId and hostReportPath, closed, with defaults that its own option schema accepts' {
        (@($script:Descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'hostReportPath,machineResourceId'
        $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
        (@($script:Descriptor.options.defaults.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'hostReportPath,machineResourceId'
        $schemaText = $script:Descriptor.options.schema | ConvertTo-Json -Depth 10
        Test-Json -Json ($script:Descriptor.options.defaults | ConvertTo-Json -Depth 10) -Schema $schemaText | Should -BeTrue
        Test-Json -Json '{"machineResourceId":5}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
        Test-Json -Json '{"somethingElse":"x"}' -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'asks for read-only roles only: Reader on the subscription for the Azure half and Reader on the vault for the protection check' {
        $roles = @($script:Descriptor.identityRoles)
        $roles.Count | Should -Be 2
        foreach ($role in $roles) {
            $role.kind | Should -BeExactly 'builtin'
            $role.name | Should -BeExactly 'Reader'
        }
        (@($roles | ForEach-Object { $_.scope }) -join ',') | Should -BeExactly 'subscription,vault'
    }

    It 'lists the prerequisites customer-config, role and engine-error, and every reason that a result of the module can hold' {
        (@($script:Descriptor.prerequisites | ForEach-Object { '{0}:{1}' -f $_.id, $_.kind }) -join ',') | Should -BeExactly 'customer-config:customer-config,role:rbac,engine-error:tool'
        $known = @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) + @($script:Descriptor.reasons)
        foreach ($reason in @('customer-config', 'role', 'timeout', 'engine-error', 'truncated')) { $reason | Should -BeIn $known }
    }

    It 'sits in the folder of its stage under its own name and names a script that exists' {
        (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly 'connect-discovery.json'
        (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly 'protect'
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }
}

Describe 'the stage module connect-discovery' {

    BeforeAll {
        $script:StageScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'connect-discovery.ps1'
        $script:StageText = [System.IO.File]::ReadAllText($script:StageScriptPath)
        # Pester's mock of az in the scope of ScanEngine.Common does not reach a script that is started as a file with the call operator (it does reach one that is dot-sourced
        # in a script block), so the tests run the module this way. The stage contract starts it as a file, with no Azure call to mock.
        $script:StageScript = { param([pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight) . $script:StageScriptPath -Context $Context -Options $Options -Preflight:$Preflight }

        function New-ModuleContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Nullable[datetime]]$DeadlineUtc = $null)
            $arguments = @{
                Stage          = 'protect'
                RunId          = 'connect-test'
                SubscriptionId = $script:NilSubscription
                Region         = 'westus'
                SourceCellRg   = 'rg-source'
                TwinRg         = 'rg-twin'
                CellType       = 'validation-twin'
                ArtifactsDir   = (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N').Substring(0, 8)))
            }
            if ($null -ne $DeadlineUtc) { $arguments['DeadlineUtc'] = $DeadlineUtc }
            New-StageContext @arguments
        }

        function Get-ResultScope {
            param([Parameter(Mandatory)][object]$Result)
            '{0}/{1}/{2}/{3}/{4}' -f $Result.coverage.scope.inspected, $Result.coverage.scope.total, $Result.coverage.scope.skipped, $Result.coverage.scope.timedOut, $Result.coverage.scope.failed
        }
    }

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock -Route (Get-StandaloneRoute)
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'takes -Context (mandatory), -Options and -Preflight, calls no program and builds no context by hand' {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($script:StageText, [ref]$null, [ref]$null)
        $parameters = @($ast.ParamBlock.Parameters)
        (@($parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',') | Should -BeExactly 'Context,Options,Preflight'
        $names = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        @($names | Where-Object { $_ -imatch '^(az|az\.cmd|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-Command|Invoke-Expression|Connect-AzAccount|Invoke-ScanAzRest|Invoke-ScanAzGraph|Write-Host|New-StageContext)$' }).Count | Should -Be 0
        $script:StageText | Should -Not -Match '(?s)Twin\s*=.*Restore\s*='
    }

    It 'answers -Preflight with one row, customer-config, that says <Case>' -ForEach @(
        @{ Case = 'not usable when no option is given'; Options = @{}; Ok = $false }
        @{ Case = 'not usable with the empty defaults of the descriptor'; Options = @{ machineResourceId = ''; hostReportPath = '' }; Ok = $false }
        @{ Case = 'usable with the id of an Arc-enabled server'; Options = @{ machineResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example' }; Ok = $true }
        @{ Case = 'not usable with an id that is no server'; Options = @{ machineResourceId = 'host-example' }; Ok = $false }
        @{ Case = 'not usable with a number as the id'; Options = @{ machineResourceId = 5 }; Ok = $false }
        @{ Case = 'not usable with a host report that does not exist'; Options = @{ hostReportPath = 'no-such-report.json' }; Ok = $false }
        @{ Case = 'usable with a host report that is valid'; Options = @{ hostReportPath = 'REPORT' }; Ok = $true }
        @{ Case = 'usable with a valid id and a valid host report'; Options = @{ machineResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example'; hostReportPath = 'REPORT' }; Ok = $true }
        @{ Case = 'not usable with a valid host report and an id that is no server'; Options = @{ machineResourceId = 'host-example'; hostReportPath = 'REPORT' }; Ok = $false }
        @{ Case = 'not usable with a valid id and a host report that does not exist'; Options = @{ machineResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.HybridCompute/machines/host-example'; hostReportPath = 'no-such-report.json' }; Ok = $false }
    ) {
        $table = @{}
        foreach ($key in $Options.Keys) { $table[$key] = if ($Options[$key] -ceq 'REPORT') { New-HostReportFile -Name 'preflight.json' } else { $Options[$key] } }
        $context = New-ModuleContext
        $rows = @(& $script:StageScript -Context $context -Options $table -Preflight)
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].kind | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -Be $Ok
        $rows[0].message | Should -Not -BeNullOrEmpty
        if ($Ok) { $rows[0].PSObject.Properties.Name | Should -Not -Contain 'remediation' } else { $rows[0].remediation | Should -Not -BeNullOrEmpty }
        @($rows[0].PSObject.Properties.Name | Where-Object { $_ -cnotin @('id', 'ok', 'kind', 'message', 'remediation') }).Count | Should -Be 0
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse -Because 'the preflight writes nothing'
        @($script:Mock.Calls).Count | Should -Be 1 -Because 'only the twin read of New-StageContext'
    }

    It 'returns one result, unavailable(customer-config), when <Case>, and reads and writes nothing' -ForEach @(
        @{ Case = 'the options are the empty defaults of the descriptor'; Options = @{ machineResourceId = ''; hostReportPath = '' } }
        @{ Case = 'no option is given'; Options = @{} }
        @{ Case = 'an option is null'; Options = @{ machineResourceId = $null; hostReportPath = $null } }
        @{ Case = 'the machine option is a number'; Options = @{ machineResourceId = 5 } }
        @{ Case = 'the host report option is a list'; Options = @{ hostReportPath = @('a.json') } }
        @{ Case = 'the id is not that of an Arc-enabled server'; Options = @{ machineResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.Compute/virtualMachines/vm-example' } }
        @{ Case = 'the host report does not exist'; Options = @{ hostReportPath = 'no-such-report.json' } }
    ) {
        $context = New-ModuleContext
        $result = @(& $script:StageScript -Context $context -Options $Options)
        $result.Count | Should -Be 1
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        $result[0].schemaVersion | Should -BeExactly '2.0'
        $result[0].stage | Should -BeExactly 'protect'
        $result[0].module.id | Should -BeExactly 'connect-discovery'
        $result[0].module.class | Should -BeExactly 'operator-tool'
        $result[0].module.maturity | Should -BeExactly 'ga'
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
        @($result[0].findings).Count | Should -Be 0
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        @($script:Mock.Calls).Count | Should -Be 1 -Because 'only the twin read of New-StageContext'
    }

    It 'returns unavailable(customer-config) for a host report that is <Case>' -ForEach @(
        @{ Case = 'of scope both'; Fixture = 'synthetic-report-both-complete.json' }
        @{ Case = 'invalid (a partner key)'; Fixture = 'synthetic-bad-partner-key.json' }
        @{ Case = 'invalid (no schemaVersion)'; Fixture = 'synthetic-bad-no-schema-version.json' }
        @{ Case = 'holding a secret that only the second gate knows'; Fixture = 'SECRET' }
    ) {
        $path = if ($Fixture -ceq 'SECRET') { New-HostReportFile -Name 'secret.json' -Edit { param($root) Set-JsonMember -Root $root -Pointer 'host.role' -Value '<RSAKeyVaultCredentials>' } } else { New-HostReportFile -Name 'refused.json' -Fixture $Fixture }
        $result = & $script:StageScript -Context (New-ModuleContext) -Options @{ hostReportPath = $path; machineResourceId = $script:MachineId }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($script:Mock.Calls).Count | Should -Be 1 -Because 'a host report that is refused stops the run before the Azure half'
    }

    It 'reports the host half alone as partial for customer-config, with one of two sources inspected and one skipped, and writes the report as an artifact' {
        $path = New-HostReportFile -Name 'host-only.json'
        $context = New-ModuleContext
        $result = & $script:StageScript -Context $context -Options @{ hostReportPath = $path }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        (Get-ResultScope -Result $result) | Should -BeExactly '1/2/1/0/0'
        $result.coverage.scope.unit | Should -BeExactly 'source'
        (@($result.module.sources) -join ',') | Should -BeExactly 'host-report'
        @($result.findings).Count | Should -Be 0
        @($script:Mock.Calls).Count | Should -Be 1
        $artifact = $result.evidence.artifactPath
        $artifact | Should -BeLike ($context.ArtifactsDir + '*')
        (Split-Path -Leaf $artifact) | Should -BeExactly 'discovery-report.json'
        $written = [System.IO.File]::ReadAllText($artifact)
        (Test-ConnectDiscoveryReport -Report $written).valid | Should -BeTrue
        ($written | ConvertFrom-Json).coverage.scope | Should -BeExactly 'host'
        @(Get-ChildItem -LiteralPath $context.ArtifactsDir -Recurse -File).Count | Should -Be 1
    }

    It 'reports the Azure half alone as partial for customer-config, with the three limits as findings of severity info' {
        $result = & $script:StageScript -Context (New-ModuleContext) -Options @{ machineResourceId = $script:MachineId }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        (Get-ResultScope -Result $result) | Should -BeExactly '1/2/1/0/0'
        (@($result.module.sources) -join ',') | Should -BeExactly 'azure-resource-manager,azure-resource-graph'
        (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'limit-scvmm-onboarding-ended,limit-arc-sql-not-vaulted,limit-azure-local-mabs-route'
        (@($result.findings | ForEach-Object { $_.severity } | Sort-Object -Unique) -join ',') | Should -BeExactly 'info'
        @($script:Mock.Calls).Count | Should -Be 16 -Because 'the twin read of New-StageContext and the 15 reads of the Azure half'
        Assert-NoWriteCall -Mock $script:Mock
        Assert-NoUnmatchedCall -Mock $script:Mock
    }

    It 'reports both halves as complete when both were read and nothing is unavailable' {
        $path = New-HostReportFile -Name 'both.json'
        $result = & $script:StageScript -Context (New-ModuleContext) -Options @{ machineResourceId = $script:MachineId; hostReportPath = $path }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $unavailable = @(([System.IO.File]::ReadAllText($result.evidence.artifactPath) | ConvertFrom-Json).connectivity.checks | Where-Object { $_.state -ceq 'unavailable' } | ForEach-Object { '{0}:{1}' -f $_.id, $_.reason })
        $result.coverage.state | Should -BeExactly 'complete' -Because ('unavailable: ' + ($unavailable -join ','))
        $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason'
        (Get-ResultScope -Result $result) | Should -BeExactly '2/2/0/0/0'
        $result.coverage.fraction | Should -Be 1
        (@($result.module.sources) -join ',') | Should -BeExactly 'host-report,azure-resource-manager,azure-resource-graph'
        $written = [System.IO.File]::ReadAllText($result.evidence.artifactPath) | ConvertFrom-Json
        $written.coverage.scope | Should -BeExactly 'both'
        $written.coverage.state | Should -BeExactly 'complete'
    }

    It 'reports a check that Azure could not answer as partial for its reason, with that half counted as failed, and a finding for it' {
        $change = @{ 'provider-HybridCompute' = @{ Status = 403; Code = 'AuthorizationFailed' } }
        $script:Mock = New-ConnectMock -Route (Get-StandaloneRoute -Change $change)
        $path = New-HostReportFile -Name 'both-role.json'
        $result = & $script:StageScript -Context (New-ModuleContext) -Options @{ machineResourceId = $script:MachineId; hostReportPath = $path }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'role'
        (Get-ResultScope -Result $result) | Should -BeExactly '1/2/0/0/1'
        $finding = @($result.findings | Where-Object { $_.id -ceq 'check-provider-microsoft-hybridcompute' })
        $finding.Count | Should -Be 1
        $finding[0].severity | Should -BeExactly 'low'
        $finding[0].category | Should -BeExactly 'configuration'
        $finding[0].resourceRef | Should -BeExactly $script:MachineId
    }

    It 'counts a half whose checks timed out as timedOut, and gives the reason timeout: a context whose deadline has passed' {
        $path = New-HostReportFile -Name 'both-timeout.json'
        $context = New-ModuleContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-5))
        $result = & $script:StageScript -Context $context -Options @{ machineResourceId = $script:MachineId; hostReportPath = $path }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        (Get-ResultScope -Result $result) | Should -BeExactly '1/2/0/1/0'
        @($script:Mock.Calls).Count | Should -Be 1 -Because 'only the twin read of New-StageContext, which has no deadline of its own: every read of the Azure half was refused before az started'
    }

    It 'gives each finding id once when both halves report the same failed check' {
        $change = @{ 'provider-HybridCompute' = @{ Body = @{ namespace = 'Microsoft.HybridCompute'; registrationState = 'NotRegistered' } } }
        $script:Mock = New-ConnectMock -Route (Get-StandaloneRoute -Change $change)
        $path = New-HostReportFile -Name 'duplicate.json' -Edit { param($root) $root['connectivity']['checks'].Add([System.Text.Json.Nodes.JsonNode]::Parse('{"id":"provider-microsoft-hybridcompute","state":"fail","reason":"not-registered"}')) }
        $result = & $script:StageScript -Context (New-ModuleContext) -Options @{ machineResourceId = $script:MachineId; hostReportPath = $path }
        @($result.findings | Where-Object { $_.id -ceq 'check-provider-microsoft-hybridcompute' }).Count | Should -Be 1
        $result.coverage.state | Should -BeExactly 'complete' -Because 'a check that failed is an answer'
    }

    It 'writes only under ArtifactsDir, reads Azure by GET and Resource Graph only, and leaves the host report as it was' {
        $path = New-HostReportFile -Name 'untouched.json'
        $before = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        $context = New-ModuleContext
        $filesBefore = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName })
        [void](& $script:StageScript -Context $context -Options @{ machineResourceId = $script:MachineId; hostReportPath = $path })
        $created = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName } | Where-Object { $_ -notin $filesBefore })
        @($created | Where-Object { -not $_.StartsWith($context.ArtifactsDir, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash | Should -BeExactly $before
        Assert-NoWriteCall -Mock $script:Mock
    }

    It 'passes the stage-result check as one object of the stage that the context names' {
        $context = New-ModuleContext
        $output = @(& $script:StageScript -Context $context -Options @{})
        $output.Count | Should -Be 1
        $output[0].stage | Should -BeExactly $context.Stage
    }
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModulesBefore
}
