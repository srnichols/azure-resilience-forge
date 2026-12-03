#Requires -Version 7.4

# The two descriptors of the platform collectors: src/manifests/catalog/stage-modules/score/rto-collector.json and rpo-collector.json. What the descriptor contract fixes member by member,
# what the descriptor schema of the stage-descriptor contract accepts (with controls that the check can fail), what the module reads from the same options, roles and reasons (the ranges, the role names, the words), how the
# catalog reader sees the two files and which stage, id, class, maturity and group each holds, and that the two reasons which the registry does not list each give exactly one registry warning. Nothing here pins enabled or mode of a CELL type
# (both can change); required is pinned false because a collector is never a gate.

BeforeDiscovery {
    $script:Case = @(
        @{ Id = 'rto-collector'; Collector = 'Invoke-RtoCollector' }
        @{ Id = 'rpo-collector'; Collector = 'Invoke-RpoCollector' }
    )
    # Each option value is judged twice, by the schema of the descriptor (which the profile applies before a run) and by the module (which reads the same option with literal keys).
    $edge = @(
        @{ Option = 'lookbackMinutes'; Shown = '1'; Value = 1; Valid = $true }
        @{ Option = 'lookbackMinutes'; Shown = '1440'; Value = 1440; Valid = $true }
        @{ Option = 'lookbackMinutes'; Shown = '0'; Value = 0; Valid = $false }
        @{ Option = 'lookbackMinutes'; Shown = '1441'; Value = 1441; Valid = $false }
        @{ Option = 'lookbackMinutes'; Shown = '480.5'; Value = 480.5; Valid = $false }
        @{ Option = 'lookbackMinutes'; Shown = 'the text 30'; Value = '30'; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = '1'; Value = 1; Valid = $true }
        @{ Option = 'timeoutMinutes'; Shown = '240'; Value = 240; Valid = $true }
        @{ Option = 'timeoutMinutes'; Shown = '0'; Value = 0; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = '241'; Value = 241; Valid = $false }
        @{ Option = 'timeoutMinutes'; Shown = 'true'; Value = $true; Valid = $false }
        @{ Option = 'jobResourceId'; Shown = '512 characters'; Value = ('a' * 512); Valid = $true }
        @{ Option = 'jobResourceId'; Shown = '513 characters'; Value = ('a' * 513); Valid = $false }
        @{ Option = 'jobResourceId'; Shown = 'a number'; Value = 5; Valid = $false }
    )
    $script:EdgeCase = @(foreach ($case in $script:Case) { foreach ($row in $edge) { @{ Id = $case.Id; Collector = $case.Collector } + $row } })
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    $script:Import = Import-CollectorModule -Orchestrator
    $script:RepoRoot = Get-CollectorRepoRoot
    $script:CatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:CollectorModule = Get-Module -Name $script:CollectorModuleName
    $script:RsVault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate

    function Get-CollectorDescriptorPath {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Id)

        Join-Path $script:CatalogRoot 'stage-modules' 'score' "$Id.json"
    }

    function Get-CollectorDescriptorText {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Id)

        [System.IO.File]::ReadAllText((Get-CollectorDescriptorPath -Id $Id))
    }

    function Read-CollectorDescriptor {
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$Id)

        ConvertFrom-Json -InputObject (Get-CollectorDescriptorText -Id $Id) -Depth 30
    }
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'the descriptors of the platform collectors: the schema of the stage-descriptor contract' {

    It '<Id> validates against stage-module-descriptor.schema.json with Test-Json' -ForEach $script:Case {
        $problem = @()
        $valid = Test-Json -Json (Get-CollectorDescriptorText -Id $Id) -Schema $script:SchemaText -ErrorAction SilentlyContinue -ErrorVariable problem
        $valid | Should -BeTrue -Because (@($problem | ForEach-Object { $_.Exception.Message }) -join '; ')
    }

    It 'refuses an empty object, so that the schema check is not one that answers true for every input' {
        Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'refuses a copy of the RTO descriptor that has <Defect>, so that the schema check can fail' -ForEach @(
        @{ Defect = 'a class that the schema does not list'; Find = '"class": "metrics-collector"'; Replace = '"class": "nonsense"' }
        @{ Defect = 'a role scope that the schema does not list'; Find = '"scope": "vault"'; Replace = '"scope": "nowhere"' }
        @{ Defect = 'a CELL default that is required and advisory'; Find = '"required": false'; Replace = '"required": true' }
        @{ Defect = 'a member that the schema does not define'; Find = '"retires": []'; Replace = '"retires": [], "extra": 1' }
        @{ Defect = 'a group that is not two digits and a letter'; Find = '"group": "recovery-score"'; Replace = '"group": "14"' }
        @{ Defect = 'an option schema that is not of the type object'; Find = '"type": "object"'; Replace = '"type": "array"' }
    ) {
        $text = Get-CollectorDescriptorText -Id 'rto-collector'
        $text.Contains($Find) | Should -BeTrue -Because 'the text to replace must be there, or the defect is not planted'
        Test-Json -Json $text.Replace($Find, $Replace) -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It '<Id> sits in the folder of its stage under its own name, and its script is a file of the module folder' -ForEach $script:Case {
        $path = Get-CollectorDescriptorPath -Id $Id
        (Split-Path -Leaf (Split-Path -Parent $path)) | Should -BeExactly 'score'
        $descriptor = Read-CollectorDescriptor -Id $Id
        $descriptor.id | Should -BeExactly $Id
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.implementation.script | Should -BeExactly "$Id.ps1"
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' $descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }
}

Describe 'the descriptors of the platform collectors: what the descriptor contract fixes' {

    It '<Id> carries the members that the descriptor contract fixes' -ForEach $script:Case {
        $descriptor = Read-CollectorDescriptor -Id $Id
        $descriptor.tier | Should -BeExactly 'P1'
        $descriptor.group | Should -BeExactly 'recovery-score'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'metrics-collector'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.native | Should -BeTrue
        @($descriptor.appliesTo) | Should -Be @('environment')
        $descriptor.verdictSource | Should -BeExactly 'cloud-side'
        $descriptor.weight | Should -Be 0
        @($descriptor.prerequisites) | Should -HaveCount 1
        $descriptor.prerequisites[0].id | Should -BeExactly 'customer-config'
        $descriptor.prerequisites[0].kind | Should -BeExactly 'customer-config'
        $descriptor.billing.model | Should -BeExactly 'none'
        @($descriptor.egress) | Should -HaveCount 0
        @($descriptor.docs) | Should -Be @('S05')
        @($descriptor.retires) | Should -HaveCount 0
    }

    It '<Id> is not required in any of the five CELL types (enabled and mode can change and are not pinned)' -ForEach $script:Case {
        $byCellType = (Read-CollectorDescriptor -Id $Id).defaults.byCellType
        (@($byCellType.PSObject.Properties.Name) | Sort-Object) | Should -Be ($script:CellTypeName | Sort-Object)
        foreach ($name in $script:CellTypeName) {
            $value = $byCellType.$name.required
            $value | Should -BeOfType [bool] -Because $name
            $value | Should -BeFalse -Because $name
        }
    }

    It '<Id> has the option defaults 480 and 15 and a closed option schema of three options with their ranges' -ForEach $script:Case {
        $options = (Read-CollectorDescriptor -Id $Id).options
        $options.defaults.lookbackMinutes | Should -Be 480
        $options.defaults.timeoutMinutes | Should -Be 15
        (@($options.defaults.PSObject.Properties.Name) | Sort-Object) | Should -Be @('lookbackMinutes', 'timeoutMinutes')
        $options.schema.type | Should -BeExactly 'object'
        $options.schema.additionalProperties | Should -BeOfType [bool]
        $options.schema.additionalProperties | Should -BeFalse
        (@($options.schema.properties.PSObject.Properties.Name) | Sort-Object) | Should -Be @('jobResourceId', 'lookbackMinutes', 'timeoutMinutes')
        $options.schema.properties.jobResourceId.type | Should -BeExactly 'string'
        $options.schema.properties.jobResourceId.maxLength | Should -Be 512
        $options.schema.properties.lookbackMinutes.type | Should -BeExactly 'integer'
        $options.schema.properties.lookbackMinutes.minimum | Should -Be 1
        $options.schema.properties.lookbackMinutes.maximum | Should -Be 1440
        $options.schema.properties.timeoutMinutes.type | Should -BeExactly 'integer'
        $options.schema.properties.timeoutMinutes.minimum | Should -Be 1
        $options.schema.properties.timeoutMinutes.maximum | Should -Be 240
    }

    It '<Id> has the three built-in roles at the scope vault by name, and each reason names its vault kind' -ForEach $script:Case {
        $role = @((Read-CollectorDescriptor -Id $Id).identityRoles)
        $role | Should -HaveCount 3
        @($role | ForEach-Object { $_.name }) | Should -Be @('Backup Reader', 'Reader', 'Site Recovery Reader')
        foreach ($item in $role) {
            $item.kind | Should -BeExactly 'builtin'
            $item.scope | Should -BeExactly 'vault'
            @($item.PSObject.Properties.Name) | Should -Not -Contain 'actions'
            $item.reason.Length | Should -BeGreaterThan 20
        }
        $role[0].reason | Should -BeLikeExactly '*Recovery Services vault*'
        $role[1].reason | Should -BeLikeExactly '*Backup vault*'
        $role[2].reason | Should -BeLikeExactly '*Recovery Services vault*'
        $role[2].reason | Should -BeLikeExactly '*Site Recovery*'
    }

    It '<Id> lists as its reasons exactly the four that this group adds, and no canonical reason' -ForEach $script:Case {
        $reason = @((Read-CollectorDescriptor -Id $Id).reasons)
        ($reason | Sort-Object) | Should -Be @('input-format', 'job-not-found', 'no-platform-job', 'platform-field-absent')
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'stage-modules' 'canonical-registry.json'))) -Depth 20
        foreach ($word in $reason) { (@($registry.unavailableReasons) -ccontains $word) | Should -BeFalse -Because "$word is added by this group and not canonical" }
    }
}

