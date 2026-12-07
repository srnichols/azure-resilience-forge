#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect recommendation engine: src/scripts/dr-pipeline/lib/ConnectRecommend.psm1.
# Written from the public contract and the shape of the data, not from the code:
#   Get-ConnectRecommendation -Report [-Options]   a discovery report in, { tier, partnerRequired, steps[], optional[], findings[] } out: always tier A, no partner,
#                                                  nothing required, a preview item only in optional[] and only when the owner allows it, the same report the same plan,
#                                                  a missing or undecidable section is the finding discovery-incomplete and never a guess, and no word of the input is echoed
#   Test-ConnectRecommendation -Recommendation     the rules above as a check of a recommendation: it must refuse a partner key that is echoed, a required preview item and
#                                                  a partner name (the cases that must fail), never throw, and never put a value of its input into a problem line
#   Read-ConnectRecommendReport -Path              the one reader of the report file for the stage module: a validated path, a bounded size, JSON, a secret-free object
# Every input here is synthetic (the dev subscription holds no hybrid item): the fixtures under tests/hybrid-connect/fixtures/recommend/synthetic are written by hand to the pinned
# ConnectDiscoveryReport 2.0 shape and the public vocabulary; a test that reads one says synthetic in its title. The names of the deny-list come from deny-terms.txt at run
# time, so that no file of the slice but that one holds a third-party product name. Every secret-shaped sample is built at run time from pieces (New-ConnectCanary).

BeforeDiscovery {
    $script:AllFixture = @(
        'healthy', 'arc-absent', 'arc-disconnected', 'endpoints-blocked', 'gateway-attached', 'windows-no-mars', 'server-core', 'linux-host', 'hyperv-host', 'vmware-host',
        'defender-not-enabled', 'nas-sources', 'smb1-source', 'refs-volume', 'limits', 'host-only-partial', 'missing-sections', 'everything', 'partner-generic-keys'
    ) | ForEach-Object { @{ FixtureName = $_ } }

    # What each synthetic report must give: the ids of steps[], of optional[] and of the findings, in order (a comma list, empty for none).
    $script:RuleRow = @(
        @{ FixtureName = 'healthy'; StepIds = ''; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'host-only-partial'; StepIds = ''; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'arc-absent'; StepIds = 'arc-onboard,connectivity-validate'; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'arc-disconnected'; StepIds = 'arc-onboard,connectivity-validate'; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'endpoints-blocked'; StepIds = 'arc-gateway-create,arc-gateway-attach,connectivity-validate'; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'gateway-attached'; StepIds = ''; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'windows-no-mars'; StepIds = 'mars-install,mars-register,mars-encrypt,mars-policy'; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'server-core'; StepIds = ''; OptionalIds = ''; FindingIds = 'mars-server-core-unsupported' }
        @{ FixtureName = 'linux-host'; StepIds = ''; OptionalIds = ''; FindingIds = 'mars-windows-only' }
        @{ FixtureName = 'hyperv-host'; StepIds = ''; OptionalIds = 'mabs-protect'; FindingIds = '' }
        @{ FixtureName = 'vmware-host'; StepIds = ''; OptionalIds = 'mabs-protect'; FindingIds = '' }
        @{ FixtureName = 'defender-not-enabled'; StepIds = 'defender-review'; OptionalIds = ''; FindingIds = '' }
        @{ FixtureName = 'nas-sources'; StepIds = ''; OptionalIds = 'storage-mover-ingest,file-sync-ingest'; FindingIds = '' }
        @{ FixtureName = 'smb1-source'; StepIds = ''; OptionalIds = ''; FindingIds = 'smb1-unsupported' }
        @{ FixtureName = 'refs-volume'; StepIds = ''; OptionalIds = ''; FindingIds = 'file-sync-unsupported' }
        @{ FixtureName = 'limits'; StepIds = ''; OptionalIds = ''; FindingIds = 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route' }
        @{ FixtureName = 'missing-sections'; StepIds = ''; OptionalIds = ''; FindingIds = 'discovery-incomplete' }
        @{ FixtureName = 'partner-generic-keys'; StepIds = ''; OptionalIds = 'storage-mover-ingest'; FindingIds = '' }
        @{
            FixtureName = 'everything'
            StepIds = 'arc-onboard,arc-gateway-create,arc-gateway-attach,connectivity-validate,mars-install,mars-register,mars-encrypt,mars-policy,defender-review'
            OptionalIds = 'mabs-protect,storage-mover-ingest,file-sync-ingest'
            FindingIds = 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route'
        }
    )

    # A member that the rules read, given a value that the rules cannot decide: the section is named by discovery-incomplete and the decision that the member drives is not made.
    # Kind: how the value is made (see Set-ReportMember); Forbidden: ids that a guess would produce from the base report.
    $script:UndecidableRow = @(
        @{ Case = 'host.os missing'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'missing'; Forbidden = 'mars-install,mars-register,mars-encrypt,mars-policy,mars-windows-only,mars-server-core-unsupported' }
        @{ Case = 'host.os null'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'null'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.os empty'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'empty'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.os of another family'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'text:solaris'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.os in another letter case'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'text:Windows'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.os with a trailing space'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'text:windows '; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.os with a zero-width space inside'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'zwsp:windows'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.os that is a number'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'os'; Kind = 'number'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host.isServerCore that is the text false'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'isServerCore'; Kind = 'text:false'; Forbidden = 'mars-install,mars-server-core-unsupported' }
        @{ Case = 'host.isServerCore missing'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'isServerCore'; Kind = 'missing'; Forbidden = 'mars-install,mars-server-core-unsupported' }
        @{ Case = 'host.isServerCore that is a number'; Base = 'windows-no-mars'; Section = 'host'; Parent = 'host'; Member = 'isServerCore'; Kind = 'number'; Forbidden = 'mars-install,mars-server-core-unsupported' }
        @{ Case = 'host.hypervisor unknown'; Base = 'hyperv-host'; Section = 'host'; Parent = 'host'; Member = 'hypervisor'; Kind = 'text:unknown'; Forbidden = 'mabs-protect' }
        @{ Case = 'host.hypervisor of another product'; Base = 'hyperv-host'; Section = 'host'; Parent = 'host'; Member = 'hypervisor'; Kind = 'text:xen'; Forbidden = 'mabs-protect' }
        @{ Case = 'host.hypervisor in upper case'; Base = 'hyperv-host'; Section = 'host'; Parent = 'host'; Member = 'hypervisor'; Kind = 'text:HYPER-V'; Forbidden = 'mabs-protect' }
        @{ Case = 'arc.state missing'; Base = 'arc-absent'; Section = 'arc'; Parent = 'arc'; Member = 'state'; Kind = 'missing'; Forbidden = 'arc-onboard,connectivity-validate' }
        @{ Case = 'arc.state unknown'; Base = 'arc-absent'; Section = 'arc'; Parent = 'arc'; Member = 'state'; Kind = 'text:unknown'; Forbidden = 'arc-onboard,connectivity-validate' }
        @{ Case = 'arc.state in another letter case'; Base = 'arc-absent'; Section = 'arc'; Parent = 'arc'; Member = 'state'; Kind = 'text:Absent'; Forbidden = 'arc-onboard,connectivity-validate' }
        @{ Case = 'arc.state with a soft hyphen inside'; Base = 'arc-absent'; Section = 'arc'; Parent = 'arc'; Member = 'state'; Kind = 'shy:absent'; Forbidden = 'arc-onboard,connectivity-validate' }
        @{ Case = 'arc.gatewayId that is a number'; Base = 'endpoints-blocked'; Section = 'arc'; Parent = 'arc'; Member = 'gatewayId'; Kind = 'number'; Forbidden = 'arc-gateway-create,arc-gateway-attach' }
        @{ Case = 'backup.mars.registered that is the text true'; Base = 'windows-no-mars'; Section = 'backup'; Parent = 'backup.mars'; Member = 'registered'; Kind = 'text:true'; Forbidden = 'mars-install,mars-register,mars-encrypt,mars-policy' }
        @{ Case = 'backup.mars.registered null'; Base = 'windows-no-mars'; Section = 'backup'; Parent = 'backup.mars'; Member = 'registered'; Kind = 'null'; Forbidden = 'mars-install,mars-register,mars-encrypt,mars-policy' }
        @{ Case = 'backup.mars.registered missing'; Base = 'windows-no-mars'; Section = 'backup'; Parent = 'backup.mars'; Member = 'registered'; Kind = 'missing'; Forbidden = 'mars-install,mars-register,mars-encrypt,mars-policy' }
        @{ Case = 'defender.state unknown'; Base = 'defender-not-enabled'; Section = 'defender'; Parent = 'defender'; Member = 'state'; Kind = 'text:unknown'; Forbidden = 'defender-review' }
        @{ Case = 'defender.state in another letter case'; Base = 'defender-not-enabled'; Section = 'defender'; Parent = 'defender'; Member = 'state'; Kind = 'text:Not-Enabled'; Forbidden = 'defender-review' }
        @{ Case = 'defender.state missing'; Base = 'defender-not-enabled'; Section = 'defender'; Parent = 'defender'; Member = 'state'; Kind = 'missing'; Forbidden = 'defender-review' }
    )

    # A whole section made undecidable: removed, null, or a value of another shape.
    $script:SectionRow = @(
        @{ Case = 'host removed'; Base = 'windows-no-mars'; Section = 'host'; Kind = 'missing'; Forbidden = 'mars-install,mars-windows-only,mars-server-core-unsupported,mabs-protect' }
        @{ Case = 'host null'; Base = 'windows-no-mars'; Section = 'host'; Kind = 'null'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host a list'; Base = 'windows-no-mars'; Section = 'host'; Kind = 'list'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'host a text'; Base = 'windows-no-mars'; Section = 'host'; Kind = 'text:windows'; Forbidden = 'mars-install,mars-windows-only' }
        @{ Case = 'arc removed'; Base = 'arc-absent'; Section = 'arc'; Kind = 'missing'; Forbidden = 'arc-onboard,connectivity-validate' }
        @{ Case = 'arc a list'; Base = 'arc-absent'; Section = 'arc'; Kind = 'list'; Forbidden = 'arc-onboard,connectivity-validate' }
        @{ Case = 'connectivity removed'; Base = 'endpoints-blocked'; Section = 'connectivity'; Kind = 'missing'; Forbidden = 'arc-gateway-create,arc-gateway-attach,connectivity-validate' }
        @{ Case = 'connectivity null'; Base = 'endpoints-blocked'; Section = 'connectivity'; Kind = 'null'; Forbidden = 'arc-gateway-create,arc-gateway-attach' }
        @{ Case = 'connectivity a text'; Base = 'endpoints-blocked'; Section = 'connectivity'; Kind = 'text:fail'; Forbidden = 'arc-gateway-create,arc-gateway-attach' }
        @{ Case = 'backup removed'; Base = 'windows-no-mars'; Section = 'backup'; Kind = 'missing'; Forbidden = 'mars-install,mars-register,mars-encrypt,mars-policy' }
        @{ Case = 'backup a text'; Base = 'windows-no-mars'; Section = 'backup'; Kind = 'text:none'; Forbidden = 'mars-install,mars-register' }
        @{ Case = 'defender removed'; Base = 'defender-not-enabled'; Section = 'defender'; Kind = 'missing'; Forbidden = 'defender-review' }
        @{ Case = 'defender a number'; Base = 'defender-not-enabled'; Section = 'defender'; Kind = 'number'; Forbidden = 'defender-review' }
        @{ Case = 'sources removed'; Base = 'nas-sources'; Section = 'sources'; Kind = 'missing'; Forbidden = 'storage-mover-ingest,file-sync-ingest,smb1-unsupported' }
        @{ Case = 'sources a text'; Base = 'nas-sources'; Section = 'sources'; Kind = 'text:smb-share'; Forbidden = 'storage-mover-ingest,file-sync-ingest' }
        @{ Case = 'sources null'; Base = 'nas-sources'; Section = 'sources'; Kind = 'null'; Forbidden = 'storage-mover-ingest,file-sync-ingest' }
        @{ Case = 'limits removed'; Base = 'limits'; Section = 'limits'; Kind = 'missing'; Forbidden = 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route' }
        @{ Case = 'limits a text'; Base = 'limits'; Section = 'limits'; Kind = 'text:scvmm-onboarding-ended'; Forbidden = 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route' }
    )

    $script:BadOptionRow = @(
        @{ Name = 'allowPreviewSources'; Kind = 'text:true' }
        @{ Name = 'allowPreviewSources'; Kind = 'text:false' }
        @{ Name = 'allowPreviewSources'; Kind = 'text:' }
        @{ Name = 'allowPreviewSources'; Kind = 'number:1' }
        @{ Name = 'allowPreviewSources'; Kind = 'number:0' }
        @{ Name = 'allowPreviewSources'; Kind = 'list' }
        @{ Name = 'preferGateway'; Kind = 'text:true' }
        @{ Name = 'preferGateway'; Kind = 'text:false' }
        @{ Name = 'preferGateway'; Kind = 'number:1' }
        @{ Name = 'preferGateway'; Kind = 'list' }
    )

    $script:NotAnObjectRow = @(
        @{ Case = 'null'; Kind = 'null' }
        @{ Case = 'an empty string'; Kind = 'text:' }
        @{ Case = 'a text'; Kind = 'text:healthy' }
        @{ Case = 'a number'; Kind = 'number' }
        @{ Case = 'a list'; Kind = 'list' }
        @{ Case = 'a boolean'; Kind = 'bool' }
    )

    # A free-text member of the report that a canary is planted in: the output must never hold it.
    $script:FreeTextRow = @(
        @{ Parent = 'host'; Member = 'role' }
        @{ Parent = 'host'; Member = 'osVersion' }
        @{ Parent = 'host'; Member = 'architecture' }
        @{ Parent = 'arc'; Member = 'agentVersion' }
        @{ Parent = 'arc'; Member = 'gatewayId' }
        @{ Parent = 'arc'; Member = 'resourceId' }
        @{ Parent = 'backup.mars'; Member = 'version' }
        @{ Parent = 'backup.mars'; Member = 'vaultId' }
        @{ Parent = 'backup.mars'; Member = 'lastBackupAt' }
        @{ Parent = 'backup.mabs'; Member = 'version' }
        @{ Parent = 'coverage'; Member = 'reason' }
        @{ Parent = 'root'; Member = 'generatedAt' }
        @{ Parent = 'root'; Member = 'schemaVersion' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'ConnectRecommend.psm1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'recommend'
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')

    # What the file loads, and the exit code it finds, are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitCodeBefore = Get-ExitCodeState
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive

    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    # The module imports ConnectCommon itself; the tests call Test-ConnectSecretFree, so they import it too (plainly: no -Force).
    Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop

    $script:DenyTerm = @([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'deny-terms.txt')) -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    # The words of Arc Run Command, built from two pieces: no file of the group names the preview transport as text.
    $script:RunCommandPattern = '(?i)run[\s_-]*' + 'command'

    function Get-ReportTable {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' "$Name.json")) | ConvertFrom-Json -AsHashtable -Depth 20
    }

    function Get-ReportObject {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' "$Name.json")) | ConvertFrom-Json -Depth 20
    }

    # The value of a Kind of the tables above: missing is handled by the caller, the others are made here.
    function New-KindValue {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Kind)
        switch -Regex -CaseSensitive ($Kind) {
            '^null\z' { return $null }
            '^empty\z' { return '' }
            '^number\z' { return 7 }
            '^bool\z' { return $true }
            '^number:(.*)\z' { return [int]$Matches[1] }
            '^list\z' { return , @('a', 'b') }
            '^text:(.*)\z' { return [string]$Matches[1] }
            '^zwsp:(.+)\z' { $text = [string]$Matches[1]; return $text.Substring(0, 3) + [string][char]0x200B + $text.Substring(3) }
            '^shy:(.+)\z' { $text = [string]$Matches[1]; return $text.Substring(0, 3) + [string][char]0x00AD + $text.Substring(3) }
            default { throw "unknown kind '$Kind'" }
        }
    }

    # Sets (or removes) one member below a dotted parent of a report table; the parent 'root' is the report itself.
    function Set-ReportMember {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][hashtable]$Report,
            [Parameter(Mandatory)][string]$Parent,
            [Parameter(Mandatory)][string]$Member,
            [Parameter(Mandatory)][string]$Kind
        )
        $holder = $Report
        if (-not [string]::Equals($Parent, 'root', [System.StringComparison]::Ordinal)) { foreach ($part in ($Parent -split '\.')) { $holder = $holder[$part] } }
        if ([string]::Equals($Kind, 'missing', [System.StringComparison]::Ordinal)) { $holder.Remove($Member) }
        else { $holder[$Member] = New-KindValue -Kind $Kind }
    }

    function Invoke-Recommend {
        [CmdletBinding()]
        param([Parameter(Mandatory)][AllowNull()][object]$Report, [AllowNull()][object]$Options = $null)
        if ($null -eq $Options) { Get-ConnectRecommendation -Report $Report } else { Get-ConnectRecommendation -Report $Report -Options $Options }
    }

    # A list comes back whole (the leading comma), so a caller reads it with plain parentheses and never with @().
    function Get-Id {
        [CmdletBinding()]
        param([AllowNull()][object]$Item)
        , [string[]]@(@($Item) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.id })
    }

    function Split-Id {
        [CmdletBinding()]
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        if ($Text.Length -eq 0) { return , [string[]]@() }
        , [string[]]@($Text -split ',')
    }

    function ConvertTo-Canon {
        [CmdletBinding()]
        param([Parameter(Mandatory)][AllowNull()][object]$InputObject)
        ConvertTo-Json -InputObject $InputObject -Depth 12 -Compress
    }

    function Find-DenyTerm {
        [CmdletBinding()]
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string[]]$Term)
        [string[]]@($Term | Where-Object { $Text.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }

    function Get-MemberName {
        [CmdletBinding()]
        param([AllowNull()][object]$Value, [int]$Depth = 0)
        if ($null -eq $Value -or $Depth -gt 20 -or $Value -is [string]) { return }
        if ($Value -is [System.Collections.IDictionary]) { foreach ($entry in $Value.GetEnumerator()) { [string]$entry.Key; Get-MemberName -Value $entry.Value -Depth ($Depth + 1) }; return }
        if ($Value -is [System.Collections.IEnumerable]) { foreach ($item in $Value) { Get-MemberName -Value $item -Depth ($Depth + 1) }; return }
        foreach ($property in $Value.PSObject.Properties) { [string]$property.Name; Get-MemberName -Value $property.Value -Depth ($Depth + 1) }
    }

    function Get-StepTextOf {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Recommendation, [Parameter(Mandatory)][string]$Id)
        $item = @(@($Recommendation.steps) + @($Recommendation.optional) | Where-Object { [string]::Equals([string]$_.id, $Id, [System.StringComparison]::Ordinal) })
        if ($item.Count -ne 1) { throw "expected one item '$Id', found $($item.Count)" }
        $item[0]
    }

    function Get-ReportFile {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Text, [string]$Name = 'report.json')
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $path = Join-Path $folder $Name
        [System.IO.File]::WriteAllText($path, $Text, [System.Text.UTF8Encoding]::new($false))
        $path
    }

    function Get-ErrorRecord {
        [CmdletBinding()]
        param([Parameter(Mandatory)][scriptblock]$Action)
        try { & $Action; $null } catch { $_ }
    }
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    # Only what this file loaded is removed, and the modules that it did not load are made read-only while it happens (see Remove-ModuleLoadedSince).
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -Root $script:RepoRoot
}

Describe 'ConnectRecommend.psm1 as a module' {

    It 'exports the two functions of the plan and the reader of the report file, and nothing else' {
        $module = Get-Module -Name ConnectRecommend
        @($module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('Get-ConnectRecommendation', 'Read-ConnectRecommendReport', 'Test-ConnectRecommendation')
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'has the parameters of <Function> that the plan names: <Parameters>' -ForEach @(
        @{ Function = 'Get-ConnectRecommendation'; Parameters = 'Report[Object]*, Options[Object]' }
        @{ Function = 'Test-ConnectRecommendation'; Parameters = 'Recommendation[Object]*, DenyTerm[String[]]' }
        @{ Function = 'Read-ConnectRecommendReport'; Parameters = 'Path[String]*' }
    ) {
        $command = Get-Command -Name $Function -Module ConnectRecommend
        $common = [System.Management.Automation.Cmdlet]::CommonParameters + [System.Management.Automation.Cmdlet]::OptionalCommonParameters
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        $text = @($own | ForEach-Object {
                $parameter = $command.Parameters[$_]
                $mandatory = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0
                '{0}[{1}]{2}' -f $_, $parameter.ParameterType.Name, $(if ($mandatory) { '*' } else { '' })
            }) -join ', '
        $text | Should -BeExactly $Parameters
    }

    It 'imports ConnectCommon and the registry-free libraries plainly: no -Force, so a mock of another file is kept' {
        $script:ModuleText | Should -Not -Match '(?i)Import-Module[^\r\n]*-Force'
    }

    It 'holds no GUID literal but the all-zero placeholder in product scripts under src/scripts/dr-pipeline' {
        $guids = @([regex]::Matches($script:ModuleText, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value } | Where-Object { $_ -ne '00000000-0000-0000-0000-000000000000' })
        $guids.Count | Should -Be 0
    }

    It 'never names the preview transport of Arc: no word of it in the source' {
        $script:ModuleText | Should -Not -Match $script:RunCommandPattern
    }
}

Describe 'the deny-list file and its scan' {

    It 'lists the third-party product names of the program and nothing else: five names, one on each line, no comment' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'deny-terms.txt'))
        $lines = @($text -split '\r?\n' | Where-Object { $_.Length -gt 0 })
        $lines.Count | Should -Be 5
        @($lines | Sort-Object) | Should -Be @('Fabrikam', 'Litware', 'Proseware', 'Tailspin', 'Wingtip')
        foreach ($line in $lines) { $line | Should -Match '^[A-Za-z]+$' }
    }

    It 'finds each term in any letter case in a text, and nothing in a clean text (a scan that cannot fail proves nothing)' {
        foreach ($term in $script:DenyTerm) {
            foreach ($variant in @($term, $term.ToUpperInvariant(), $term.ToLowerInvariant())) {
                @(Find-DenyTerm -Text "a $variant z" -Term $script:DenyTerm) | Should -Contain $term
            }
        }
        @(Find-DenyTerm -Text 'Azure Arc, MARS and Defender for Servers' -Term $script:DenyTerm).Count | Should -Be 0
    }

    It 'matches no line of the module source, in any letter case' {
        foreach ($line in ($script:ModuleText -split '\r?\n')) { @(Find-DenyTerm -Text $line -Term $script:DenyTerm).Count | Should -Be 0 }
    }

    It 'matches no output of the synthetic report <FixtureName>, with the preview items on and off' -ForEach $script:AllFixture {
        foreach ($options in @(@{}, @{ allowPreviewSources = $true; preferGateway = $true })) {
            $json = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName) -Options $options)
            @(Find-DenyTerm -Text $json -Term $script:DenyTerm).Count | Should -Be 0
        }
    }
}

