#Requires -Version 7.4
#Requires -Modules Pester

# Resolve-ScanProfile and Get-ScanCatalog.
# What it guards: a profile resolves from the CELL-type defaults of the catalog plus the overrides of a JSON file; an
# absent entry keeps its default; enabled:false means the module does not run and ignores the rest of its entry; an
# unknown scan entry, a bad combination, an unknown key or option and a bad option value are refused with the exact
# messages the control plane must repeat; every other key passes through, with a typo warning within two edits of
# a scan id; the result is deterministic whatever order the files or keys come in; and the module obeys the repository
# rules (strict mode, ASCII, no Write-Host, no empty catch, no YAML, no GUID literal). Files are written only under
# $TestDrive.

BeforeDiscovery {
    $script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:ProfilesDir = Join-Path $PSScriptRoot '..' '..' 'scan' 'fixtures' 'profiles'
    $script:CellTypeCases = @(foreach ($cellType in $script:CellTypes) { @{ CellType = $cellType } })
    $script:ValidFixtureCases = @(Get-ChildItem -LiteralPath $script:ProfilesDir -Filter 'valid-*.json' -File | ForEach-Object { @{ File = $_.Name } })

    $knownList = 'ai-content-guard, backup-threat-verdict, defender-agentless-vm, defender-containers, defender-posture, defender-sensitive-data, defender-sql, defender-storage-scan, defender-ti, egress-observability, guest-av-scan, isolation-proof, mdti-premium, purview, security-copilot, sql-classification'

    # Every shared invalid profile fixture and the exact messages, in order, that refuse it.
    $script:RejectionCases = @(
        @{ File = 'invalid-unknown-module-with-mode.json'; Messages = @("Unknown scan module 'defender-storage-scn'. Known: $knownList") }
        @{ File = 'invalid-required-with-advisory.json'; Messages = @("Module 'defender-posture': required:true needs mode 'gate'") }
        @{ File = 'invalid-unknown-key.json'; Messages = @("Module 'defender-posture': unknown key 'colour'") }
        @{ File = 'invalid-unknown-option.json'; Messages = @("Module 'defender-posture': unknown option 'nope'") }
        @{ File = 'invalid-option-value.json'; Messages = @("Module 'defender-storage-scan': option 'maxScanGb' is invalid: 0 should be at least 1") }
        @{ File = 'invalid-enabled-missing.json'; Messages = @("Module 'defender-posture': enabled must be true or false") }
        @{ File = 'invalid-enabled-not-boolean.json'; Messages = @("Module 'defender-posture': enabled must be true or false") }
        @{ File = 'invalid-mode-value.json'; Messages = @("Module 'defender-posture': mode must be 'gate' or 'advisory'") }
        @{ File = 'invalid-multiple-problems.json'; Messages = @("Module 'defender-posture': required:true needs mode 'gate'", "Module 'defender-sql': unknown option 'nope'", "Unknown scan module 'zzz-engine'. Known: $knownList") }
    )

    # Entry texts, each refused with one message, for the shapes a fixture file cannot show.
    $script:ShapeCases = @(
        @{ Title = 'mode is a number'; Json = '{"defender-posture":{"enabled":true,"mode":1}}'; Message = "Module 'defender-posture': mode must be 'gate' or 'advisory'" }
        @{ Title = 'mode is null'; Json = '{"defender-posture":{"enabled":true,"mode":null}}'; Message = "Module 'defender-posture': mode must be 'gate' or 'advisory'" }
        @{ Title = 'mode differs in case'; Json = '{"defender-posture":{"enabled":true,"mode":"GATE"}}'; Message = "Module 'defender-posture': mode must be 'gate' or 'advisory'" }
        @{ Title = 'required is a string'; Json = '{"defender-posture":{"enabled":true,"required":"true"}}'; Message = "Module 'defender-posture': required must be true or false" }
        @{ Title = 'options is an array'; Json = '{"defender-posture":{"enabled":true,"options":[]}}'; Message = "Module 'defender-posture': options must be an object" }
        @{ Title = 'options is a string'; Json = '{"defender-posture":{"enabled":true,"options":"x"}}'; Message = "Module 'defender-posture': options must be an object" }
        @{ Title = 'a catalog entry is true'; Json = '{"defender-ti":true}'; Message = "Module 'defender-ti': entry must be an object" }
        @{ Title = 'a catalog entry is null'; Json = '{"defender-ti":null}'; Message = "Module 'defender-ti': entry must be an object" }
        @{ Title = 'a catalog entry is a string'; Json = '{"defender-ti":"on"}'; Message = "Module 'defender-ti': entry must be an object" }
        @{ Title = 'a catalog entry is an array'; Json = '{"defender-ti":[]}'; Message = "Module 'defender-ti': entry must be an object" }
        @{ Title = 'a catalog entry carries a partner key'; Json = '{"defender-ti":{"enabled":true,"partner":"litware"}}'; Message = "Module 'defender-ti': unknown key 'partner'" }
        @{ Title = 'an option has the wrong type'; Json = '{"defender-storage-scan":{"enabled":true,"options":{"maxScanGb":"big"}}}'; Message = "Module 'defender-storage-scan': option 'maxScanGb' is invalid: Value is ""string"" but should be ""number""" }
        @{ Title = 'an option is above its maximum'; Json = '{"defender-storage-scan":{"enabled":true,"options":{"maxScanGb":10001}}}'; Message = "Module 'defender-storage-scan': option 'maxScanGb' is invalid: 10001 should be at most 10000" }
        @{ Title = 'an integer option is fractional'; Json = '{"defender-storage-scan":{"enabled":true,"options":{"timeoutMinutes":1.5}}}'; Message = "Module 'defender-storage-scan': option 'timeoutMinutes' is invalid: Value is ""number"" but should be ""integer""" }
        @{ Title = 'remediation is not none'; Json = '{"defender-storage-scan":{"enabled":true,"options":{"remediation":"delete"}}}'; Message = "Module 'defender-storage-scan': option 'remediation' is invalid: Value should match one of the values specified by the enum" }
        @{ Title = 'an option is null'; Json = '{"defender-storage-scan":{"enabled":true,"options":{"maxScanGb":null}}}'; Message = "Module 'defender-storage-scan': option 'maxScanGb' is invalid: Value is ""null"" but should be ""number""" }
        @{ Title = 'only mode makes an unknown scan entry'; Json = '{"nope-engine":{"mode":"advisory"}}'; Message = "Unknown scan module 'nope-engine'. Known: $knownList" }
        @{ Title = 'only required makes an unknown scan entry'; Json = '{"nope-engine":{"required":false}}'; Message = "Unknown scan module 'nope-engine'. Known: $knownList" }
        @{ Title = 'only options makes an unknown scan entry'; Json = '{"nope-engine":{"options":{}}}'; Message = "Unknown scan module 'nope-engine'. Known: $knownList" }
        @{ Title = 'partner-scan with a mode is an unknown scan module'; Json = '{"partner-scan":{"enabled":true,"mode":"gate"}}'; Message = "Unknown scan module 'partner-scan'. Known: $knownList" }
    )

    # a classification or ai-triage module is advisory only, never a gate and never required. The four modules of those classes, and what a
    # profile that asks for more is refused with, for each shape of the ask (the generic rule that required needs a gate does not repeat it).
    $script:AdvisoryOnlyModules = @(
        @{ Id = 'defender-sensitive-data'; Class = 'classification' }
        @{ Id = 'purview'; Class = 'classification' }
        @{ Id = 'sql-classification'; Class = 'classification' }
        @{ Id = 'security-copilot'; Class = 'ai-triage' }
    )
    $script:AdvisoryOnlyRefusals = foreach ($advisoryModule in $script:AdvisoryOnlyModules) {
        $moduleId = $advisoryModule.Id
        $moduleClass = $advisoryModule.Class
        $modeMessage = "Module '$moduleId': class $moduleClass is advisory only: mode 'gate' is not allowed"
        $requiredMessage = "Module '$moduleId': class $moduleClass is advisory only: required:true is not allowed"
        @{ Title = "$moduleId with mode gate"; Json = ('{"' + $moduleId + '":{"enabled":true,"mode":"gate"}}'); Message = @($modeMessage) }
        @{ Title = "$moduleId with required true"; Json = ('{"' + $moduleId + '":{"enabled":true,"required":true}}'); Message = @($requiredMessage) }
        @{ Title = "$moduleId with required true and an advisory mode"; Json = ('{"' + $moduleId + '":{"enabled":true,"mode":"advisory","required":true}}'); Message = @($requiredMessage) }
        @{ Title = "$moduleId with mode gate and required true"; Json = ('{"' + $moduleId + '":{"enabled":true,"mode":"gate","required":true}}'); Message = @($modeMessage, $requiredMessage) }
    }
    $script:AdvisoryOnlyAccepted = foreach ($advisoryModule in $script:AdvisoryOnlyModules) {
        $moduleId = $advisoryModule.Id
        @{ Title = "$moduleId switched on and nothing else"; Id = $moduleId; Json = ('{"' + $moduleId + '":{"enabled":true}}'); Enabled = $true }
        @{ Title = "$moduleId advisory and not required"; Id = $moduleId; Json = ('{"' + $moduleId + '":{"enabled":true,"mode":"advisory","required":false}}'); Enabled = $true }
        @{ Title = "$moduleId switched off with a gate and required:true, which a disabled entry ignores"; Id = $moduleId; Json = ('{"' + $moduleId + '":{"enabled":false,"mode":"gate","required":true}}'); Enabled = $false }
    }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:CatalogDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines'
    $script:ProfilesDir = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures' 'profiles'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanProfile.psm1'
    # A BeforeDiscovery variable is not visible while the tests run, so the run phase keeps its own copy.
    $script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    Import-Module $script:ModulePath -Force
    # pwsh 7.4 writes a BigInteger with ConvertTo-Json as an object, so a test descriptor is written with this helper. No -Force: ScanProfile loaded it.
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanJson.psm1')

    function Sort-Ordinal {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '')]
        param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Value)
        $copy = [string[]]@($Value)
        [Array]::Sort($copy, [System.StringComparer]::Ordinal)
        $copy
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try {
            $null = & $Script
            $null
        }
        catch {
            $_
        }
    }

    function New-TestProfile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [Parameter(Mandatory)][string]$Name,
            [Parameter(Mandatory)][AllowEmptyString()][string]$Text
        )
        $path = Join-Path $TestDrive $Name
        [System.IO.File]::WriteAllText($path, $Text, $script:Utf8NoBom)
        $path
    }

    function New-TestCatalog {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [Parameter(Mandatory)][string]$Name,
            [string[]]$Only
        )
        $folder = Join-Path $TestDrive $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        foreach ($file in Get-ChildItem -LiteralPath $script:CatalogDir -Filter '*.json' -File) {
            if ($PSBoundParameters.ContainsKey('Only') -and ($Only -cnotcontains $file.BaseName)) { continue }
            Copy-Item -LiteralPath $file.FullName -Destination $folder
        }
        $folder
    }

    function Edit-TestDescriptor {
        param(
            [Parameter(Mandatory)][string]$Folder,
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][scriptblock]$Edit
        )
        $path = Join-Path $Folder "$Id.json"
        $descriptor = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -Depth 50
        & $Edit $descriptor
        [System.IO.File]::WriteAllText($path, (ConvertTo-ScanJson -InputObject $descriptor -Depth 50), $script:Utf8NoBom)
    }

    function Get-RawDescriptor {
        param([Parameter(Mandatory)][string]$Id)
        Get-Content -LiteralPath (Join-Path $script:CatalogDir "$Id.json") -Raw | ConvertFrom-Json -Depth 50
    }

    function Get-EntryProjection {
        param([Parameter(Mandatory)]$Resolution)
        $rows = foreach ($entry in $Resolution.entries) {
            [ordered]@{ id = $entry.id; enabled = $entry.enabled; mode = $entry.mode; required = $entry.required; options = $entry.options; source = $entry.source }
        }
        [ordered]@{ cellType = $Resolution.cellType; source = $Resolution.source; entries = @($rows); passthrough = $Resolution.passthrough; warnings = $Resolution.warnings } |
            ConvertTo-Json -Depth 20
    }

    function Get-Entry {
        param(
            [Parameter(Mandatory)]$Resolution,
            [Parameter(Mandatory)][string]$Id
        )
        $found = @($Resolution.entries | Where-Object { [string]::Equals([string]$_.id, $Id, [System.StringComparison]::Ordinal) })
        if ($found.Count -ne 1) { throw "Expected one entry for '$Id' but found $($found.Count)." }
        $found[0]
    }
}