Describe 'the descriptors of the platform collectors: what the module reads from the same words' {

    It '<Id> and the module agree on the stage, the class, the maturity, the option defaults and ranges and the role names' -ForEach $script:Case {
        $descriptor = Read-CollectorDescriptor -Id $Id
        $constant = & $script:CollectorModule {
            [pscustomobject]@{
                Stage         = $script:ResultStage
                Class         = $script:ResultClass
                Maturity      = $script:ResultMaturity
                Lookback      = $script:DefaultLookbackMinutes
                LookbackRange = @($script:LookbackMinutesRange)
                TimeoutRange  = @($script:TimeoutMinutesRange)
                JobIdLength   = $script:MaxJobResourceIdLength
                RoleName      = @($script:RoleName.Values | Sort-Object)
            }
        }
        $constant.Stage | Should -BeExactly $descriptor.stage
        $constant.Class | Should -BeExactly $descriptor.class
        $constant.Maturity | Should -BeExactly $descriptor.maturity
        $constant.Lookback | Should -Be $descriptor.options.defaults.lookbackMinutes
        $constant.LookbackRange | Should -Be @($descriptor.options.schema.properties.lookbackMinutes.minimum, $descriptor.options.schema.properties.lookbackMinutes.maximum)
        $constant.TimeoutRange | Should -Be @($descriptor.options.schema.properties.timeoutMinutes.minimum, $descriptor.options.schema.properties.timeoutMinutes.maximum)
        $constant.JobIdLength | Should -Be $descriptor.options.schema.properties.jobResourceId.maxLength
        $constant.RoleName | Should -Be (@($descriptor.identityRoles | ForEach-Object { $_.name }) | Sort-Object)
    }

    It '<Id> lists every reason that a collector can give: it adds it, the registry lists it, or it is the id of its prerequisite' -ForEach $script:Case {
        $descriptor = Read-CollectorDescriptor -Id $Id
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogRoot 'stage-modules' 'canonical-registry.json'))) -Depth 20
        $given = & $script:CollectorModule { @(Get-Variable -Scope Script -Name 'Reason*' | ForEach-Object { $_.Value }) }
        $given.Count | Should -BeGreaterThan 7
        foreach ($word in $given) {
            $known = (@($descriptor.reasons) -ccontains $word) -or (@($registry.unavailableReasons) -ccontains $word) -or (@($descriptor.prerequisites | ForEach-Object { $_.id }) -ccontains $word)
            $known | Should -BeTrue -Because "the reason $word is one that a collector gives"
        }
    }

    It '<Collector> judges <Option> = <Shown> as the option schema of <Id> does' -ForEach $script:EdgeCase {
        $descriptor = Read-CollectorDescriptor -Id $Id
        $schemaText = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 20 -Compress
        $optionText = ConvertTo-Json -InputObject ([ordered]@{ $Option = $Value }) -Compress
        $bySchema = Test-Json -Json $optionText -Schema $schemaText -ErrorAction SilentlyContinue
        $row = & $Collector -Context ([pscustomobject]@{}) -Options @{ $Option = $Value } -Preflight
        $bySchema | Should -Be $Valid -Because 'the schema'
        $row.ok | Should -Be $Valid -Because 'the module'
    }
}