Describe 'Get-ConnectRecommendation: the shape of the answer' {

    It 'returns tier A, no partner and three lists, and nothing else, for the synthetic report <FixtureName>' -ForEach $script:AllFixture {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName)
        ($result.PSObject.Properties.Name -join ',') | Should -BeExactly 'tier,partnerRequired,steps,optional,findings'
        $result.tier | Should -BeExactly 'A'
        ($result.partnerRequired -is [bool]) | Should -BeTrue
        $result.partnerRequired | Should -BeFalse
        ($result.steps -is [array]) | Should -BeTrue
        ($result.optional -is [array]) | Should -BeTrue
        ($result.findings -is [array]) | Should -BeTrue
    }

    It 'gives each step and optional item of the synthetic report everything the members { id, kind, runsOn, why, prerequisite, maturity }, in that order' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $true }
        @(@($result.steps) + @($result.optional)).Count | Should -BeGreaterThan 8
        foreach ($item in @(@($result.steps) + @($result.optional))) {
            ($item.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,kind,runsOn,why,prerequisite,maturity'
            $item.kind | Should -BeIn @('automated', 'manual-guided')
            $item.runsOn | Should -BeIn @('control', 'host')
            $item.maturity | Should -BeIn @('ga', 'preview')
            $item.why | Should -Not -BeNullOrEmpty
            $item.prerequisite | Should -Not -BeNullOrEmpty
        }
    }

    It 'gives the synthetic report <FixtureName> the steps [<StepIds>], the optional items [<OptionalIds>] and the findings [<FindingIds>], in that order' -ForEach $script:RuleRow {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName)
        ((Get-Id -Item $result.steps) -join ',') | Should -BeExactly $StepIds
        ((Get-Id -Item $result.optional) -join ',') | Should -BeExactly $OptionalIds
        ((Get-Id -Item $result.findings) -join ',') | Should -BeExactly $FindingIds
    }

    It 'gives the same answer for a report that is a hashtable and for one that is an object, for <FixtureName>' -ForEach $script:AllFixture {
        $fromTable = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportTable -Name $FixtureName))
        $fromObject = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName))
        $fromTable | Should -BeExactly $fromObject
    }
}