AfterAll {
    Remove-Module ScanProfile -Force -ErrorAction SilentlyContinue
}

Describe 'Resolve-ScanProfile: defaults' {

    It '<CellType>: resolves the 16 catalog modules in ordinal id order, each with the default of its descriptor' -ForEach $script:CellTypeCases {
        $resolution = Resolve-ScanProfile -CellType $CellType
        $resolution.cellType | Should -BeExactly $CellType
        $resolution.source | Should -BeExactly 'defaults'
        @($resolution.entries) | Should -HaveCount 16
        $ids = @($resolution.entries | ForEach-Object { [string]$_.id })
        ($ids -join '|') | Should -BeExactly ((Sort-Ordinal -Value $ids) -join '|')
        foreach ($entry in $resolution.entries) {
            $descriptor = Get-RawDescriptor -Id $entry.id
            $default = $descriptor.defaults.byCellType.$CellType
            $entry.source | Should -BeExactly 'default'
            $entry.enabled | Should -Be $default.enabled
            $entry.mode | Should -BeExactly $default.mode
            $entry.required | Should -Be $default.required
            $entry.descriptor.id | Should -BeExactly $entry.id
            $optionNames = @(Sort-Ordinal -Value @($descriptor.options.defaults.PSObject.Properties.Name))
            (@($entry.options.Keys) -join '|') | Should -BeExactly ($optionNames -join '|')
            foreach ($optionName in $optionNames) {
                ($entry.options[$optionName] | ConvertTo-Json -Compress) | Should -BeExactly ($descriptor.options.defaults.$optionName | ConvertTo-Json -Compress)
            }
        }
        @($resolution.passthrough.Keys) | Should -HaveCount 0
        @($resolution.warnings) | Should -HaveCount 0
    }

    It 'resolves the recovery twin the way the catalogue says: the storage scan is a required gate, posture and threat intelligence are advisory, the rest is off' {
        $resolution = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral'
        $scan = Get-Entry -Resolution $resolution -Id 'defender-storage-scan'
        $scan.enabled | Should -BeTrue
        $scan.mode | Should -BeExactly 'gate'
        $scan.required | Should -BeTrue
        foreach ($id in @('defender-posture', 'defender-ti')) {
            $entry = Get-Entry -Resolution $resolution -Id $id
            $entry.enabled | Should -BeTrue
            $entry.mode | Should -BeExactly 'advisory'
            $entry.required | Should -BeFalse
        }
        $enabled = @($resolution.entries | Where-Object { $_.enabled } | ForEach-Object { [string]$_.id })
        ($enabled -join '|') | Should -BeExactly 'defender-posture|defender-storage-scan|defender-ti'
    }

    It 'treats an empty profile like no profile and names the file as its source' {
        $none = Resolve-ScanProfile -CellType 'forensic'
        $empty = Resolve-ScanProfile -CellType 'forensic' -ProfilePath (Join-Path $script:ProfilesDir 'valid-defaults-only.json')
        $empty.source | Should -BeExactly 'valid-defaults-only.json'
        $none.source | Should -BeExactly 'defaults'
        $emptyRows = @($empty.entries | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.id, $_.enabled, $_.mode, $_.required, $_.source })
        $noneRows = @($none.entries | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.id, $_.enabled, $_.mode, $_.required, $_.source })
        ($emptyRows -join "`n") | Should -BeExactly ($noneRows -join "`n")
    }

    It 'hands out its own copy of the options: changing a resolved entry does not change the next resolution' {
        $first = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral'
        (Get-Entry -Resolution $first -Id 'defender-storage-scan').options['timeoutMinutes'] = 1
        (Get-Entry -Resolution $first -Id 'defender-storage-scan').options['added'] = 'x'
        $second = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral'
        $options = (Get-Entry -Resolution $second -Id 'defender-storage-scan').options
        $options['timeoutMinutes'] | Should -Be 30
        $options.Contains('added') | Should -BeFalse
    }

    It 'sorts the option names of an entry by ordinal order' {
        $options = (Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic') -Id 'defender-storage-scan').options
        # The names are the option defaults of the descriptor, in ordinal order: the test pins the order and not the names that a group adds
        # (the core-security group descriptor added pollSeconds and maxFindings).
        $descriptor = Get-Content -LiteralPath (Join-Path $script:CatalogDir 'defender-storage-scan.json') -Raw | ConvertFrom-Json -Depth 50
        $expected = [string[]]@($descriptor.options.defaults.PSObject.Properties.Name)
        [array]::Sort($expected, [System.StringComparer]::Ordinal)
        $expected.Count | Should -BeGreaterThan 1 -Because 'a single name shows no order'
        (@($options.Keys) -join '|') | Should -BeExactly ($expected -join '|')
    }
}