Describe 'the descriptors of the platform collectors: the catalog reader' {

    It 'are read by Get-StageModuleCatalog from the real catalog in ordinal order, with every member as the file holds it' {
        $found = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage score)
        $id = @($found | ForEach-Object { $_.id })
        $id | Should -Contain 'rto-collector'
        $id | Should -Contain 'rpo-collector'
        [array]::IndexOf($id, 'rpo-collector') | Should -BeLessThan ([array]::IndexOf($id, 'rto-collector'))
        foreach ($name in @('rto-collector', 'rpo-collector')) {
            $descriptor = @($found | Where-Object { $_.id -ceq $name })[0]
            ($descriptor.PSObject.Properties.Name -join '|') | Should -BeExactly ((Read-CollectorDescriptor -Id $name).PSObject.Properties.Name -join '|')
        }
    }

    It '<Id> holds its stage, id, class, maturity and group, and is in the catalog once' -ForEach $script:Case {
        $descriptor = Read-CollectorDescriptor -Id $Id
        (@($descriptor.stage, $descriptor.id, $descriptor.class, $descriptor.maturity, $descriptor.group) -join '|') | Should -BeExactly "score|$Id|metrics-collector|ga|recovery-score"
        @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules') -Recurse -Filter "$Id.json" -File) | Should -HaveCount 1
    }
}