Describe 'Get-ConnectRecommendation: the rules, one synthetic report each' {

    It 'puts Arc first and ends the Arc group with the connectivity check: arc-onboard, then connectivity-validate, for Arc that is <State> (synthetic)' -ForEach @(
        @{ State = 'absent'; FixtureName = 'arc-absent' }
        @{ State = 'disconnected'; FixtureName = 'arc-disconnected' }
    ) {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName)
        $onboard = Get-StepTextOf -Recommendation $result -Id 'arc-onboard'
        $onboard.kind | Should -BeExactly 'automated'
        $onboard.runsOn | Should -BeExactly 'host'
        $onboard.maturity | Should -BeExactly 'ga'
        (Get-Id -Item $result.steps)[-1] | Should -BeExactly 'connectivity-validate'
    }

    It 'adds nothing for Arc that is connected, and no connectivity check (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'healthy')
        (Get-Id -Item $result.steps) | Should -Not -Contain 'arc-onboard'
        (Get-Id -Item $result.steps) | Should -Not -Contain 'connectivity-validate'
    }

    It 'gives the gateway and the check for a blocked required endpoint, the gateway steps as automated control steps (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'endpoints-blocked')
        foreach ($id in @('arc-gateway-create', 'arc-gateway-attach')) {
            $step = Get-StepTextOf -Recommendation $result -Id $id
            $step.kind | Should -BeExactly 'automated'
            $step.runsOn | Should -BeExactly 'control'
        }
        (Get-StepTextOf -Recommendation $result -Id 'connectivity-validate').runsOn | Should -BeExactly 'host'
    }

    It 'uses generally available maturity for the gateway steps by default (synthetic)' {
        $module = Get-Module -Name ConnectRecommend
        & $module { $script:ArcGatewayMaturity } | Should -BeExactly 'ga'
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'endpoints-blocked')
        (Get-StepTextOf -Recommendation $result -Id 'arc-gateway-create').maturity | Should -BeExactly 'ga'
        (Get-StepTextOf -Recommendation $result -Id 'arc-gateway-attach').maturity | Should -BeExactly 'ga'
    }

    It 'treats a configured maturity that is not General Availability as a preview: the gateway steps leave steps[], and show in optional[] only when the owner allows preview items (synthetic)' {
        $module = Get-Module -Name ConnectRecommend
        $saved = & $module { $script:ArcGatewayMaturity }
        try {
            & $module { $script:ArcGatewayMaturity = 'preview' }
            $default = Invoke-Recommend -Report (Get-ReportObject -Name 'endpoints-blocked')
            (Get-Id -Item $default.steps) | Should -Not -Contain 'arc-gateway-create'
            (Get-Id -Item $default.optional) | Should -Not -Contain 'arc-gateway-create'
            $allowed = Invoke-Recommend -Report (Get-ReportObject -Name 'endpoints-blocked') -Options @{ allowPreviewSources = $true }
            (Get-Id -Item $allowed.steps) | Should -Not -Contain 'arc-gateway-attach'
            (Get-StepTextOf -Recommendation $allowed -Id 'arc-gateway-create').maturity | Should -BeExactly 'preview'
            (Get-StepTextOf -Recommendation $allowed -Id 'arc-gateway-attach').maturity | Should -BeExactly 'preview'
            ((Test-ConnectRecommendation -Recommendation $allowed).valid) | Should -BeTrue
        }
        finally { & $module { param($value) $script:ArcGatewayMaturity = $value } $saved }
        (Get-StepTextOf -Recommendation (Invoke-Recommend -Report (Get-ReportObject -Name 'endpoints-blocked')) -Id 'arc-gateway-create').maturity | Should -BeExactly 'ga'
    }

    It 'does not add a gateway for a machine that already has one, whatever the endpoints say (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'gateway-attached')
        (Get-Id -Item $result.steps) | Should -Not -Contain 'arc-gateway-create'
        (Get-Id -Item $result.steps) | Should -Not -Contain 'arc-gateway-attach'
        (Get-Id -Item $result.steps) | Should -Not -Contain 'connectivity-validate'
    }

    It 'does not count the check of the gateway endpoint set as a blocked required endpoint: a gateway cannot fix a blocked gateway (synthetic)' {
        $report = Get-ReportTable -Name 'healthy'
        $report['connectivity']['checks'] = @(@{ id = 'endpoint-gateway-set'; state = 'fail'; reason = 'blocked' }, @{ id = 'endpoint-management'; state = 'pass'; reason = '' })
        (Get-Id -Item (Invoke-Recommend -Report $report).steps).Count | Should -Be 0
    }

    It 'gives the gateway for a machine that already passes every check, when the owner prefers it, and not otherwise (synthetic)' {
        $preferred = Invoke-Recommend -Report (Get-ReportObject -Name 'healthy') -Options @{ preferGateway = $true }
        ((Get-Id -Item $preferred.steps) -join ',') | Should -BeExactly 'arc-gateway-create,arc-gateway-attach,connectivity-validate'
        $notPreferred = Invoke-Recommend -Report (Get-ReportObject -Name 'healthy') -Options @{ preferGateway = $false }
        (Get-Id -Item $notPreferred.steps).Count | Should -Be 0
    }

    It 'reads a check that could not run as undecidable and never as blocked: the connectivity section is incomplete (synthetic)' {
        $report = Get-ReportTable -Name 'healthy'
        $report['connectivity']['checks'] = @(@{ id = 'endpoint-management'; state = 'unavailable'; reason = 'engine-error' })
        $result = Invoke-Recommend -Report $report
        (Get-Id -Item $result.steps).Count | Should -Be 0
        (Get-Id -Item $result.findings) | Should -Contain 'discovery-incomplete'
        @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })[0].sections | Should -Contain 'connectivity'
    }

    It 'gives the four MARS steps for a Windows machine that is not Server Core and has no registered agent, host steps, with the encryption and the policy as manual steps (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'windows-no-mars')
        foreach ($row in @(@('mars-install', 'automated'), @('mars-register', 'automated'), @('mars-encrypt', 'manual-guided'), @('mars-policy', 'manual-guided'))) {
            $step = Get-StepTextOf -Recommendation $result -Id $row[0]
            $step.kind | Should -BeExactly $row[1]
            $step.runsOn | Should -BeExactly 'host'
            $step.maturity | Should -BeExactly 'ga'
        }
    }

    It 'still gives the MARS steps for an agent that is installed and not registered, and none for one that is registered (synthetic)' {
        $installed = Get-ReportTable -Name 'windows-no-mars'
        $installed['backup']['mars']['installed'] = $true
        ((Get-Id -Item (Invoke-Recommend -Report $installed).steps) -join ',') | Should -BeExactly 'mars-install,mars-register,mars-encrypt,mars-policy'
        (Get-Id -Item (Invoke-Recommend -Report (Get-ReportObject -Name 'healthy')).steps).Count | Should -Be 0
    }

    It 'makes the encryption an owner-operated host step: its text names the portal as the only place that generates the Security PIN, and it holds no PIN, passphrase or credential (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'windows-no-mars')
        $step = Get-StepTextOf -Recommendation $result -Id 'mars-encrypt'
        $text = $step.why + ' ' + $step.prerequisite
        $text | Should -Match '(?i)Security PIN'
        $text | Should -Match '(?i)only place'
        $text | Should -Match '(?i)portal'
        (Test-ConnectSecretFree -InputObject $step).clean | Should -BeTrue
        @($step.PSObject.Properties.Name | Where-Object { $_ -match '(?i)pin|passphrase|secret|credential|password|token' }).Count | Should -Be 0
        $text | Should -Not -Match '[0-9]{6,}'
    }

    It 'gives the finding mars-server-core-unsupported for Server Core, with no MARS step, and points to Azure File Sync and to a MABS protection agent (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'server-core')
        (Get-Id -Item $result.steps).Count | Should -Be 0
        $finding = @($result.findings | Where-Object { $_.id -ceq 'mars-server-core-unsupported' })
        $finding.Count | Should -Be 1
        $finding[0].remediation | Should -Match 'Azure File Sync'
        $finding[0].remediation | Should -Match 'MABS'
    }

    It 'gives the finding mars-windows-only for a <Os> host, with no MARS step, and points to Azure Storage Mover (synthetic)' -ForEach @(
        @{ Os = 'linux' }
        @{ Os = 'macos' }
    ) {
        $report = Get-ReportTable -Name 'linux-host'
        $report['host']['os'] = $Os
        $result = Invoke-Recommend -Report $report
        (Get-Id -Item $result.steps).Count | Should -Be 0
        $finding = @($result.findings | Where-Object { $_.id -ceq 'mars-windows-only' })
        $finding.Count | Should -Be 1
        $finding[0].remediation | Should -Match 'Azure Storage Mover'
        $finding[0].remediation | Should -Match 'NFS or SMB'
    }

    It 'gives an optional manual host item mabs-protect for a <Hypervisor> host, labelled with the requirements of MABS v4 (synthetic)' -ForEach @(
        @{ Hypervisor = 'hyper-v'; FixtureName = 'hyperv-host' }
        @{ Hypervisor = 'vmware'; FixtureName = 'vmware-host' }
    ) {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName)
        (Get-Id -Item $result.steps) | Should -Not -Contain 'mabs-protect'
        $item = Get-StepTextOf -Recommendation $result -Id 'mabs-protect'
        $item.kind | Should -BeExactly 'manual-guided'
        $item.maturity | Should -BeExactly 'ga'
        $label = $item.why + ' ' + $item.prerequisite
        foreach ($word in @('MABS v4', 'Windows Server 2022', '2019', 'Server Core', 'dedicated')) { $label | Should -Match ([regex]::Escape($word)) }
    }

    It 'gives no MABS item for a host with no hypervisor (synthetic)' {
        (Get-Id -Item (Invoke-Recommend -Report (Get-ReportObject -Name 'healthy')).optional).Count | Should -Be 0
    }

    It 'gives a manual control step defender-review, never an automated one, when Defender for Servers is not enabled (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'defender-not-enabled')
        $step = Get-StepTextOf -Recommendation $result -Id 'defender-review'
        $step.kind | Should -BeExactly 'manual-guided'
        $step.runsOn | Should -BeExactly 'control'
        (Get-Id -Item $result.steps)[-1] | Should -BeExactly 'defender-review'
    }

    It 'names the two ingest paths of the file sources by the module ids only, once each, in the order of the rules and not of the input (synthetic)' {
        $report = Get-ReportTable -Name 'nas-sources'
        $report['sources'] = @(@{ kind = 'windows-volume'; name = 'v1'; fileSystem = 'ntfs' }, @{ kind = 'smb-share'; name = 's1'; protocol = 'smb2' }, @{ kind = 's3-bucket'; name = 'b1' }, @{ kind = 'smb-share'; name = 's2'; protocol = 'smb3' }, @{ kind = 'windows-volume'; name = 'v2'; fileSystem = 'ntfs' })
        $result = Invoke-Recommend -Report $report
        ((Get-Id -Item $result.optional) -join ',') | Should -BeExactly 'storage-mover-ingest,file-sync-ingest'
        (Get-Id -Item $result.steps).Count | Should -Be 0
    }

    It 'never gives File Sync for a share or a bucket, and Storage Mover only for those, whatever the file system says (synthetic)' {
        foreach ($source in @(@{ kind = 'smb-share'; name = 's'; protocol = 'smb3'; fileSystem = 'ntfs' }, @{ kind = 'nfs-export'; name = 'n'; protocol = 'nfs3'; fileSystem = 'ntfs' }, @{ kind = 's3-bucket'; name = 'b'; fileSystem = 'ntfs' })) {
            $report = Get-ReportTable -Name 'healthy'
            $report['sources'] = @($source)
            ((Get-Id -Item (Invoke-Recommend -Report $report).optional) -join ',') | Should -BeExactly 'storage-mover-ingest'
        }
        $report = Get-ReportTable -Name 'healthy'
        $report['sources'] = @(@{ kind = 'windows-volume'; name = 'v'; protocol = 'smb3'; fileSystem = 'ntfs' })
        ((Get-Id -Item (Invoke-Recommend -Report $report).optional) -join ',') | Should -BeExactly 'file-sync-ingest'
    }

    It 'gives the finding smb1-unsupported for an SMB 1.x share and no Storage Mover item for it (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'smb1-source')
        (Get-Id -Item $result.optional).Count | Should -Be 0
        @($result.findings | Where-Object { $_.id -ceq 'smb1-unsupported' }).Count | Should -Be 1
    }

    It 'gives the finding file-sync-unsupported, once, for a ReFS or FAT volume, and no File Sync item (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'refs-volume')
        (Get-Id -Item $result.optional).Count | Should -Be 0
        @($result.findings | Where-Object { $_.id -ceq 'file-sync-unsupported' }).Count | Should -Be 1
    }

    It 'passes the discovery limits through as findings in a fixed order: SCVMM names Arc-enabled servers as the path, Arc SQL is not vaulted, Azure Local names the MABS route and never says absent (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'limits')
        ((Get-Id -Item $result.findings) -join ',') | Should -BeExactly 'scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route'
        $text = @{}
        foreach ($finding in $result.findings) { $text[[string]$finding.id] = $finding.title + ' ' + $finding.remediation }
        $text['scvmm-onboarding-ended'] | Should -Match 'Arc-enabled servers'
        $text['arc-sql-not-vaulted'] | Should -Match '(?i)not stored in a vault'
        $text['azure-local-mabs-route'] | Should -Match 'MABS'
        $text['azure-local-mabs-route'] | Should -Match 'not stated either way'
        foreach ($key in $text.Keys) { $text[$key] | Should -Not -Match '(?i)absent' }
    }

    It 'puts the findings in one fixed order, whatever the report holds: the incomplete sections first, then the host findings, the source findings and the limits, for <Case> (synthetic)' -ForEach @(
        @{ Case = 'a Linux host'; Edit = 'linux'; Expected = 'discovery-incomplete,mars-windows-only,smb1-unsupported,file-sync-unsupported,scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route' }
        @{ Case = 'a Server Core host'; Edit = 'server-core'; Expected = 'discovery-incomplete,mars-server-core-unsupported,smb1-unsupported,file-sync-unsupported,scvmm-onboarding-ended,arc-sql-not-vaulted,azure-local-mabs-route' }
    ) {
        $report = Get-ReportTable -Name 'limits'
        if ($Edit -ceq 'linux') { $report['host']['os'] = 'linux' } else { $report['host']['isServerCore'] = $true }
        $report['sources'] = @(@{ kind = 'windows-volume'; name = 'v1'; fileSystem = 'refs' }, @{ kind = 'smb-share'; name = 's1'; protocol = 'smb1' })
        $report.Remove('defender')
        ((Get-Id -Item (Invoke-Recommend -Report $report).findings) -join ',') | Should -BeExactly $Expected
    }

    It 'never says absent in any text of any answer: the absence of the native Azure Local VM backup is not stated either way (synthetic)' {
        foreach ($name in @('limits', 'everything', 'healthy', 'server-core', 'linux-host')) {
            $json = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name $name) -Options @{ allowPreviewSources = $true; preferGateway = $true })
            $json | Should -Not -Match '(?i)absent'
        }
    }

    It 'gives the whole ordered plan for the report that holds every rule: Arc, gateway, connectivity, MARS, Defender (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'everything')
        ((Get-Id -Item $result.steps) -join ',') | Should -BeExactly 'arc-onboard,arc-gateway-create,arc-gateway-attach,connectivity-validate,mars-install,mars-register,mars-encrypt,mars-policy,defender-review'
        ((Get-Id -Item $result.optional) -join ',') | Should -BeExactly 'mabs-protect,storage-mover-ingest,file-sync-ingest'
        $ids = (Get-Id -Item $result.steps) + (Get-Id -Item $result.optional)
        ($ids | Sort-Object -Unique).Count | Should -Be $ids.Count
    }

    It 'spells the ten public step ids exactly: the ones that the install plan uses (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'everything')
        $ids = (Get-Id -Item $result.steps) + @('mabs-protect')
        ($ids | Sort-Object) | Should -Be @('arc-gateway-attach', 'arc-gateway-create', 'arc-onboard', 'connectivity-validate', 'defender-review', 'mabs-protect', 'mars-encrypt', 'mars-install', 'mars-policy', 'mars-register')
    }
}