Describe 'Resolve-ScanProfile: overrides' {

    It 'overrides enabled, mode, required and options and keeps every other default (recovery twin)' {
        $resolution = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral' -ProfilePath (Join-Path $script:ProfilesDir 'valid-override-all-fields.json')

        $posture = Get-Entry -Resolution $resolution -Id 'defender-posture'
        $posture.enabled | Should -BeTrue
        $posture.mode | Should -BeExactly 'gate'
        $posture.required | Should -BeTrue
        $posture.source | Should -BeExactly 'override'

        $scan = Get-Entry -Resolution $resolution -Id 'defender-storage-scan'
        $scan.enabled | Should -BeTrue
        $scan.mode | Should -BeExactly 'gate'
        $scan.required | Should -BeTrue
        $scan.options['maxScanGb'] | Should -Be 100
        $scan.options['timeoutMinutes'] | Should -Be 45
        $scan.options['remediation'] | Should -BeExactly 'none'
        $scan.source | Should -BeExactly 'override'

        $purview = Get-Entry -Resolution $resolution -Id 'purview'
        $purview.enabled | Should -BeTrue
        $purview.mode | Should -BeExactly 'advisory'
        $purview.required | Should -BeFalse
        $purview.source | Should -BeExactly 'override'

        $ti = Get-Entry -Resolution $resolution -Id 'defender-ti'
        $ti.enabled | Should -BeFalse
        $ti.mode | Should -BeExactly 'advisory'
        $ti.source | Should -BeExactly 'override'

        $untouched = @($resolution.entries | Where-Object { $_.source -ceq 'default' } | ForEach-Object { [string]$_.id })
        $untouched | Should -HaveCount 12
        $untouched | Should -Not -Contain 'purview'
        $resolution.source | Should -BeExactly 'valid-override-all-fields.json'
    }

    It 'takes the unspecified fields from the default of the CELL type, so the same file reads differently in another CELL type' {
        $resolution = Resolve-ScanProfile -CellType 'validation-twin' -ProfilePath (Join-Path $script:ProfilesDir 'valid-override-all-fields.json')
        $scan = Get-Entry -Resolution $resolution -Id 'defender-storage-scan'
        $scan.required | Should -BeFalse -Because 'the validation twin does not require the storage scan'
        $scan.mode | Should -BeExactly 'gate'
        $scan.options['maxScanGb'] | Should -Be 100
    }

    It 'turns a recommended module off but keeps its default mode and required flag, so a disabled required module stays visible to the gate' {
        $resolution = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral' -ProfilePath (Join-Path $script:ProfilesDir 'valid-disable-recommended.json')
        $scan = Get-Entry -Resolution $resolution -Id 'defender-storage-scan'
        $scan.enabled | Should -BeFalse
        $scan.mode | Should -BeExactly 'gate'
        $scan.required | Should -BeTrue
        $scan.source | Should -BeExactly 'override'
        $scan.options['timeoutMinutes'] | Should -Be 30
    }

    It 'ignores the rest of a disabled entry: an advisory mode with required:true is not refused and changes nothing' {
        $resolution = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral' -ProfilePath (Join-Path $script:ProfilesDir 'valid-disabled-ignores-rest.json')
        $scan = Get-Entry -Resolution $resolution -Id 'defender-storage-scan'
        $scan.enabled | Should -BeFalse
        $scan.mode | Should -BeExactly 'gate'
        $scan.required | Should -BeTrue
        $scan.source | Should -BeExactly 'override'
    }

    It 'ignores an unknown option and an invalid option of a disabled entry' {
        $path = New-TestProfile -Name 'disabled-options.json' -Text '{"defender-posture":{"enabled":false,"options":{"nope":1,"timeoutMinutes":0}}}'
        $entry = Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path) -Id 'defender-posture'
        $entry.enabled | Should -BeFalse
        $entry.options['timeoutMinutes'] | Should -Be 15
        $entry.options.Contains('nope') | Should -BeFalse
    }

    It 'still refuses a malformed disabled entry (an unknown key or a mode that is not a mode)' {
        $path = New-TestProfile -Name 'disabled-bad-shape.json' -Text '{"defender-posture":{"enabled":false,"colour":"red","mode":"block"}}'
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        ($failure.TargetObject -join "`n") | Should -BeExactly ("Module 'defender-posture': unknown key 'colour'`nModule 'defender-posture': mode must be 'gate' or 'advisory'")
    }

    It 'accepts an advisory mode that states required:false even where the default requires the module' {
        $path = New-TestProfile -Name 'advisory-not-required.json' -Text '{"defender-storage-scan":{"enabled":true,"mode":"advisory","required":false}}'
        foreach ($cellType in $script:CellTypes) {
            $scan = Get-Entry -Resolution (Resolve-ScanProfile -CellType $cellType -ProfilePath $path) -Id 'defender-storage-scan'
            $scan.mode | Should -BeExactly 'advisory'
            $scan.required | Should -BeFalse
        }
    }

    It 'judges the merged entry: an advisory mode over a default that is required is refused in the CELL types that require it' {
        $path = New-TestProfile -Name 'advisory-over-required.json' -Text '{"defender-storage-scan":{"enabled":true,"mode":"advisory"}}'
        $refusing = @('recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic')
        foreach ($cellType in $script:CellTypes) {
            $failure = Get-Failure { Resolve-ScanProfile -CellType $cellType -ProfilePath $path }
            if ($cellType -cin $refusing) {
                $failure | Should -Not -BeNullOrEmpty -Because $cellType
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
                ($failure.TargetObject -join "`n") | Should -BeExactly "Module 'defender-storage-scan': required:true needs mode 'gate'"
            }
            else {
                $failure | Should -BeNullOrEmpty -Because $cellType
            }
        }
    }

    It 'judges the merged entry: required:true over a default that is advisory is refused' {
        $path = New-TestProfile -Name 'required-over-advisory.json' -Text '{"defender-posture":{"enabled":true,"required":true}}'
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        ($failure.TargetObject -join "`n") | Should -BeExactly "Module 'defender-posture': required:true needs mode 'gate'"
    }

    It 'accepts required:true with a gate stated in the same entry' {
        $path = New-TestProfile -Name 'required-gate.json' -Text '{"defender-posture":{"enabled":true,"mode":"gate","required":true}}'
        $entry = Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path) -Id 'defender-posture'
        $entry.mode | Should -BeExactly 'gate'
        $entry.required | Should -BeTrue
    }

    It 'keeps the number type of an option as the file wrote it' {
        $path = New-TestProfile -Name 'number-types.json' -Text '{"defender-storage-scan":{"enabled":true,"options":{"maxScanGb":12.5,"timeoutMinutes":20}}}'
        $options = (Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path) -Id 'defender-storage-scan').options
        $options['maxScanGb'] | Should -BeOfType [double]
        $options['maxScanGb'] | Should -Be 12.5
        $options['timeoutMinutes'] | Should -BeOfType [long]
    }
}