Describe 'the reasons that the descriptors add, against the registry of canonical reasons' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It '<Collector> with unavailable(<Reason>) gives exactly one registry warning, and makes no call' -ForEach @(
        @{ Collector = 'Invoke-RtoCollector'; Reason = 'job-not-found'; NoVault = $true; Option = @{} }
        @{ Collector = 'Invoke-RpoCollector'; Reason = 'job-not-found'; NoVault = $true; Option = @{} }
        @{ Collector = 'Invoke-RtoCollector'; Reason = 'input-format'; NoVault = $false; Option = @{ jobResourceId = 'job-1' } }
        @{ Collector = 'Invoke-RpoCollector'; Reason = 'input-format'; NoVault = $false; Option = @{ jobResourceId = 'job-1' } }
    ) {
        $argument = @{ ArtifactsDir = $script:Directory; Point = (Get-CollectorPointObject -Member @{ id = $(if ($NoVault) { $null } else { (Expand-CollectorText -Text $script:CollectorRsPointTemplate) }) }) }
        if ($NoVault) { $argument['SourceVaultId'] = @() }
        $result = & $Collector -Context (Get-CollectorRunContext @argument) -Options $Option
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 1
        $check.Warnings[0] | Should -BeExactly "coverage/reason: the unavailable reason '$Reason' is not in the canonical registry"
    }

    It '<Collector> gives no registry warning for unavailable(customer-config), which the registry lists, and none for not-applicable(no-platform-job)' -ForEach @(
        @{ Collector = 'Invoke-RtoCollector' }
        @{ Collector = 'Invoke-RpoCollector' }
    ) {
        $unusable = & $Collector -Context (Get-CollectorRunContext -ArtifactsDir $script:Directory) -Options @{ lookbackMinutes = 0 }
        $unusable.coverage.reason | Should -BeExactly 'customer-config'
        @((Test-StageModuleResult -Result $unusable).Warnings) | Should -HaveCount 0
        $provider = [pscustomobject]@{ id = 'a-provider'; version = '1.0.0'; kind = 'oss' }
        $none = & $Collector -Context (Get-CollectorRunContext -Provider $provider -ArtifactsDir $script:Directory) -Options @{}
        $none.coverage.state | Should -BeExactly 'not-applicable'
        $none.coverage.reason | Should -BeExactly 'no-platform-job'
        @((Test-StageModuleResult -Result $none).Warnings) | Should -HaveCount 0
        $script:Fake.Calls | Should -HaveCount 0
    }
}