Describe 'Get-ConnectRecommendation: preview items and the options' {

    It 'offers no preview item at all by default, for any synthetic report: <FixtureName>' -ForEach $script:AllFixture {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName)
        @(@($result.steps) + @($result.optional) | Where-Object { $_.maturity -cne 'ga' }).Count | Should -Be 0
    }

    It 'offers the preview items only in optional[], labelled preview, when the owner allows them, and never in steps[] (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $true }
        $preview = @(@($result.steps) + @($result.optional) | Where-Object { $_.maturity -ceq 'preview' })
        ((Get-Id -Item $preview) -join ',') | Should -BeExactly 'arc-sql-backup,storage-mover-preview-sources'
        @($result.steps | Where-Object { $_.maturity -cne 'ga' }).Count | Should -Be 0
        foreach ($item in $preview) { $result.optional | Should -Contain $item }
        ((Get-Id -Item $result.optional) -join ',') | Should -BeExactly 'mabs-protect,storage-mover-ingest,file-sync-ingest,arc-sql-backup,storage-mover-preview-sources'
    }

    It 'offers Arc SQL backup only when the report shows an Arc SQL limit, and the preview sources only when the report has a file source (synthetic)' {
        $none = Invoke-Recommend -Report (Get-ReportObject -Name 'healthy') -Options @{ allowPreviewSources = $true }
        (Get-Id -Item $none.optional).Count | Should -Be 0
        $sql = Invoke-Recommend -Report (Get-ReportObject -Name 'limits') -Options @{ allowPreviewSources = $true }
        ((Get-Id -Item $sql.optional) -join ',') | Should -BeExactly 'arc-sql-backup'
        $files = Invoke-Recommend -Report (Get-ReportObject -Name 'nas-sources') -Options @{ allowPreviewSources = $true }
        ((Get-Id -Item $files.optional) -join ',') | Should -BeExactly 'storage-mover-ingest,file-sync-ingest,storage-mover-preview-sources'
    }

    It 'keeps the Arc SQL limit as a finding when the preview items are off, and gives no item (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'limits')
        (Get-Id -Item $result.optional).Count | Should -Be 0
        (Get-Id -Item $result.findings) | Should -Contain 'arc-sql-not-vaulted'
    }

    It 'has no member named required in any answer, and no item whose text says it is required, for <FixtureName>, with every option on (synthetic)' -ForEach $script:AllFixture {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName) -Options @{ allowPreviewSources = $true; preferGateway = $true }
        @(Get-MemberName -Value $result | Where-Object { $_ -match '(?i)^required$' }).Count | Should -Be 0
    }

    It 'never offers Arc Run Command: no word of it in any text of any answer, with every option on (synthetic)' {
        foreach ($name in @('everything', 'nas-sources', 'limits', 'hyperv-host')) {
            ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name $name) -Options @{ allowPreviewSources = $true; preferGateway = $true }) | Should -Not -Match $script:RunCommandPattern
        }
    }

    It 'takes no option as a boolean from a text or a number: <Name> as <Kind> is a ConnectConfigError, and the preview items stay off (synthetic)' -ForEach $script:BadOptionRow {
        $options = @{}
        $options[$Name] = New-KindValue -Kind $Kind
        { Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options $options } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'reads a null or an absent option as its default, ignores an option that it does not know and an option in another letter case (synthetic)' {
        $default = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything'))
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $null; preferGateway = $null }) | Should -BeExactly $default
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ reportPath = 'a path that is not read'; other = 1 }) | Should -BeExactly $default
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ AllowPreviewSources = $true }) | Should -BeExactly $default
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options ([ordered]@{ allowPreviewSources = $false })) | Should -BeExactly $default
    }

    It 'refuses an options value that is not a dictionary, with ConnectConfigError and a message that holds nothing of it (synthetic)' {
        $record = Get-ErrorRecord -Action { Get-ConnectRecommendation -Report (Get-ReportObject -Name 'healthy') -Options 'a text with a secret-shaped word' }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $record.Exception.Message | Should -Not -Match 'secret-shaped'
    }
}

Describe 'Get-ConnectRecommendation: a section that is missing or cannot be decided is discovery-incomplete, never a guess' {

    It 'names the sections that the synthetic report lacks, in a fixed order, and makes no guess from them' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'missing-sections')
        $finding = @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $finding.Count | Should -Be 1
        ($finding[0].sections -join ',') | Should -BeExactly 'connectivity,backup,defender,sources,limits'
        $finding[0].severity | Should -BeExactly 'low'
        (Get-Id -Item $result.steps).Count | Should -Be 0
        (Get-Id -Item $result.optional).Count | Should -Be 0
    }

    It 'names every section for an empty report, and gives tier A with nothing else (synthetic)' {
        $result = Invoke-Recommend -Report @{}
        $result.tier | Should -BeExactly 'A'
        (@($result.findings)[0].sections -join ',') | Should -BeExactly 'host,arc,connectivity,backup,defender,sources,limits'
        (Get-Id -Item $result.steps).Count | Should -Be 0
        (Get-Id -Item $result.optional).Count | Should -Be 0
    }

    It 'has no finding discovery-incomplete for a complete report, a partial host-only report included, whatever each synthetic report is: <FixtureName>' -ForEach @(
        @{ FixtureName = 'healthy' }
        @{ FixtureName = 'host-only-partial' }
        @{ FixtureName = 'everything' }
        @{ FixtureName = 'nas-sources' }
    ) {
        (Get-Id -Item (Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName)).findings) | Should -Not -Contain 'discovery-incomplete'
    }

    It 'cannot decide <Case>: the finding names the section <Section> and the guess that the member drives is not made (synthetic)' -ForEach $script:UndecidableRow {
        $report = Get-ReportTable -Name $Base
        Set-ReportMember -Report $report -Parent $Parent -Member $Member -Kind $Kind
        $result = Invoke-Recommend -Report $report
        $finding = @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $finding.Count | Should -Be 1
        $finding[0].sections | Should -Contain $Section
        $ids = (Get-Id -Item $result.steps) + (Get-Id -Item $result.optional) + (Get-Id -Item $result.findings)
        foreach ($bannedId in (Split-Id -Text $Forbidden)) { $ids | Should -Not -Contain $bannedId }
    }

    It 'cannot decide <Case>: the finding names the section <Section> and the decisions of that section are not made (synthetic)' -ForEach $script:SectionRow {
        $report = Get-ReportTable -Name $Base
        $report.Remove($Section)
        if (-not [string]::Equals($Kind, 'missing', [System.StringComparison]::Ordinal)) { $report[$Section] = New-KindValue -Kind $Kind }
        $result = Invoke-Recommend -Report $report
        $finding = @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $finding.Count | Should -Be 1
        $finding[0].sections | Should -Contain $Section
        $ids = (Get-Id -Item $result.steps) + (Get-Id -Item $result.optional) + (Get-Id -Item $result.findings)
        foreach ($bannedId in (Split-Id -Text $Forbidden)) { $ids | Should -Not -Contain $bannedId }
    }

    It 'premise: a culture compare accepts a zero-width space and a soft hyphen, and the ordinal compare does not, so the rows above can fail' {
        ('windows' -ceq ('win' + [string][char]0x200B + 'dows')) | Should -BeTrue -Because 'this machine compares with the culture rules'
        [string]::Equals('windows', ('win' + [string][char]0x200B + 'dows'), [System.StringComparison]::Ordinal) | Should -BeFalse
        ('absent' -ceq ('abs' + [string][char]0x00AD + 'ent')) | Should -BeTrue
    }

    It 'still uses the part of a section that it can decide: a known limit passes through next to an entry that it does not know (synthetic)' {
        $report = Get-ReportTable -Name 'healthy'
        $report['limits'] = @(@{ id = 'arc-sql-not-vaulted' }, @{ id = 'a-limit-of-a-later-version' })
        $result = Invoke-Recommend -Report $report
        (Get-Id -Item $result.findings) | Should -Contain 'arc-sql-not-vaulted'
        @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })[0].sections | Should -Contain 'limits'
        ConvertTo-Canon -InputObject $result | Should -Not -Match 'later-version'
    }

    It 'cannot decide a source of a kind that it does not know, or one whose protocol does not belong to its kind, and still uses the sources that it can (synthetic)' {
        foreach ($source in @(@{ kind = 'unknown'; name = 'x' }, @{ kind = 'gcs-bucket'; name = 'x' }, @{ kind = 'smb-share'; name = 'x'; protocol = 'nfs3' }, @{ kind = 'nfs-export'; name = 'x'; protocol = 'smb3' }, @{ kind = 'smb-share'; name = 'x'; protocol = 'smb9' }, @{ kind = 'windows-volume'; name = 'x' }, @{ kind = 'windows-volume'; name = 'x'; fileSystem = 'zfs' }, 'a text', 7)) {
            $report = Get-ReportTable -Name 'healthy'
            $report['sources'] = @(@{ kind = 's3-bucket'; name = 'b' }, $source)
            $result = Invoke-Recommend -Report $report
            ((Get-Id -Item $result.optional) -join ',') | Should -BeExactly 'storage-mover-ingest'
            @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })[0].sections | Should -Contain 'sources'
        }
    }

    It 'cannot decide a connectivity check that has no id, no state or a state outside the four, and uses the checks that it can (synthetic)' {
        foreach ($check in @(@{ state = 'fail' }, @{ id = 'endpoint-x' }, @{ id = 'endpoint-x'; state = 'maybe' }, @{ id = 'endpoint-x'; state = 'FAIL' }, 'a text', 7)) {
            $report = Get-ReportTable -Name 'healthy'
            $report['connectivity']['checks'] = @(@{ id = 'endpoint-management'; state = 'fail'; reason = 'blocked' }, $check)
            $result = Invoke-Recommend -Report $report
            ((Get-Id -Item $result.steps) -join ',') | Should -BeExactly 'arc-gateway-create,arc-gateway-attach,connectivity-validate'
            @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })[0].sections | Should -Contain 'connectivity'
        }
    }

    It 'reads a check list that holds one check as a list, and a report whose lists are empty as complete (synthetic)' {
        $report = Get-ReportTable -Name 'healthy'
        $report['connectivity']['checks'] = @(@{ id = 'endpoint-management'; state = 'fail'; reason = 'blocked' })
        ((Get-Id -Item (Invoke-Recommend -Report $report).steps) -join ',') | Should -BeExactly 'arc-gateway-create,arc-gateway-attach,connectivity-validate'
        $report['connectivity']['checks'] = @()
        $result = Invoke-Recommend -Report $report
        (Get-Id -Item $result.findings) | Should -Not -Contain 'discovery-incomplete'
    }

    It 'refuses a report that is not an object with ConnectConfigError, a message that holds nothing of the input, and no answer: <Case>' -ForEach $script:NotAnObjectRow {
        $value = New-KindValue -Kind $Kind
        $record = Get-ErrorRecord -Action { Get-ConnectRecommendation -Report $value }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $record.Exception.Message | Should -Not -Match 'healthy'
    }
}