Describe 'Resolve-ScanProfile: refusals' {

    It 'every shared invalid fixture has a case here and every case has a fixture' -ForEach @(@{ CaseFiles = @($script:RejectionCases | ForEach-Object { $_.File }) }) {
        $onDisk = @(Get-ChildItem -LiteralPath $script:ProfilesDir -Filter 'invalid-*.json' -File | ForEach-Object { $_.Name })
        $onDisk | Should -Not -HaveCount 0
        ((Sort-Ordinal -Value $onDisk) -join '|') | Should -BeExactly ((Sort-Ordinal -Value $CaseFiles) -join '|')
    }

    It '<File> is refused with exactly the messages of the table, in every CELL type' -ForEach $script:RejectionCases {
        $path = Join-Path $script:ProfilesDir $File
        foreach ($cellType in $script:CellTypes) {
            $failure = Get-Failure { Resolve-ScanProfile -CellType $cellType -ProfilePath $path }
            $failure | Should -Not -BeNullOrEmpty -Because "$File in $cellType must be refused"
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
            ($failure.TargetObject -join "`n") | Should -BeExactly ($Messages -join "`n")
            $failure.Exception.Message | Should -BeExactly ($Messages -join '; ')
        }
    }

    It 'refuses a profile that carries <Title>' -ForEach $script:ShapeCases {
        $path = New-TestProfile -Name 'shape.json' -Text $Json
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'recovery-twin-ephemeral' -ProfilePath $path }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        ($failure.TargetObject -join "`n") | Should -BeExactly $Message
    }

    It 'reports a unknown option and an invalid option of one module, in the order of the option names' {
        $path = New-TestProfile -Name 'two-option-problems.json' -Text '{"defender-posture":{"enabled":true,"options":{"timeoutMinutes":0,"nope":1}}}'
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        ($failure.TargetObject -join "`n") | Should -BeExactly ("Module 'defender-posture': unknown option 'nope'`nModule 'defender-posture': option 'timeoutMinutes' is invalid: 0 should be at least 1")
    }

    It 'checks the shape of an entry before its rules, so a bad shape never adds a second message about the same field' {
        $path = New-TestProfile -Name 'shape-then-rules.json' -Text '{"defender-posture":{"enabled":true,"mode":"block","required":true,"options":{"nope":1}}}'
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        ($failure.TargetObject -join "`n") | Should -BeExactly "Module 'defender-posture': mode must be 'gate' or 'advisory'"
    }

    It 'never matches a module id by anything but its exact characters' {
        $lookalikes = @(
            ('defender-ti' + [char]0x200B),
            ('defender-ti' + [char]0x00AD),
            'DEFENDER-TI',
            'defender-ti ',
            ' defender-ti',
            ('bac' + [char]0x212A + 'up-threat-verdict'),
            ('defender-t' + [char]0x0131)
        )
        foreach ($name in $lookalikes) {
            $json = '{"' + $name + '":{"enabled":true,"mode":"gate"}}'
            $path = New-TestProfile -Name 'lookalike.json' -Text $json
            $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
            $failure | Should -Not -BeNullOrEmpty -Because "the key '$name' is not a scan module id"
            $failure.TargetObject[0] | Should -Match '^Unknown scan module '
        }
    }

    It 'prints a control character of a key as a question mark and shortens a long key, so a message stays one line' {
        $json = '{"bad' + '\u0007' + 'key\nline":{"enabled":true,"mode":"gate"},"' + ('x' * 200) + '":{"options":{}}}'
        $path = New-TestProfile -Name 'control.json' -Text $json
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure | Should -Not -BeNullOrEmpty
        foreach ($message in @($failure.TargetObject)) {
            $message | Should -Not -Match '[\x00-\x1F]'
            $message.Length | Should -BeLessThan 400
        }
        $failure.TargetObject[0] | Should -BeLike "Unknown scan module 'bad?key?line'*"
        $failure.TargetObject[1] | Should -Match "^Unknown scan module 'x{64}\.\.\.'\."
    }
}

Describe 'Resolve-ScanProfile: classification and ai-triage modules are advisory only' {

    It 'refuses <Title> in every CELL type, with a message that names the module and its class' -ForEach $script:AdvisoryOnlyRefusals {
        $path = New-TestProfile -Name ('advisory-only-' + [guid]::NewGuid().ToString('N') + '.json') -Text $Json
        foreach ($cellType in $script:CellTypes) {
            $failure = Get-Failure { Resolve-ScanProfile -CellType $cellType -ProfilePath $path }
            $failure | Should -Not -BeNullOrEmpty -Because $cellType
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
            ($failure.TargetObject -join "`n") | Should -BeExactly ($Message -join "`n") -Because $cellType
        }
    }

    It 'accepts <Title>, and for a switched-off entry keeps the advisory default' -ForEach $script:AdvisoryOnlyAccepted {
        $path = New-TestProfile -Name ('advisory-only-ok-' + [guid]::NewGuid().ToString('N') + '.json') -Text $Json
        foreach ($cellType in $script:CellTypes) {
            $entry = Get-Entry -Resolution (Resolve-ScanProfile -CellType $cellType -ProfilePath $path) -Id $Id
            $entry.enabled | Should -Be $Enabled
            $entry.mode | Should -BeExactly 'advisory'
            $entry.required | Should -BeFalse
            $entry.source | Should -BeExactly 'override'
        }
    }

    It 'keeps the default of <Id> advisory and not required in every CELL type, so no default profile of the catalog is refused' -ForEach $script:AdvisoryOnlyModules {
        foreach ($cellType in $script:CellTypes) {
            $entry = Get-Entry -Resolution (Resolve-ScanProfile -CellType $cellType) -Id $Id
            $entry.mode | Should -BeExactly 'advisory' -Because $cellType
            $entry.required | Should -BeFalse -Because $cellType
        }
    }

    It 'names every module of the catalog whose class is classification or ai-triage, so a new one is not forgotten' -ForEach @(@{ Listed = @($script:AdvisoryOnlyModules | ForEach-Object { '{0}:{1}' -f $_.Id, $_.Class }) }) {
        $found = @(Get-ChildItem -LiteralPath $script:CatalogDir -Filter '*.json' -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } |
                Where-Object { $_.class -ceq 'classification' -or $_.class -ceq 'ai-triage' } | ForEach-Object { '{0}:{1}' -f $_.id, $_.class })
        ((Sort-Ordinal -Value $found) -join '|') | Should -BeExactly ((Sort-Ordinal -Value $Listed) -join '|')
    }

    It 'still lets every other class be a gate and be required' {
        $path = New-TestProfile -Name 'other-classes-gate.json' -Text '{"defender-posture":{"enabled":true,"mode":"gate","required":true},"defender-ti":{"enabled":true,"mode":"gate","required":true},"guest-av-scan":{"enabled":true,"mode":"gate","required":true}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        foreach ($id in @('defender-posture', 'defender-ti', 'guest-av-scan')) {
            $entry = Get-Entry -Resolution $resolution -Id $id
            $entry.mode | Should -BeExactly 'gate'
            $entry.required | Should -BeTrue
        }
    }

    It 'reports these refusals with the other problems of a profile, in key order' {
        $path = New-TestProfile -Name 'advisory-only-with-others.json' -Text '{"security-copilot":{"enabled":true,"required":true},"purview":{"enabled":true,"mode":"gate"},"defender-posture":{"enabled":true,"required":true}}'
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        ($failure.TargetObject -join "`n") | Should -BeExactly ((@(
                    "Module 'defender-posture': required:true needs mode 'gate'"
                    "Module 'purview': class classification is advisory only: mode 'gate' is not allowed"
                    "Module 'security-copilot': class ai-triage is advisory only: required:true is not allowed"
                )) -join "`n")
    }

    It 'says in its help that the two classes are advisory only' {
        $text = ((Get-Help -Name Resolve-ScanProfile -Full).description | Out-String) -replace '\s+', ' '
        $text | Should -Match 'A classification or ai-triage module is advisory only: mode ''gate'' and required:true are refused for it'
    }
}

Describe 'Resolve-ScanProfile: pass-through and typo warnings' {

    It 'passes every key that is not a scan entry through untouched, in key order, with no warning' {
        $resolution = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral' -ProfilePath (Join-Path $script:ProfilesDir 'valid-passthrough.json')
        (@($resolution.passthrough.Keys) -join '|') | Should -BeExactly 'cell-networking|chaos-studio|partner-scan'
        $resolution.passthrough['partner-scan']['enabled'] | Should -BeTrue
        $resolution.passthrough['partner-scan']['partner'] | Should -BeExactly 'litware'
        $resolution.passthrough['chaos-studio']['enabled'] | Should -BeFalse
        @($resolution.warnings) | Should -HaveCount 0
        $ti = Get-Entry -Resolution $resolution -Id 'defender-ti'
        $ti.source | Should -BeExactly 'override'
        $ti.enabled | Should -BeTrue
        $ti.mode | Should -BeExactly 'advisory'
    }

    It 'warns about a key within two edits of a scan id, and still passes it through' {
        $resolution = Resolve-ScanProfile -CellType 'recovery-twin-ephemeral' -ProfilePath (Join-Path $script:ProfilesDir 'valid-typo-warning.json')
        @($resolution.warnings) | Should -HaveCount 1
        $resolution.warnings[0] | Should -BeExactly "Module key 'defender-storage-scn' is not a scan module and passes through unchanged; did you mean 'defender-storage-scan'?"
        $resolution.passthrough.Contains('defender-storage-scn') | Should -BeTrue
        (Get-Entry -Resolution $resolution -Id 'defender-storage-scan').source | Should -BeExactly 'default'
    }

    It 'warns at a distance of two and stays quiet at a distance of three' {
        # The first two keys differ from the id by two and three substitutions; the last two are too long or too short to be within two edits.
        $path = New-TestProfile -Name 'distances.json' -Text '{"defender-storage-xxan":{"enabled":true},"defender-storage-xxxn":{"enabled":true},"defender-storage-sc":{"enabled":true},"defender-storage-s":{"enabled":true},"defender-storage-scanne":{"enabled":true},"defender-storage-scanner":{"enabled":true}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        $warned = @($resolution.warnings | ForEach-Object { ([regex]::Match($_, "^Module key '([^']*)'")).Groups[1].Value })
        ($warned -join '|') | Should -BeExactly 'defender-storage-sc|defender-storage-scanne|defender-storage-xxan'
        @($resolution.passthrough.Keys) | Should -HaveCount 6
    }

    It 'counts a change of case as edits' {
        $path = New-TestProfile -Name 'case.json' -Text '{"Purview":{"enabled":true},"PURVIEW":{"enabled":true}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        @($resolution.warnings) | Should -HaveCount 1
        $resolution.warnings[0] | Should -BeLike "Module key 'Purview'*did you mean 'purview'?"
    }

    It 'names the nearest id when more than one is within two edits, not the first one' {
        $path = New-TestProfile -Name 'nearest.json' -Text '{"defender-tl":{"enabled":true}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        $resolution.warnings[0] | Should -BeExactly "Module key 'defender-tl' is not a scan module and passes through unchanged; did you mean 'defender-ti'?"
    }

    It 'names the first id in ordinal order when two ids are equally near' {
        $path = New-TestProfile -Name 'tie.json' -Text '{"defender-s":{"enabled":true}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        $resolution.warnings[0] | Should -BeExactly "Module key 'defender-s' is not a scan module and passes through unchanged; did you mean 'defender-sql'?"
    }

    It 'warns in key order, one warning for each key' {
        $path = New-TestProfile -Name 'warn-order.json' -Text '{"purvieww":{"enabled":true},"defender-sql-":{"enabled":true},"egress-observabilty":{"enabled":true}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        @($resolution.warnings) | Should -HaveCount 3
        $names = @($resolution.warnings | ForEach-Object { ([regex]::Match($_, "^Module key '([^']*)'")).Groups[1].Value })
        ($names -join '|') | Should -BeExactly 'defender-sql-|egress-observabilty|purvieww'
    }

    It 'also warns about a near miss whose value is not an object' {
        $path = New-TestProfile -Name 'near-miss-scalar.json' -Text '{"purvew":true}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        @($resolution.warnings) | Should -HaveCount 1
        $resolution.passthrough['purvew'] | Should -BeTrue
    }

    It 'keeps a null, a number, a string, an array and a nested object of a pass-through key as the file wrote them' {
        $json = '{"extra":{"when":"2026-10-26T10:00:00Z","count":5,"ratio":0.5,"items":[1,"a",null,true],"nested":{"deep":{"flag":false}},"none":null}}'
        $path = New-TestProfile -Name 'passthrough-types.json' -Text $json
        $extra = (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path).passthrough['extra']
        $extra['when'] | Should -BeOfType [string]
        $extra['when'] | Should -BeExactly '2026-10-26T10:00:00Z'
        $extra['count'] | Should -BeOfType [long]
        $extra['ratio'] | Should -BeOfType [double]
        @($extra['items']) | Should -HaveCount 4
        $extra['items'][1] | Should -BeExactly 'a'
        $extra['items'][2] | Should -BeNullOrEmpty
        $extra['nested']['deep']['flag'] | Should -BeFalse
        $extra.Contains('none') | Should -BeTrue
        $extra['none'] | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-ScanProfile: determinism' {

    It 'gives the same resolution whatever order the keys of the file come in' {
        $a = Resolve-ScanProfile -CellType 'analytics' -ProfilePath (Join-Path $script:ProfilesDir 'valid-ordering-a.json')
        $b = Resolve-ScanProfile -CellType 'analytics' -ProfilePath (Join-Path $script:ProfilesDir 'valid-ordering-b.json')
        $textA = (Get-EntryProjection -Resolution $a) -replace 'valid-ordering-a\.json', 'FILE'
        $textB = (Get-EntryProjection -Resolution $b) -replace 'valid-ordering-b\.json', 'FILE'
        $textA | Should -BeExactly $textB
        (@($a.passthrough.Keys) -join '|') | Should -BeExactly 'aa-extra|zz-extra'
    }

    It 'gives the same resolution twice' {
        $path = Join-Path $script:ProfilesDir 'valid-override-all-fields.json'
        (Get-EntryProjection -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path)) |
            Should -BeExactly (Get-EntryProjection -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path))
    }

    It 'orders the descriptors by id even when the file names would order them differently' {
        $folder = New-TestCatalog -Name 'order-catalog' -Only @('purview')
        $template = Get-Content -LiteralPath (Join-Path $script:ProfilesDir 'mock-catalog' 'mock-complete.json') -Raw
        foreach ($id in @('mock-a', 'mock-a-b')) {
            [System.IO.File]::WriteAllText((Join-Path $folder "$id.json"), ($template -replace 'mock-complete', $id), $script:Utf8NoBom)
        }
        # The file name mock-a-b.json sorts before mock-a.json (the hyphen sorts before the dot); the ids do not.
        $ids = @(Get-ScanCatalog -Path $folder | ForEach-Object { [string]$_.id })
        ($ids -join '|') | Should -BeExactly 'mock-a|mock-a-b|purview'
        $resolved = @((Resolve-ScanProfile -CellType 'forensic' -CatalogPath $folder).entries | ForEach-Object { [string]$_.id })
        ($resolved -join '|') | Should -BeExactly 'mock-a|mock-a-b|purview'
    }

    It 'orders the messages of a refusal by key, whatever order the keys come in' {
        $json = '{"zzz-engine":{"enabled":true,"mode":"gate"},"aaa-engine":{"enabled":true,"mode":"gate"},"defender-posture":{"enabled":"yes"}}'
        $path = New-TestProfile -Name 'message-order.json' -Text $json
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        @($failure.TargetObject) | Should -HaveCount 3
        $failure.TargetObject[0] | Should -BeLike "Unknown scan module 'aaa-engine'*"
        $failure.TargetObject[1] | Should -BeExactly "Module 'defender-posture': enabled must be true or false"
        $failure.TargetObject[2] | Should -BeLike "Unknown scan module 'zzz-engine'*"
    }
}

Describe 'Resolve-ScanProfile: valid fixtures' {

    It '<File> resolves in every CELL type and returns 16 entries' -ForEach $script:ValidFixtureCases {
        $path = Join-Path $script:ProfilesDir $File
        foreach ($cellType in $script:CellTypes) {
            $resolution = Resolve-ScanProfile -CellType $cellType -ProfilePath $path
            @($resolution.entries) | Should -HaveCount 16
            $resolution.source | Should -BeExactly $File
        }
    }
}

Describe 'Resolve-ScanProfile: input errors' {

    It 'refuses a profile file that does not exist, naming the file and nothing of its folder' {
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath (Join-Path $TestDrive 'nowhere' 'missing.json') }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        $failure.TargetObject[0] | Should -BeExactly 'Scan profile file not found: missing.json'
    }

    It 'refuses a profile folder given as the file' {
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $TestDrive }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
    }

    It 'refuses text that is not JSON: <Title>' -ForEach @(
        @{ Title = 'an empty file'; Text = '' }
        @{ Title = 'plain words'; Text = 'defender-ti: enabled' }
        @{ Title = 'YAML'; Text = "defender-ti:`n  enabled: true`n" }
        @{ Title = 'a comment'; Text = '{ /* c */ "defender-ti": { "enabled": true } }' }
        @{ Title = 'a trailing comma'; Text = '{ "defender-ti": { "enabled": true }, }' }
        @{ Title = 'an unfinished object'; Text = '{ "defender-ti": { "enabled": true }' }
    ) {
        $path = New-TestProfile -Name 'bad.json' -Text $Text
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        $failure.TargetObject[0] | Should -BeLike "Scan profile 'bad.json' is not valid JSON*"
    }

    It 'refuses JSON that is not an object: <Title>' -ForEach @(
        @{ Title = 'an array'; Text = '[]' }
        @{ Title = 'a string'; Text = '"defender-ti"' }
        @{ Title = 'a number'; Text = '5' }
        @{ Title = 'null'; Text = 'null' }
        @{ Title = 'true'; Text = 'true' }
    ) {
        $path = New-TestProfile -Name 'scalar.json' -Text $Text
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        $failure.TargetObject[0] | Should -BeExactly "Scan profile 'scalar.json' must be a JSON object that maps module ids to entries"
    }

    It 'refuses a key that appears twice, at any depth, instead of letting the last one win' {
        foreach ($text in @('{"defender-ti":{"enabled":true},"defender-ti":{"enabled":false}}', '{"defender-ti":{"enabled":true,"enabled":false}}', '{"extra":{"a":{"b":1,"b":2}}}')) {
            $path = New-TestProfile -Name 'dup.json' -Text $text
            $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
            $failure | Should -Not -BeNullOrEmpty -Because $text
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
            $failure.TargetObject[0] | Should -BeLike "Scan profile 'dup.json' has the key '*' more than once"
        }
    }

    It 'treats two keys that differ only in case as two keys' {
        $path = New-TestProfile -Name 'case-keys.json' -Text '{"extra":{"a":1},"Extra":{"a":2}}'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
        @($resolution.passthrough.Keys) | Should -HaveCount 2
    }

    It 'refuses a profile longer than 262,144 characters' {
        $path = New-TestProfile -Name 'big.json' -Text ('{"extra":"' + ('a' * 262200) + '"}')
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        $failure.TargetObject[0] | Should -BeExactly "Scan profile 'big.json' is longer than 262,144 characters"
    }

    It 'gives a profile of <Length> characters the verdict <Verdict>: the limit is 262,144 characters, and both sides of it are pinned (M28)' -ForEach @(
        @{ Length = 262143; Verdict = 'accepted' }
        @{ Length = 262144; Verdict = 'accepted' }
        @{ Length = 262145; Verdict = 'refused' }
    ) {
        $text = '{"pad":"' + ('a' * ($Length - 10)) + '"}'
        $text.Length | Should -Be $Length
        $path = New-TestProfile -Name 'limit.json' -Text $text
        if ($Verdict -ceq 'accepted') {
            $resolution = Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path
            $resolution.source | Should -BeExactly 'limit.json'
            $resolution.passthrough['pad'].Length | Should -Be ($Length - 10)
        }
        else {
            $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
            $failure.TargetObject[0] | Should -BeExactly "Scan profile 'limit.json' is longer than 262,144 characters"
        }
    }

    It 'counts characters and not bytes: 262,144 two-byte characters, more than 262,144 bytes, are accepted' {
        $text = '{"pad":"' + (([char]0x00E9).ToString() * 262134) + '"}'
        $text.Length | Should -Be 262144
        $path = New-TestProfile -Name 'wide.json' -Text $text
        (Get-Item -LiteralPath $path).Length | Should -BeGreaterThan 262144
        (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path).source | Should -BeExactly 'wide.json'
    }

    It 'refuses bytes that are not UTF-8' {
        $path = Join-Path $TestDrive 'latin1.json'
        [System.IO.File]::WriteAllBytes($path, [byte[]](0x7B, 0x22, 0x61, 0xE9, 0x22, 0x3A, 0x31, 0x7D))
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
    }

    It 'reads a file that starts with a byte order mark' {
        $path = Join-Path $TestDrive 'bom.json'
        [System.IO.File]::WriteAllBytes($path, [byte[]](0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::UTF8.GetBytes('{"defender-ti":{"enabled":false}}'))
        (Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path) -Id 'defender-ti').enabled | Should -BeFalse
    }

    It 'reads a profile through a relative path' {
        $null = New-TestProfile -Name 'relative.json' -Text '{"defender-ti":{"enabled":false}}'
        Push-Location -LiteralPath $TestDrive
        try {
            (Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath '.\relative.json') -Id 'defender-ti').enabled | Should -BeFalse
        }
        finally {
            Pop-Location
        }
    }

    It 'refuses a catalog folder that does not exist' {
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -CatalogPath (Join-Path $TestDrive 'no-catalog') }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeExactly 'Scan catalog folder not found: no-catalog'
    }

    It 'refuses a CELL type that is not one of the five, and a change of case, at the parameter' {
        foreach ($bad in @('forensics', 'Forensic', 'FORENSIC', '', 'digital-twin')) {
            $failure = Get-Failure { Resolve-ScanProfile -CellType $bad }
            $failure | Should -Not -BeNullOrEmpty -Because "'$bad' is not a CELL type"
            $failure.Exception | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
        }
    }

    It 'refuses a look-alike of a CELL type that the parameter check lets through, with the list of valid values' {
        $failure = Get-Failure { Resolve-ScanProfile -CellType ('forensic' + [char]0x00AD) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCellTypeInvalid'
        $failure.TargetObject[0] | Should -BeExactly "Unknown CELL type 'forensic?'. Valid values: validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic, analytics"
    }

    It 'refuses an empty profile path and an empty catalog path instead of falling back to the defaults' {
        (Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath '' }).Exception.GetType().Name | Should -BeExactly 'ParameterBindingValidationException'
        (Get-Failure { Resolve-ScanProfile -CellType 'forensic' -CatalogPath '' }).Exception.GetType().Name | Should -BeExactly 'ParameterBindingValidationException'
    }
}