Describe 'Get-ConnectRecommendation: the same report gives the same plan, and the answer is its own' {

    It 'gives the same answer twice for the synthetic report <FixtureName>, with the options off and on' -ForEach $script:AllFixture {
        foreach ($options in @(@{}, @{ allowPreviewSources = $true; preferGateway = $true })) {
            $first = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName) -Options $options)
            $second = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName) -Options $options)
            $first | Should -BeExactly $second
        }
    }

    It 'gives the same answer when the members of every object and the entries of every list are in another order, for <FixtureName> (synthetic)' -ForEach @(
        @{ FixtureName = 'everything' }
        @{ FixtureName = 'limits' }
        @{ FixtureName = 'nas-sources' }
        @{ FixtureName = 'endpoints-blocked' }
    ) {
        $reverse = {
            param($Value)
            if ($Value -is [System.Collections.IDictionary]) {
                $copy = [ordered]@{}
                foreach ($key in @($Value.Keys | Sort-Object -Descending)) { $copy[$key] = & $reverse $Value[$key] }
                return $copy
            }
            if ($Value -is [System.Collections.IList]) { $items = @($Value | ForEach-Object { & $reverse $_ }); [array]::Reverse($items); return , $items }
            $Value
        }
        $report = Get-ReportTable -Name $FixtureName
        $reordered = & $reverse $report
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report $reordered -Options @{ allowPreviewSources = $true }) | Should -BeExactly (ConvertTo-Canon -InputObject (Invoke-Recommend -Report $report -Options @{ allowPreviewSources = $true }))
    }

    It 'shares no object between two answers: changing the first changes neither the second nor the next call (synthetic)' {
        $first = Invoke-Recommend -Report (Get-ReportObject -Name 'everything')
        $reference = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything'))
        $first.steps[0].why = 'changed'
        $first.findings[0].title = 'changed'
        $first.steps = @()
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) | Should -BeExactly $reference
    }

    It 'does not change the report that it reads: the report is the same before and after, whatever the options (synthetic)' {
        $report = Get-ReportTable -Name 'everything'
        $before = ConvertTo-Canon -InputObject $report
        $null = Invoke-Recommend -Report $report -Options @{ allowPreviewSources = $true; preferGateway = $true }
        ConvertTo-Canon -InputObject $report | Should -BeExactly $before
    }
}

Describe 'Get-ConnectRecommendation: a partner is never needed, never read and never echoed' {

    It 'gives the answer of the plain report for a report that carries generic partner keys at the top, in a section and in a source (synthetic)' {
        $plain = Get-ReportTable -Name 'partner-generic-keys'
        foreach ($key in @('partnerDetected', 'partners', 'recommendation')) { $plain.Remove($key) }
        $plain['host'].Remove('partnerAgent')
        $plain['backup'].Remove('partnerRepository')
        $plain['sources'][0].Remove('partnerTarget')
        $expected = ConvertTo-Canon -InputObject (Invoke-Recommend -Report $plain)
        $actual = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'partner-generic-keys'))
        $actual | Should -BeExactly $expected
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportTable -Name 'partner-generic-keys')) | Should -BeExactly $expected
    }

    It 'echoes no word of a partner key: the answer holds no member or text that starts with partner but the one pinned member partnerRequired (synthetic)' {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name 'partner-generic-keys') -Options @{ allowPreviewSources = $true }
        @(Get-MemberName -Value $result | Where-Object { $_ -match '(?i)partner' }) | Should -Be @('partnerRequired')
        $json = ConvertTo-Canon -InputObject $result
        $json | Should -Not -Match 'agent-one'
        $json | Should -Not -Match 'agent-two'
        $json | Should -Not -Match '(?i)partner(?!Required)'
    }

    It 'ignores a key spelled like a third-party product name from the deny-list, at the top, in a section and in a source, and never echoes it (synthetic)' {
        $expected = ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportTable -Name 'nas-sources'))
        foreach ($term in $script:DenyTerm) {
            foreach ($spelling in @($term, $term.ToUpperInvariant(), $term.ToLowerInvariant())) {
                $report = Get-ReportTable -Name 'nas-sources'
                $report[$spelling] = @{ detected = $true; type = 'agent' }
                $report['host'][$spelling] = $true
                $report['backup'][$spelling] = @{ detected = $true }
                $report['sources'][0][$spelling] = $spelling
                $report['partners'] = @{ $spelling = @{ detected = $true } }
                $report['recommendation'] = @{ tier = 'AB'; partnerDetected = $true }
                $actual = ConvertTo-Canon -InputObject (Invoke-Recommend -Report $report)
                $actual | Should -BeExactly $expected
                @(Find-DenyTerm -Text $actual -Term $script:DenyTerm).Count | Should -Be 0
            }
        }
    }

    It 'gives tier A and partnerRequired false even when the report is the output of the old script that recommends tier AB (synthetic)' {
        $report = Get-ReportTable -Name 'healthy'
        $report['recommendation'] = [ordered]@{ tier = 'AB'; description = 'Tier A+B'; partnerDetected = $true }
        $report['partners'] = [ordered]@{ one = @{ detected = $true } }
        $result = Invoke-Recommend -Report $report
        $result.tier | Should -BeExactly 'A'
        $result.partnerRequired | Should -BeFalse
    }
}

Describe 'Get-ConnectRecommendation: nothing of the report is echoed' {

    It 'holds a canary planted in <Parent>.<Member> of the report out of the answer and the answer clean for the secret check (synthetic)' -ForEach $script:FreeTextRow {
        foreach ($name in @('everything', 'host-only-partial')) {
            $canary = New-ConnectCanary -Kind jwt
            $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
            $report = Get-ReportTable -Name $name
            $holder = $report
            if (-not [string]::Equals($Parent, 'root', [System.StringComparison]::Ordinal)) { foreach ($part in ($Parent -split '\.')) { $holder = $holder[$part] } }
            $holder[$Member] = $canary
            $result = Invoke-Recommend -Report $report -Options @{ allowPreviewSources = $true }
            $json = ConvertTo-Canon -InputObject $result
            $json.Contains($unique) | Should -BeFalse
            (Test-ConnectSecretFree -InputObject $result).clean | Should -BeTrue
        }
    }

    It 'holds a canary in the name of a share and in the name of an extra member out of the answer (synthetic)' {
        $canary = New-ConnectCanary -Kind sas
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $report = Get-ReportTable -Name 'nas-sources'
        $report['sources'][0]['name'] = $canary
        $report['extra-' + $unique.Substring(0, 12)] = $canary
        $json = ConvertTo-Canon -InputObject (Invoke-Recommend -Report $report -Options @{ allowPreviewSources = $true })
        $json.Contains($unique) | Should -BeFalse
        $json.Contains($unique.Substring(0, 12)) | Should -BeFalse
    }

    It 'holds a secret in no step text of any synthetic report: <FixtureName>' -ForEach $script:AllFixture {
        $result = Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName) -Options @{ allowPreviewSources = $true; preferGateway = $true }
        (Test-ConnectSecretFree -InputObject $result).clean | Should -BeTrue
    }

    It 'writes to no stream and returns exactly one object (synthetic)' {
        $output = @(Get-ConnectRecommendation -Report (Get-ReportObject -Name 'everything') 4>&1 3>&1 2>&1 5>&1 6>&1)
        $output.Count | Should -Be 1
        $output[0].tier | Should -BeExactly 'A'
    }
}