Describe 'Resolve-ScanProfile: options with a catalog of its own' {

    It 'refuses a missing required option and accepts it once it is given' {
        $folder = New-TestCatalog -Name 'required-option' -Only @('defender-posture', 'purview')
        Edit-TestDescriptor -Folder $folder -Id 'defender-posture' -Edit {
            param($descriptor)
            $descriptor.options.schema | Add-Member -NotePropertyName 'required' -NotePropertyValue @('scope')
            $descriptor.options.schema.properties | Add-Member -NotePropertyName 'scope' -NotePropertyValue ([pscustomobject]@{ type = 'string'; minLength = 1 })
        }
        $missing = New-TestProfile -Name 'no-scope.json' -Text '{"defender-posture":{"enabled":true}}'
        $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $missing -CatalogPath $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        ($failure.TargetObject -join "`n") | Should -BeExactly "Module 'defender-posture': option 'scope' is required"

        $given = New-TestProfile -Name 'with-scope.json' -Text '{"defender-posture":{"enabled":true,"options":{"scope":"rg-twin-example"}}}'
        $entry = Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $given -CatalogPath $folder) -Id 'defender-posture'
        $entry.options['scope'] | Should -BeExactly 'rg-twin-example'
    }

    It 'does not ask for a required option of a module the profile leaves at its default or switches off' {
        $folder = New-TestCatalog -Name 'required-option-off' -Only @('defender-posture')
        Edit-TestDescriptor -Folder $folder -Id 'defender-posture' -Edit {
            param($descriptor)
            $descriptor.options.schema | Add-Member -NotePropertyName 'required' -NotePropertyValue @('scope')
            $descriptor.options.schema.properties | Add-Member -NotePropertyName 'scope' -NotePropertyValue ([pscustomobject]@{ type = 'string' })
        }
        $off = New-TestProfile -Name 'off.json' -Text '{"defender-posture":{"enabled":false}}'
        { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $off -CatalogPath $folder } | Should -Not -Throw
        { Resolve-ScanProfile -CellType 'forensic' -CatalogPath $folder } | Should -Not -Throw
    }

    It 'accepts an option the schema does not list when the schema does not close the object' {
        $folder = New-TestCatalog -Name 'open-options' -Only @('defender-posture')
        Edit-TestDescriptor -Folder $folder -Id 'defender-posture' -Edit {
            param($descriptor)
            $descriptor.options.schema.PSObject.Properties.Remove('additionalProperties')
        }
        $path = New-TestProfile -Name 'open.json' -Text '{"defender-posture":{"enabled":true,"options":{"anything":[1,2]}}}'
        $entry = Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $path -CatalogPath $folder) -Id 'defender-posture'
        @($entry.options['anything']) | Should -HaveCount 2
    }

    It 'validates an array option by its items and keeps a string that looks like a date as text' {
        $folder = New-TestCatalog -Name 'array-options' -Only @('defender-posture')
        Edit-TestDescriptor -Folder $folder -Id 'defender-posture' -Edit {
            param($descriptor)
            $descriptor.options.schema.properties | Add-Member -NotePropertyName 'allowed' -NotePropertyValue ([pscustomobject]@{ type = 'array'; items = [pscustomobject]@{ type = 'string' }; maxItems = 3 })
            $descriptor.options.schema.properties | Add-Member -NotePropertyName 'since' -NotePropertyValue ([pscustomobject]@{ type = 'string' })
        }
        $good = New-TestProfile -Name 'good-array.json' -Text '{"defender-posture":{"enabled":true,"options":{"allowed":["a","b"],"since":"2026-10-26T10:00:00Z"}}}'
        $options = (Get-Entry -Resolution (Resolve-ScanProfile -CellType 'forensic' -ProfilePath $good -CatalogPath $folder) -Id 'defender-posture').options
        @($options['allowed']) | Should -HaveCount 2
        $options['since'] | Should -BeOfType [string]
        $options['since'] | Should -BeExactly '2026-10-26T10:00:00Z'

        foreach ($text in @('["a",1]', '["a","b","c","d"]', '"a"')) {
            $bad = New-TestProfile -Name 'bad-array.json' -Text ('{"defender-posture":{"enabled":true,"options":{"allowed":' + $text + '}}}')
            $failure = Get-Failure { Resolve-ScanProfile -CellType 'forensic' -ProfilePath $bad -CatalogPath $folder }
            $failure | Should -Not -BeNullOrEmpty -Because $text
            $failure.TargetObject[0] | Should -BeLike "Module 'defender-posture': option 'allowed' is invalid: *"
        }
    }

    It 'resolves the mock catalog and keeps the scenario and engine id of a mock as its options' {
        $catalog = Join-Path $script:ProfilesDir 'mock-catalog'
        $resolution = Resolve-ScanProfile -CellType 'forensic' -CatalogPath $catalog
        (@($resolution.entries | ForEach-Object { [string]$_.id }) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-unavailable'
        $entry = Get-Entry -Resolution $resolution -Id 'mock-partial'
        $entry.enabled | Should -BeTrue
        $entry.options['scenario'] | Should -BeExactly 'partial'
        $entry.options['engineId'] | Should -BeExactly 'mock-partial'
        $entry.descriptor.implementation.script | Should -BeExactly 'Invoke-MockScanEngine.ps1'
    }
}