Describe 'Test-ConnectRecommendation: the rules of the answer, as a check' {

    It 'accepts the answer for the synthetic report <FixtureName>, with the options off and on' -ForEach $script:AllFixture {
        foreach ($options in @(@{}, @{ allowPreviewSources = $true; preferGateway = $true })) {
            $check = Test-ConnectRecommendation -Recommendation (Invoke-Recommend -Report (Get-ReportObject -Name $FixtureName) -Options $options)
            ($check.PSObject.Properties.Name -join ',') | Should -BeExactly 'valid,problems'
            $check.valid | Should -BeTrue
            @($check.problems).Count | Should -Be 0
        }
    }

    It 'accepts an answer that went through JSON and back (synthetic)' {
        $json = ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $true }) -Depth 12
        (Test-ConnectRecommendation -Recommendation ($json | ConvertFrom-Json -Depth 12)).valid | Should -BeTrue
        (Test-ConnectRecommendation -Recommendation ($json | ConvertFrom-Json -AsHashtable -Depth 12)).valid | Should -BeTrue
    }

    It 'refuses a partner key that is echoed, at the top, in a section and in an item, naming the place and never the value' {
        foreach ($place in @('top', 'item', 'finding')) {
            $copy = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
            switch ($place) {
                'top' { $copy['partners'] = @{ detected = $true } }
                'item' { $copy['steps'][0]['partnerAgent'] = 'agent-one' }
                'finding' { $copy['findings'][0]['partnerDetected'] = $true }
            }
            $check = Test-ConnectRecommendation -Recommendation $copy
            $check.valid | Should -BeFalse
            (@($check.problems) -join '; ') | Should -Match '(?i)partner'
            (@($check.problems) -join '; ') | Should -Not -Match 'agent-one'
        }
    }

    It 'refuses a required preview item: a member required, and a preview item in steps[], and an item labelled ga that is a preview one' {
        $base = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $true }) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $required = (ConvertTo-Json -InputObject $base -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $required['optional'][-1]['required'] = $true
        $check = Test-ConnectRecommendation -Recommendation $required
        $check.valid | Should -BeFalse
        (@($check.problems) -join '; ') | Should -Match '(?i)required'
        $moved = (ConvertTo-Json -InputObject $base -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $moved['steps'] = @($moved['steps']) + @($moved['optional'][-1])
        $check = Test-ConnectRecommendation -Recommendation $moved
        $check.valid | Should -BeFalse
        (@($check.problems) -join '; ') | Should -Match '(?i)preview'
        $unlabelled = (ConvertTo-Json -InputObject $base -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $unlabelled['optional'][-1]['maturity'] = 'ga'
        (Test-ConnectRecommendation -Recommendation $unlabelled).valid | Should -BeFalse
    }

    It 'refuses a partner name in any text of the answer, in any letter case, when the terms are given, and says which term (not where it was found)' {
        foreach ($term in $script:DenyTerm) {
            foreach ($spelling in @($term, $term.ToUpperInvariant(), $term.ToLowerInvariant())) {
                $copy = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
                $copy['steps'][0]['why'] = "Install the $spelling agent."
                (Test-ConnectRecommendation -Recommendation $copy).valid | Should -BeTrue -Because 'with no term to look for the text is free'
                $check = Test-ConnectRecommendation -Recommendation $copy -DenyTerm $script:DenyTerm
                $check.valid | Should -BeFalse
                (@($check.problems) -join '; ') | Should -Match '(?i)deny'
            }
        }
        (Test-ConnectRecommendation -Recommendation (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -DenyTerm $script:DenyTerm).valid | Should -BeTrue
    }

    It 'refuses the answer of a report when a term hides in a member name too (synthetic)' {
        $copy = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $copy['steps'][0][$script:DenyTerm[0].ToLowerInvariant()] = 'x'
        (Test-ConnectRecommendation -Recommendation $copy -DenyTerm $script:DenyTerm).valid | Should -BeFalse
    }

    It 'refuses <Case> with a problem that names the rule (synthetic)' -ForEach @(
        @{ Case = 'tier B'; Edit = 'tier'; Value = 'B'; Rule = 'tier' }
        @{ Case = 'tier AB'; Edit = 'tier'; Value = 'AB'; Rule = 'tier' }
        @{ Case = 'tier a in lower case'; Edit = 'tier'; Value = 'a'; Rule = 'tier' }
        @{ Case = 'tier A with a zero-width space'; Edit = 'tier'; Value = "A$([char]0x200B)"; Rule = 'tier' }
        @{ Case = 'a partner that is required'; Edit = 'partnerRequired'; Value = $true; Rule = 'partnerRequired' }
        @{ Case = 'partnerRequired as the text false'; Edit = 'partnerRequired'; Value = 'false'; Rule = 'partnerRequired' }
        @{ Case = 'an unknown step id'; Edit = 'step-id'; Value = 'arc-agent-install'; Rule = 'id' }
        @{ Case = 'a step id in another letter case'; Edit = 'step-id'; Value = 'Arc-Onboard'; Rule = 'id' }
        @{ Case = 'a kind that is neither of the two'; Edit = 'step-kind'; Value = 'auto'; Rule = 'kind' }
        @{ Case = 'a runsOn that is neither of the two'; Edit = 'step-runsOn'; Value = 'cloud'; Rule = 'runsOn' }
        @{ Case = 'a maturity that is neither ga nor preview'; Edit = 'step-maturity'; Value = 'beta'; Rule = 'maturity' }
        @{ Case = 'an empty why'; Edit = 'step-why'; Value = ''; Rule = 'why' }
        @{ Case = 'an empty prerequisite'; Edit = 'step-prerequisite'; Value = ''; Rule = 'prerequisite' }
        @{ Case = 'a secret-shaped text in a step'; Edit = 'step-secret'; Value = 'secret'; Rule = 'secret' }
        @{ Case = 'a finding with an empty title'; Edit = 'finding-title'; Value = ''; Rule = 'title' }
        @{ Case = 'a finding with a severity outside the five'; Edit = 'finding-severity'; Value = 'urgent'; Rule = 'severity' }
    ) {
        $copy = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $value = $Value
        switch -Regex ($Edit) {
            '^tier\z' { $copy['tier'] = $value }
            '^partnerRequired\z' { $copy['partnerRequired'] = $value }
            '^step-secret\z' { $copy['steps'][0]['why'] = New-ConnectCanary -Kind jwt }
            '^step-(?<member>.+)\z' { $copy['steps'][0][$Matches['member']] = $value }
            '^finding-(?<member>.+)\z' { $copy['findings'][0][$Matches['member']] = $value }
        }
        $check = Test-ConnectRecommendation -Recommendation $copy
        $check.valid | Should -BeFalse
        (@($check.problems) -join '; ') | Should -Match "(?i)$Rule"
    }

    It 'refuses <Case> (synthetic)' -ForEach @(
        @{ Case = 'a member that is missing'; Edit = 'remove-findings' }
        @{ Case = 'a member that is not allowed at the top'; Edit = 'extra-top' }
        @{ Case = 'a step with a member missing'; Edit = 'remove-why' }
        @{ Case = 'a step with a member that is not allowed'; Edit = 'extra-step' }
        @{ Case = 'the same id twice'; Edit = 'duplicate' }
        @{ Case = 'steps in another order than the rules give'; Edit = 'reorder' }
        @{ Case = 'an id of optional[] in steps[]'; Edit = 'optional-in-steps' }
        @{ Case = 'a step that is repeated as the first optional item'; Edit = 'step-in-optional' }
        @{ Case = 'steps that is not a list'; Edit = 'steps-text' }
        @{ Case = 'a step that is not an object'; Edit = 'step-text' }
    ) {
        $copy = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        switch ($Edit) {
            'remove-findings' { $copy.Remove('findings') }
            'extra-top' { $copy['notes'] = 'x' }
            'remove-why' { $copy['steps'][0].Remove('why') }
            'extra-step' { $copy['steps'][0]['note'] = 'x' }
            'duplicate' { $copy['steps'] = @($copy['steps']) + @($copy['steps'][0]) }
            'reorder' { $copy['steps'] = @($copy['steps'][1], $copy['steps'][0]) + @($copy['steps'] | Select-Object -Skip 2) }
            'optional-in-steps' { $copy['steps'] = @($copy['steps']) + @($copy['optional'][0]) }
            'step-in-optional' { $copy['optional'] = @($copy['steps'][0]) + @($copy['optional']) }
            'steps-text' { $copy['steps'] = 'arc-onboard' }
            'step-text' { $copy['steps'] = @('arc-onboard') }
        }
        $check = Test-ConnectRecommendation -Recommendation $copy
        $check.valid | Should -BeFalse
        @($check.problems).Count | Should -BeGreaterThan 0
    }

    It 'refuses a recommendation that is <Case>, never throws and answers with the pair { valid, problems }' -ForEach @(
        @{ Case = 'null'; Kind = 'null' }
        @{ Case = 'a text'; Kind = 'text:A' }
        @{ Case = 'a number'; Kind = 'number' }
        @{ Case = 'a list'; Kind = 'list' }
        @{ Case = 'a boolean'; Kind = 'bool' }
    ) {
        $value = New-KindValue -Kind $Kind
        $check = Test-ConnectRecommendation -Recommendation $value
        $check.valid | Should -BeFalse
        @($check.problems).Count | Should -BeGreaterThan 0
    }

    It 'puts nothing of its input into a problem line: a canary in a text, in a member name and in an id appears in no line (synthetic)' {
        $canary = New-ConnectCanary -Kind sas
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $copy = (ConvertTo-Json -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')) -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $copy['steps'][0]['why'] = $canary
        $copy['steps'][0]['id'] = $canary
        $copy['steps'][0]['member-' + $unique] = $canary
        $copy['tier'] = $canary
        $copy['top-' + $unique] = 'x'
        $check = Test-ConnectRecommendation -Recommendation $copy -DenyTerm @($unique)
        $check.valid | Should -BeFalse
        (@($check.problems) -join "`n").Contains($unique) | Should -BeFalse
    }

    It 'knows the cases that must fail by name: a partner key echoed, a required preview item and a partner name in the output are each refused, and the control passes (synthetic)' {
        $answer = Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $true }
        $control = Test-ConnectRecommendation -Recommendation $answer -DenyTerm $script:DenyTerm
        $control.valid | Should -BeTrue
        $echoed = (ConvertTo-Json -InputObject $answer -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $echoed['partners'] = @{ x = 1 }
        (Test-ConnectRecommendation -Recommendation $echoed).valid | Should -BeFalse
        $required = (ConvertTo-Json -InputObject $answer -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $required['optional'][-1]['required'] = $true
        (Test-ConnectRecommendation -Recommendation $required).valid | Should -BeFalse
        $named = (ConvertTo-Json -InputObject $answer -Depth 12) | ConvertFrom-Json -AsHashtable -Depth 12
        $named['findings'][0]['title'] = 'A ' + $script:DenyTerm[0] + ' agent'
        (Test-ConnectRecommendation -Recommendation $named -DenyTerm $script:DenyTerm).valid | Should -BeFalse
    }
}

Describe 'Read-ConnectRecommendReport: the one reader of the report file' {

    It 'reads a valid report file and gives the same recommendation as the object that the file holds (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $report = Read-ConnectRecommendReport -Path $path
        ConvertTo-Canon -InputObject (Invoke-Recommend -Report $report) | Should -BeExactly (ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')))
    }

    It 'reads a file that starts with a byte order mark and a file with CRLF breaks (synthetic)' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'healthy.json')).Replace("`r`n", "`n").Replace("`n", "`r`n")
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $path = Join-Path $folder 'bom.json'
        [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($true))
        (Read-ConnectRecommendReport -Path $path).host.os | Should -BeExactly 'windows'
    }

    It 'refuses <Case> with ConnectConfigError and the reason <Reason>, and a message that holds no path' -ForEach @(
        @{ Case = 'no path'; Reason = 'not-set'; Kind = 'null' }
        @{ Case = 'an empty path'; Reason = 'not-set'; Kind = 'empty' }
        @{ Case = 'a path of spaces'; Reason = 'not-set'; Kind = 'blank' }
        @{ Case = 'a relative path'; Reason = 'bad-path'; Kind = 'relative' }
        @{ Case = 'a path with a dot segment'; Reason = 'bad-path'; Kind = 'dotdot' }
        @{ Case = 'a network path'; Reason = 'bad-path'; Kind = 'unc' }
        @{ Case = 'a device path'; Reason = 'bad-path'; Kind = 'device' }
        @{ Case = 'a path with a control character'; Reason = 'bad-path'; Kind = 'control' }
        @{ Case = 'a path with a zero-width space'; Reason = 'bad-path'; Kind = 'zwsp' }
        @{ Case = 'a path that does not exist'; Reason = 'not-found'; Kind = 'missing' }
        @{ Case = 'a folder'; Reason = 'not-found'; Kind = 'folder' }
        @{ Case = 'a file that is not JSON'; Reason = 'not-json'; Kind = 'notjson' }
        @{ Case = 'an empty file'; Reason = 'not-json'; Kind = 'emptyfile' }
        @{ Case = 'a file with bytes that are not UTF-8'; Reason = 'not-json'; Kind = 'badbytes' }
        @{ Case = 'a JSON list'; Reason = 'not-object'; Kind = 'list' }
        @{ Case = 'a JSON number'; Reason = 'not-object'; Kind = 'scalar' }
        @{ Case = 'a JSON null'; Reason = 'not-object'; Kind = 'jsonnull' }
        @{ Case = 'a file of more than the limit'; Reason = 'too-large'; Kind = 'large' }
    ) {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $good = Join-Path $folder 'good.json'
        [System.IO.File]::WriteAllText($good, '{}')
        $path = switch ($Kind) {
            'null' { $null }
            'empty' { '' }
            'blank' { '   ' }
            'relative' { 'good.json' }
            'dotdot' { Join-Path $folder (Join-Path 'sub' (Join-Path '..' 'good.json')) }
            'unc' { '\\server\share\report.json' }
            'device' { '\\?\' + $good }
            'control' { $good + [string][char]7 }
            'zwsp' { $good + [string][char]0x200B }
            'missing' { Join-Path $folder 'absent.json' }
            'folder' { $folder }
            'notjson' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllText($p, 'not json'); $p }
            'emptyfile' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllText($p, ''); $p }
            'badbytes' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllBytes($p, [byte[]](0x7B, 0xFF, 0xFE, 0x7D)); $p }
            'list' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllText($p, '[{"a":1}]'); $p }
            'scalar' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllText($p, '5'); $p }
            'jsonnull' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllText($p, 'null'); $p }
            'large' { $p = Join-Path $folder 'a.json'; [System.IO.File]::WriteAllText($p, '{"a":"' + ('x' * 1048576) + '"}'); $p }
        }
        $record = Get-ErrorRecord -Action { Read-ConnectRecommendReport -Path $path }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $record.Exception.Data['Reason'] | Should -BeExactly $Reason
        if ($null -ne $path -and $path.Trim().Length -gt 0) { $record.Exception.Message.Contains($folder) | Should -BeFalse }
    }

    It 'takes a file of exactly 1,048,576 bytes and refuses one byte more (synthetic)' {
        # The padding is white space: a long run of letters would itself be a secret-shaped blob.
        $document = '{"a":1}'
        $exact = Get-ReportFile -Text ($document + (' ' * (1048576 - $document.Length)))
        (Get-Item -LiteralPath $exact).Length | Should -Be 1048576
        $null = Read-ConnectRecommendReport -Path $exact
        $over = Get-ReportFile -Text ($document + (' ' * (1048577 - $document.Length)))
        (Get-Item -LiteralPath $over).Length | Should -Be 1048577
        $record = Get-ErrorRecord -Action { Read-ConnectRecommendReport -Path $over }
        $record.Exception.Data['Reason'] | Should -BeExactly 'too-large'
    }

    It 'refuses a report that holds a secret with ConnectSecretError, names no value, and leaves the file alone (synthetic)' {
        $canary = New-ConnectCanary -Kind jwt
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $report = Get-ReportTable -Name 'healthy'
        $report['host']['role'] = $canary
        $path = Get-ReportFile -Text (ConvertTo-Json -InputObject $report -Depth 12)
        $before = (Get-FileHash -LiteralPath $path).Hash
        $record = Get-ErrorRecord -Action { Read-ConnectRecommendReport -Path $path }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        $record.Exception.Data['Reason'] | Should -BeExactly 'secret'
        $record.Exception.Message.Contains($unique) | Should -BeFalse
        (Get-FileHash -LiteralPath $path).Hash | Should -BeExactly $before
    }

    It 'writes nothing: the folder of the report holds the same files after the read (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'healthy.json')))
        $folder = Split-Path -Parent $path
        $before = @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.Length, $_.LastWriteTimeUtc.Ticks })
        $null = Read-ConnectRecommendReport -Path $path
        @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.Length, $_.LastWriteTimeUtc.Ticks }) | Should -Be $before
    }
}

Describe 'connect-recommend.ps1, the stage module' {

    BeforeAll {
        $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'connect-recommend.ps1'
        $script:ScriptText = [System.IO.File]::ReadAllText($script:ScriptPath)
        Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
        Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1') -ErrorAction Stop
        Import-Module (Join-Path $script:LibDir 'StageProfile.psm1') -ErrorAction Stop
        Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop

        # The one way to a context is New-StageContext, using the public recipe for an operator-time tool.
        function New-ModuleContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param([string]$ArtifactsDir = (Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))), [Nullable[datetime]]$DeadlineUtc = $null)
            $arguments = @{
                Stage          = 'protect'
                RunId          = 'connect-20261110090000'
                SubscriptionId = '00000000-0000-0000-0000-000000000000'
                Region         = 'global'
                SourceCellRg   = 'connect-scope'
                TwinRg         = 'connect-no-twin'
                CellType       = 'validation-twin'
                ArtifactsDir   = $ArtifactsDir
            }
            if ($null -ne $DeadlineUtc) { $arguments['DeadlineUtc'] = $DeadlineUtc }
            New-StageContext @arguments
        }

        function Invoke-StageScript {
            [CmdletBinding()]
            param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight, [switch]$WhatIfRun)
            if ($Preflight) { return , @(& $script:ScriptPath -Context $Context -Options $Options -Preflight) }
            if ($WhatIfRun) { return & $script:ScriptPath -Context $Context -Options $Options -WhatIf }
            & $script:ScriptPath -Context $Context -Options $Options
        }

        function Get-FileListing {
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Folder)
            , @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks } | Sort-Object)
        }
    }

    It 'follows the public entrypoint: -Context a mandatory object, -Options a hashtable, -Preflight a switch, and nothing else mandatory' {
        $command = Get-Command -Name $script:ScriptPath
        $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
        @($command.Parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count | Should -Be 1
        $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
        $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        @($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
    }

    It 'answers -Preflight for no report with the one row customer-config, not ok, naming the option and writing nothing' {
        $context = New-ModuleContext
        $before = Get-FileListing -Folder $TestDrive
        $rows = Invoke-StageScript -Context $context -Preflight
        @($rows).Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeFalse
        $rows[0].kind | Should -BeExactly 'customer-config'
        $rows[0].message | Should -Match 'reportPath'
        $rows[0].remediation | Should -Match 'reportPath'
        ($rows[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,ok,kind,message,remediation'
        (Get-FileListing -Folder $TestDrive) | Should -Be $before
    }

    It 'answers -Preflight for a report that can be read with one passing row (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $rows = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = $path } -Preflight
        @($rows).Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeTrue
        $rows[0].kind | Should -BeExactly 'customer-config'
        $rows[0].PSObject.Properties.Name | Should -Not -Contain 'remediation'
    }

    It 'answers -Preflight, and never throws, for <Case>: a row that is not ok and a message that holds nothing of the input' -ForEach @(
        @{ Case = 'a report path that is a number'; Kind = 'number' }
        @{ Case = 'a report path that is a list'; Kind = 'list' }
        @{ Case = 'a report path that is null'; Kind = 'null' }
        @{ Case = 'a report path that is empty'; Kind = 'empty' }
        @{ Case = 'a relative report path'; Kind = 'text:report.json' }
        @{ Case = 'a report path with a dot segment'; Kind = 'text:C:\a\..\b.json' }
        @{ Case = 'a network report path'; Kind = 'text:\\server\share\r.json' }
        @{ Case = 'a report file that does not exist'; Kind = 'missing' }
        @{ Case = 'an option that is not a boolean'; Kind = 'option' }
        @{ Case = 'a report that holds a secret'; Kind = 'secret' }
        @{ Case = 'a report that is not JSON'; Kind = 'notjson' }
    ) {
        $options = @{}
        $path = $null
        switch -Regex ($Kind) {
            '^number\z' { $options['reportPath'] = 7 }
            '^list\z' { $options['reportPath'] = @('a', 'b') }
            '^null\z' { $options['reportPath'] = $null }
            '^empty\z' { $options['reportPath'] = '' }
            '^text:(?<text>.+)\z' { $options['reportPath'] = $Matches['text'] }
            '^missing\z' { $path = Join-Path $TestDrive ('no-such-' + [guid]::NewGuid().ToString('N') + '.json'); $options['reportPath'] = $path }
            '^option\z' { $path = Get-ReportFile -Text '{}'; $options['reportPath'] = $path; $options['preferGateway'] = 'yes' }
            '^secret\z' { $report = Get-ReportTable -Name 'healthy'; $report['host']['role'] = New-ConnectCanary -Kind jwt; $path = Get-ReportFile -Text (ConvertTo-Json -InputObject $report -Depth 12); $options['reportPath'] = $path }
            '^notjson\z' { $path = Get-ReportFile -Text 'not json'; $options['reportPath'] = $path }
        }
        $rows = Invoke-StageScript -Context (New-ModuleContext) -Options $options -Preflight
        @($rows).Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeFalse
        $rows[0].message | Should -Not -BeNullOrEmpty
        if ($null -ne $path) { $rows[0].message.Contains($path) | Should -BeFalse }
        (ConvertTo-Canon -InputObject $rows) | Should -Not -Match 'eyJ'
    }

    It 'answers a run with no report as unavailable(customer-config), a valid result with no finding, and writes nothing' {
        $context = New-ModuleContext
        $before = Get-FileListing -Folder $TestDrive
        $result = Invoke-StageScript -Context $context
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings).Count | Should -Be 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        (Get-FileListing -Folder $TestDrive) | Should -Be $before
    }

    It 'returns one native stage result for the synthetic report <FixtureName>: valid, stage protect, the descriptor id, class and maturity, advisory and not required, no measurement and no cost' -ForEach $script:AllFixture {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' "$FixtureName.json")))
        $result = @(Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = $path; allowPreviewSources = $true; preferGateway = $true })
        $result.Count | Should -Be 1
        $check = Test-StageModuleResult -Result $result[0]
        $check.Valid | Should -BeTrue -Because (@($check.Errors) -join '; ')
        @($check.Warnings).Count | Should -Be 0
        $result[0].schemaVersion | Should -BeExactly '2.0'
        $result[0].stage | Should -BeExactly 'protect'
        $result[0].module.id | Should -BeExactly 'connect-recommend'
        $result[0].module.class | Should -BeExactly 'operator-tool'
        $result[0].module.maturity | Should -BeExactly 'ga'
        $result[0].mode | Should -BeExactly 'advisory'
        $result[0].required | Should -BeFalse
        @($result[0].measurements).Count | Should -Be 0
        $result[0].PSObject.Properties.Name | Should -Not -Contain 'cost'
    }

    It 'gives one finding for each step, category configuration and severity info, and one for each optional item and each finding of the recommendation (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $options = @{ reportPath = $path; allowPreviewSources = $true }
        $result = Invoke-StageScript -Context (New-ModuleContext) -Options $options
        $recommendation = Invoke-Recommend -Report (Get-ReportObject -Name 'everything') -Options @{ allowPreviewSources = $true }
        $expected = @($recommendation.steps | ForEach-Object { 'step-' + $_.id }) + @($recommendation.optional | ForEach-Object { 'optional-' + $_.id }) + @($recommendation.findings | ForEach-Object { [string]$_.id })
        (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly ($expected -join ',')
        foreach ($finding in $result.findings) {
            $finding.category | Should -BeExactly 'configuration'
            $finding.severity | Should -BeExactly 'info'
            $finding.title | Should -Not -BeNullOrEmpty
        }
        @($result.findings | Where-Object { $_.id -like 'step-*' }).Count | Should -Be @($recommendation.steps).Count
    }

    It 'gives the finding discovery-incomplete the severity low, and no other finding a severity above info (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'missing-sections.json')))
        $result = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = $path }
        @($result.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })[0].severity | Should -BeExactly 'low'
        @($result.findings | Where-Object { $_.id -cne 'discovery-incomplete' -and $_.severity -cne 'info' }).Count | Should -Be 0
    }

    It 'writes the recommendation under ArtifactsDir and points every finding and the result at it: a relative path, the same plan as the function gives (synthetic)' {
        $artifacts = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $result = Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = $path }
        $result.evidence.artifactPath | Should -BeExactly 'connect-recommend/recommendation.json'
        $file = Join-Path $artifacts 'connect-recommend' 'recommendation.json'
        Test-Path -LiteralPath $file -PathType Leaf | Should -BeTrue
        $written = [System.IO.File]::ReadAllText($file)
        $written.Contains("`r") | Should -BeFalse
        $bytes = [System.IO.File]::ReadAllBytes($file)
        ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse -Because 'the file has no byte order mark'
        $bytes[$bytes.Length - 1] | Should -Be 10 -Because 'the file ends with one line feed'
        ConvertTo-Canon -InputObject ($written | ConvertFrom-Json -Depth 12) | Should -BeExactly (ConvertTo-Canon -InputObject (Invoke-Recommend -Report (Get-ReportObject -Name 'everything')))
        (Test-ConnectRecommendation -Recommendation ($written | ConvertFrom-Json -Depth 12)).valid | Should -BeTrue
        foreach ($finding in $result.findings) { $finding.evidenceRef | Should -Match '^connect-recommend/recommendation\.json#(steps|optional|findings)/' }
        @(Get-ChildItem -LiteralPath $artifacts -Recurse -File).Count | Should -Be 1
    }

    It 'writes nothing and points at nothing under -WhatIf (synthetic)' {
        $artifacts = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $result = Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = $path } -WhatIfRun
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        Test-Path -LiteralPath $artifacts | Should -BeFalse
        $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        @($result.findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }).Count | Should -Be 0
    }

    It 'writes nothing outside ArtifactsDir, and nothing at all for -Preflight (synthetic)' {
        $scratch = Join-Path $TestDrive ('scratch-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $scratch
        $artifacts = Join-Path $scratch 'artifacts'
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $reportFolder = Split-Path -Parent $path
        $beforeReport = Get-FileListing -Folder $reportFolder
        $null = Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = $path } -Preflight
        Test-Path -LiteralPath $artifacts | Should -BeFalse
        $null = Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = $path }
        @(Get-ChildItem -LiteralPath $scratch -Recurse -File | Where-Object { -not $_.FullName.StartsWith($artifacts, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0
        (Get-FileListing -Folder $reportFolder) | Should -Be $beforeReport
    }

    It 'writes nothing and points at nothing when the context has no artifacts folder: an empty path is never a folder to write to, whatever the working directory (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $work = Join-Path $TestDrive ('cwd-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $work
        Push-Location -LiteralPath $work
        try {
            foreach ($empty in @('', $null)) {
                $context = New-ModuleContext
                $context.ArtifactsDir = $empty
                $result = Invoke-StageScript -Context $context -Options @{ reportPath = $path }
                (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
                $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
                @($result.findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }).Count | Should -Be 0
            }
            @(Get-ChildItem -LiteralPath $work -Force).Count | Should -Be 0
        }
        finally { Pop-Location }
    }

    It 'reports the coverage by the sections that it could read: <Fixture> is <State>, <Inspected> of 7 inspected (synthetic)' -ForEach @(
        @{ Fixture = 'healthy'; State = 'complete'; Inspected = 7; Reason = '' }
        @{ Fixture = 'everything'; State = 'complete'; Inspected = 7; Reason = '' }
        @{ Fixture = 'host-only-partial'; State = 'partial'; Inspected = 7; Reason = 'customer-config' }
        @{ Fixture = 'missing-sections'; State = 'partial'; Inspected = 2; Reason = 'customer-config' }
    ) {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' "$Fixture.json")))
        $result = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = $path }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly $State
        $result.coverage.scope.unit | Should -BeExactly 'section'
        $result.coverage.scope.total | Should -Be 7
        $result.coverage.scope.inspected | Should -Be $Inspected
        $result.coverage.scope.skipped | Should -Be (7 - $Inspected)
        if ($Reason.Length -gt 0) { $result.coverage.reason | Should -BeExactly $Reason }
    }

    It 'reports a report that has no usable section as unavailable(customer-config), and the coverage of a report that says complete but lacks a section as partial (synthetic)' {
        $empty = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = (Get-ReportFile -Text '{}') }
        (Test-StageModuleResult -Result $empty).Valid | Should -BeTrue
        $empty.coverage.state | Should -BeExactly 'unavailable'
        $empty.coverage.reason | Should -BeExactly 'customer-config'
        $report = Get-ReportTable -Name 'healthy'
        $report.Remove('defender')
        $partial = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = (Get-ReportFile -Text (ConvertTo-Json -InputObject $report -Depth 12)) }
        $partial.coverage.state | Should -BeExactly 'partial'
    }

    It 'passes the options of the profile on: the Arc SQL item only when allowPreviewSources is true, and the gateway when preferGateway is true (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'limits.json')))
        $off = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = $path }
        $on = Invoke-StageScript -Context (New-ModuleContext) -Options @{ reportPath = $path; allowPreviewSources = $true; preferGateway = $true }
        @($off.findings | ForEach-Object { $_.id }) | Should -Not -Contain 'optional-arc-sql-backup'
        @($off.findings | ForEach-Object { $_.id }) | Should -Not -Contain 'step-arc-gateway-create'
        @($on.findings | ForEach-Object { $_.id }) | Should -Contain 'optional-arc-sql-backup'
        @($on.findings | ForEach-Object { $_.id }) | Should -Contain 'step-arc-gateway-create'
    }

    It 'answers an option that is not a boolean, an unusable report and a report that holds a secret with unavailable(customer-config) and no finding, and never throws (synthetic)' {
        $good = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $secret = Get-ReportTable -Name 'healthy'
        $secret['host']['role'] = New-ConnectCanary -Kind sas
        foreach ($options in @(@{ reportPath = $good; allowPreviewSources = 'true' }, @{ reportPath = 'relative.json' }, @{ reportPath = (Join-Path $TestDrive 'absent.json') }, @{ reportPath = (Get-ReportFile -Text (ConvertTo-Json -InputObject $secret -Depth 12)) }, @{ reportPath = (Get-ReportFile -Text '[1]') })) {
            $result = Invoke-StageScript -Context (New-ModuleContext) -Options $options
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            @($result.findings).Count | Should -Be 0
        }
    }

    It 'does not let a secret in the report reach the result or the file: the canary is in no stream, result or artifact (synthetic)' {
        $canary = New-ConnectCanary -Kind jwt
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $report = Get-ReportTable -Name 'everything'
        $report['host']['role'] = $canary
        $artifacts = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
        $output = @(Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = (Get-ReportFile -Text (ConvertTo-Json -InputObject $report -Depth 12)) } 4>&1 3>&1 2>&1 5>&1 6>&1)
        (ConvertTo-Canon -InputObject $output).Contains($unique) | Should -BeFalse
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }

    It 'echoes no free text of the report: a unique word in <Parent>.<Member> is in neither the result nor the file (synthetic)' -ForEach $script:FreeTextRow {
        $unique = 'unique' + [guid]::NewGuid().ToString('N')
        $report = Get-ReportTable -Name 'everything'
        $holder = $report
        if (-not [string]::Equals($Parent, 'root', [System.StringComparison]::Ordinal)) { foreach ($part in ($Parent -split '\.')) { $holder = $holder[$part] } }
        $holder[$Member] = $unique
        $artifacts = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
        $result = Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = (Get-ReportFile -Text (ConvertTo-Json -InputObject $report -Depth 12)) }
        (ConvertTo-Canon -InputObject $result).Contains($unique) | Should -BeFalse
        [System.IO.File]::ReadAllText((Join-Path $artifacts 'connect-recommend' 'recommendation.json')).Contains($unique) | Should -BeFalse
    }

    It 'holds no third-party product name in any result or artifact of any synthetic report: <FixtureName>' -ForEach $script:AllFixture {
        $artifacts = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' "$FixtureName.json")))
        $result = Invoke-StageScript -Context (New-ModuleContext -ArtifactsDir $artifacts) -Options @{ reportPath = $path; allowPreviewSources = $true; preferGateway = $true }
        @(Find-DenyTerm -Text (ConvertTo-Canon -InputObject $result) -Term $script:DenyTerm).Count | Should -Be 0
        $file = Join-Path $artifacts 'connect-recommend' 'recommendation.json'
        @(Find-DenyTerm -Text ([System.IO.File]::ReadAllText($file)) -Term $script:DenyTerm).Count | Should -Be 0
    }

    It 'gives a valid result for a context whose deadline has passed, and reaches no Azure (the module makes no call) (synthetic)' {
        $path = Get-ReportFile -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'synthetic' 'everything.json')))
        $context = New-ModuleContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))
        $result = Invoke-StageScript -Context $context -Options @{ reportPath = $path }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'has no GUID literal but the all-zero one, no word of the preview transport of Arc, no third-party product name and no empty catch in its source' {
        @([regex]::Matches($script:ScriptText, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value } | Where-Object { $_ -ne '00000000-0000-0000-0000-000000000000' }).Count | Should -Be 0
        $script:ScriptText | Should -Not -Match $script:RunCommandPattern
        foreach ($line in ($script:ScriptText -split '\r?\n')) { @(Find-DenyTerm -Text $line -Term $script:DenyTerm).Count | Should -Be 0 }
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ScriptText, [ref]$null, [ref]$null)
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count | Should -Be 0
    }

    It 'imports the libraries plainly: no -Force in the source' {
        $script:ScriptText | Should -Not -Match '(?i)Import-Module[^\r\n]*-Force'
    }
}