Describe 'Get-ScanCatalog: a catalog that is not sound' {

    It 'refuses a folder that does not exist' {
        $failure = Get-Failure { Get-ScanCatalog -Path (Join-Path $TestDrive 'gone') }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeExactly 'Scan catalog folder not found: gone'
    }

    It 'refuses a folder with no descriptor in it, and ignores a file that is not JSON' {
        $folder = Join-Path $TestDrive 'empty-catalog'
        $null = New-Item -ItemType Directory -Path $folder
        [System.IO.File]::WriteAllText((Join-Path $folder 'README.md'), 'not a descriptor', $script:Utf8NoBom)
        $failure = Get-Failure { Get-ScanCatalog -Path $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeExactly 'Scan catalog folder has no descriptors: empty-catalog'
    }

    It 'ignores a file that is not JSON next to descriptors' {
        $folder = New-TestCatalog -Name 'with-readme' -Only @('purview')
        [System.IO.File]::WriteAllText((Join-Path $folder 'README.md'), 'notes', $script:Utf8NoBom)
        @(Get-ScanCatalog -Path $folder) | Should -HaveCount 1
    }

    It 'refuses a descriptor that is not JSON, naming the file' {
        $folder = New-TestCatalog -Name 'broken-json' -Only @('purview')
        [System.IO.File]::WriteAllText((Join-Path $folder 'broken.json'), '{ nope', $script:Utf8NoBom)
        $failure = Get-Failure { Get-ScanCatalog -Path $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeLike "Descriptor 'broken.json' is invalid: *"
    }

    It 'refuses a descriptor that breaks the schema, naming the file, and does not stop at the first one' {
        $folder = New-TestCatalog -Name 'schema-breaks' -Only @('purview', 'defender-ti', 'defender-posture')
        Edit-TestDescriptor -Folder $folder -Id 'purview' -Edit { param($descriptor) $descriptor.defaults.byCellType.forensic.mode = 'gate' }
        Edit-TestDescriptor -Folder $folder -Id 'defender-ti' -Edit { param($descriptor) $descriptor.priority = 'P9' }
        $failure = Get-Failure { Get-ScanCatalog -Path $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        @($failure.TargetObject) | Should -HaveCount 2
        $failure.TargetObject[0] | Should -BeLike "Descriptor 'defender-ti.json' is invalid: *"
        $failure.TargetObject[1] | Should -BeLike "Descriptor 'purview.json' is invalid: *"
    }

    It 'refuses a descriptor whose id is not its file name' {
        $folder = New-TestCatalog -Name 'id-mismatch' -Only @('purview')
        Copy-Item -LiteralPath (Join-Path $folder 'purview.json') -Destination (Join-Path $folder 'copy-of-purview.json')
        $failure = Get-Failure { Get-ScanCatalog -Path $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeExactly "Descriptor 'copy-of-purview.json' has the id 'purview', which must equal its file name"
    }

    It 'refuses bytes that are not UTF-8 in a descriptor' {
        $folder = New-TestCatalog -Name 'latin1-catalog' -Only @('purview')
        [System.IO.File]::WriteAllBytes((Join-Path $folder 'latin.json'), [byte[]](0x7B, 0xE9, 0x7D))
        $failure = Get-Failure { Get-ScanCatalog -Path $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeExactly "Descriptor 'latin.json' cannot be read as UTF-8 text"
    }

    It 'checks a descriptor again when its content changes, so an edit to an accepted file is never waved through' {
        $folder = New-TestCatalog -Name 'edit-after-accept' -Only @('purview')
        @(Get-ScanCatalog -Path $folder) | Should -HaveCount 1
        Edit-TestDescriptor -Folder $folder -Id 'purview' -Edit { param($descriptor) $descriptor.weight = -1 }
        (Get-Failure { Get-ScanCatalog -Path $folder }).FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
    }

    # a weight is a number from 0 up, and Test-Json cannot parse a number above the largest decimal (about 7.9e28), so the loader refuses
    # what it cannot read and every weight that gets through is small enough for the sums of the orchestrator and the stage (at most 16
    # modules of 7.9e28 do not run over a double).
    It 'accepts a weight of <Label> in the catalog' -ForEach @(
        @{ Label = '[byte] 255'; Weight = [byte]255 }
        @{ Label = '[uint64]::MaxValue'; Weight = [uint64]::MaxValue }
        @{ Label = 'a big integer above [long]::MaxValue'; Weight = [System.Numerics.BigInteger]::Pow(2, 70) }
        @{ Label = '[double] 1e28'; Weight = [double]1e28 }
        @{ Label = '[double] 7.9e28, the largest that Test-Json parses'; Weight = [double]7.9e28 }
        @{ Label = '[decimal]::MaxValue'; Weight = [decimal]::MaxValue }
    ) {
        $folder = New-TestCatalog -Name 'weight-accepted' -Only @('purview')
        Edit-TestDescriptor -Folder $folder -Id 'purview' -Edit { param($descriptor) $descriptor.weight = $Weight }
        @(Get-ScanCatalog -Path $folder) | Should -HaveCount 1
    }

    It 'refuses a weight of <Label> in the catalog, with ScanCatalogInvalid, and does not throw anything else' -ForEach @(
        @{ Label = '[double] 8e28, above the largest decimal'; Weight = [double]8e28 }
        @{ Label = '[double] 1e300'; Weight = [double]1e300 }
        @{ Label = '[double]::MaxValue'; Weight = [double]::MaxValue }
        @{ Label = 'a negative number'; Weight = -1 }
        @{ Label = 'text that looks like a number'; Weight = '7' }
    ) {
        $folder = New-TestCatalog -Name 'weight-refused' -Only @('purview')
        Edit-TestDescriptor -Folder $folder -Id 'purview' -Edit { param($descriptor) $descriptor.weight = $Weight }
        $failure = Get-Failure { Get-ScanCatalog -Path $folder }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
        $failure.TargetObject[0] | Should -BeLike "Descriptor 'purview.json' is invalid: *"
    }

    It 'rejects a classification module that defaults to gate, so the loader enforces the class rule of the schema' {
        $folder = New-TestCatalog -Name 'classification-gate' -Only @('sql-classification')
        Edit-TestDescriptor -Folder $folder -Id 'sql-classification' -Edit { param($descriptor) $descriptor.defaults.byCellType.analytics.mode = 'gate' }
        (Get-Failure { Get-ScanCatalog -Path $folder }).FullyQualifiedErrorId | Should -BeExactly 'ScanCatalogInvalid'
    }
}

Describe 'Get-ScanCatalogMatrix' {

    It 'prints one row for each module in the order of group and id, from the descriptors alone' {
        $lines = @((Get-ScanCatalogMatrix) -split "`n")
        $lines | Should -HaveCount 18
        $rows = @($lines | Select-Object -Skip 2 | ForEach-Object { ([regex]::Match($_, '^\| `([a-z-]+)` \| (core-security|data-governance|environment-assurance|advanced-security) \|')).Groups[1].Value })
        ($rows -join '|') | Should -BeExactly 'backup-threat-verdict|defender-posture|defender-storage-scan|defender-ti|defender-sensitive-data|defender-sql|purview|sql-classification|egress-observability|isolation-proof|mdti-premium|ai-content-guard|defender-agentless-vm|defender-containers|guest-av-scan|security-copilot'
    }

    It 'writes the default of each CELL type in words' {
        $text = Get-ScanCatalogMatrix
        # The status cell is not what this test is about (a module leaves planned when its group builds it), so it takes any value of the schema's status enum.
        $text | Should -Match '\| `defender-storage-scan` \| core-security \| malware \| (?:planned|spiked|in-development|available|deprecated) \| 3 \| On, gate \| On, gate, required \| On, gate, required \| On, gate, required \| On, gate \|'
        $text | Should -Match '\| `defender-ti` \| core-security \| threat-intel \| (?:planned|spiked|in-development|available|deprecated) \| 1 \| On, advisory \| On, advisory \| On, advisory \| On, advisory \| Off \|'
        $text | Should -Match '\| `purview` \| data-governance \| classification \| (?:planned|spiked|in-development|available|deprecated) \| 1 \| Off \| Off \| Off \| On, advisory \| On, advisory \|'
    }

    It 'reads nothing but the catalog folder it is given and uses LF line breaks' {
        $folder = New-TestCatalog -Name 'matrix-small' -Only @('purview', 'defender-ti')
        $text = Get-ScanCatalogMatrix -Path $folder
        $text | Should -Not -Match "`r"
        @($text -split "`n") | Should -HaveCount 4
    }

    It 'gives the same text twice' {
        (Get-ScanCatalogMatrix) | Should -BeExactly (Get-ScanCatalogMatrix)
    }
}

Describe 'ScanProfile.psm1: static rules of the module' {

    BeforeAll {
        $script:Source = Get-Content -LiteralPath $script:ModulePath -Raw
    }

    It 'sets strict mode and stops on error' {
        $script:Source | Should -Match 'Set-StrictMode -Version Latest'
        $script:Source | Should -Match "\`$ErrorActionPreference = 'Stop'"
    }

    It 'is plain ASCII' {
        ([regex]::Matches($script:Source, '[^\x00-\x7F]')).Count | Should -Be 0
    }

    It 'has no Write-Host, no empty catch, no Invoke-Expression and no YAML reader' {
        $script:Source | Should -Not -Match 'Write-Host'
        $script:Source | Should -Not -Match 'catch\s*\{\s*\}'
        $script:Source | Should -Not -Match 'Invoke-Expression'
        $script:Source | Should -Not -Match 'ConvertFrom-Yaml'
    }

    It 'makes no network call and starts no program' {
        $script:Source | Should -Not -Match 'Invoke-RestMethod|Invoke-WebRequest|Start-Process|\[System\.Net\.'
        $script:Source | Should -Not -Match '(?m)^\s*(&\s*)?az\s'
    }

    It 'carries no GUID literal' {
        ([regex]::Matches($script:Source, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')).Count | Should -Be 0
    }

    It 'exports exactly Get-ScanCatalog, Get-ScanCatalogMatrix and Resolve-ScanProfile' {
        $exported = @((Get-Module ScanProfile).ExportedFunctions.Keys)
        $sorted = [string[]]$exported.Clone()
        [Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        ($sorted -join '|') | Should -BeExactly 'Get-ScanCatalog|Get-ScanCatalogMatrix|Resolve-ScanProfile'
    }

    It 'accepts exactly the five CELL types, in the case they are written' {
        $set = @((Get-Command Resolve-ScanProfile).Parameters['CellType'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })
        $set | Should -HaveCount 1
        ((Sort-Ordinal -Value @($set[0].ValidValues)) -join '|') | Should -BeExactly ((Sort-Ordinal -Value $script:CellTypes) -join '|')
        $set[0].IgnoreCase | Should -BeFalse
    }

    It 'compares text with ordinal operations only: no -eq, -ne, -like, -match or -contains on a module id' {
        $script:Source | Should -Not -Match '\$(id|name|key)\s+-(eq|ne|like|match|contains|in)\b'
    }
}