Describe 'connect-recommend.json, the descriptor' {

    BeforeAll {
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'connect-recommend.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = $script:DescriptorText | ConvertFrom-Json -AsHashtable -Depth 20
        $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    }

    It 'validates against the descriptor schema' {
        Test-Json -Json $script:DescriptorText -Schema $script:SchemaText | Should -BeTrue
    }

    It 'is the operator tool of the protect stage that the plan pins: id, stage, class, maturity, tier, native, status, group, weight' {
        $script:Descriptor['id'] | Should -BeExactly 'connect-recommend'
        $script:Descriptor['stage'] | Should -BeExactly 'protect'
        $script:Descriptor['class'] | Should -BeExactly 'operator-tool'
        $script:Descriptor['maturity'] | Should -BeExactly 'ga'
        $script:Descriptor['tier'] | Should -BeExactly 'P2'
        $script:Descriptor['native'] | Should -BeTrue
        $script:Descriptor['status'] | Should -BeExactly 'in-development'
        $script:Descriptor['group'] | Should -BeExactly 'hybrid-connect'
        $script:Descriptor['weight'] | Should -Be 0
        $script:Descriptor['implementation']['script'] | Should -BeExactly 'connect-recommend.ps1'
        (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly 'protect'
        (Split-Path -LeafBase $script:DescriptorPath) | Should -BeExactly $script:Descriptor['id']
    }

    It 'is disabled, advisory and never required in every CELL type' {
        $byCell = $script:Descriptor['defaults']['byCellType']
        (@($byCell.Keys | Sort-Object) -join ',') | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        foreach ($cell in $byCell.Keys) {
            $byCell[$cell]['enabled'] | Should -BeFalse
            $byCell[$cell]['mode'] | Should -BeExactly 'advisory'
            $byCell[$cell]['required'] | Should -BeFalse
        }
    }

    It 'has the options of the plan: reportPath, allowPreviewSources and preferGateway, a closed schema, and the preview items off by default' {
        $schema = $script:Descriptor['options']['schema']
        $schema['additionalProperties'] | Should -BeFalse
        (@($schema['properties'].Keys | Sort-Object) -join ',') | Should -BeExactly 'allowPreviewSources,preferGateway,reportPath'
        $schema['properties']['allowPreviewSources']['type'] | Should -BeExactly 'boolean'
        $schema['properties']['preferGateway']['type'] | Should -BeExactly 'boolean'
        $schema['properties']['reportPath']['type'] | Should -BeExactly 'string'
        $script:Descriptor['options']['defaults']['allowPreviewSources'] | Should -BeFalse
        $script:Descriptor['options']['defaults']['preferGateway'] | Should -BeFalse
    }

    It 'lists the prerequisites customer-config and engine-error and every reason that the module can return, and the surfaces S05 and S06' {
        $ids = @($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] })
        ($ids -join ',') | Should -BeExactly 'customer-config,engine-error'
        @($script:Descriptor['prerequisites'] | Where-Object { $_['id'] -ceq 'customer-config' })[0]['kind'] | Should -BeExactly 'customer-config'
        @($script:Descriptor['prerequisites'] | Where-Object { $_['id'] -ceq 'engine-error' })[0]['kind'] | Should -BeExactly 'tool'
        foreach ($reason in @('customer-config', 'engine-error')) { (@($ids) + @($script:Descriptor['reasons'])) | Should -Contain $reason }
        ($script:Descriptor['docs'] -join ',') | Should -BeExactly 'S05,S06'
    }

    It 'follows the rule for every descriptor of the group: the verdict of the source side, the environment, no cost, no egress, no role, no retired term, no measurement' {
        $script:Descriptor['appliesTo'] | Should -Be @('environment')
        $script:Descriptor['verdictSource'] | Should -BeExactly 'source-side'
        $script:Descriptor['billing']['model'] | Should -BeExactly 'none'
        $script:Descriptor['billing']['unit'] | Should -BeExactly 'none'
        @($script:Descriptor['egress']).Count | Should -Be 0
        @($script:Descriptor['identityRoles']).Count | Should -Be 0
        @($script:Descriptor['retires']).Count | Should -Be 0
        $script:Descriptor.ContainsKey('measurements') | Should -BeFalse
        $script:Descriptor.ContainsKey('emits') | Should -BeFalse
        $script:Descriptor.ContainsKey('replaces') | Should -BeFalse
    }

    It 'names no third-party product and no word of the preview transport of Arc' {
        @(Find-DenyTerm -Text $script:DescriptorText -Term $script:DenyTerm).Count | Should -Be 0
        $script:DescriptorText | Should -Not -Match $script:RunCommandPattern
    }

}
