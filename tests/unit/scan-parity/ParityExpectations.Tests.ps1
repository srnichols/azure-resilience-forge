#Requires -Version 7.4
#Requires -Modules Pester

# the parity expectations and the partial manifest schema.
#
# tests/scan-parity/Export-ParityExpectations.ps1 runs the PowerShell scan profile resolver (Resolve-ScanProfile) over every
# shared profile fixture of the scan foundation and writes tests/scan-parity/fixtures/parity/<name>.expected.json; ScanProfileParityTests
# asserts the control plane gives the same answers. What this file guards is the other half: the committed expectations are
# what the resolver answers today (so the resolver cannot drift alone), the exporter's -Check names each file that differs, is
# missing or is extra and ignores white space, -WhatIf writes nothing and a folder without profiles is refused.
#
# It also guards src/manifests/schema/bcdr-manifest.schema.json, the partial schema for spec.modules: it
# carries the $id of the public repository, bundles an exact copy of scan-module-entry.schema.json (Test-Json cannot fetch a relative $ref
# offline), names exactly the modules of the catalog, passes every shared valid fixture and refuses what its shape can tell.
# Every case works in a folder of its own under $TestDrive; the committed files are only read.

BeforeDiscovery {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $profiles = Join-Path $repo 'tests' 'scan' 'fixtures' 'profiles'
    $script:validFixture = @(Get-ChildItem -LiteralPath $profiles -File -Filter 'valid-*.json' | Sort-Object -Property Name | ForEach-Object { @{ Name = $_.Name } })
    # The invalid fixtures whose fault is in the shape of an entry, which the partial schema can tell.
    $script:shapeInvalidFixture = @(
        'invalid-enabled-missing.json', 'invalid-enabled-not-boolean.json', 'invalid-mode-value.json', 'invalid-multiple-problems.json',
        'invalid-required-with-advisory.json', 'invalid-unknown-key.json', 'invalid-unknown-module-with-mode.json'
    ) | ForEach-Object { @{ Name = $_ } }
    # The ones whose fault is in an option's value or name, which only the descriptor's options schema can tell.
    $script:optionInvalidFixture = @('invalid-option-value.json', 'invalid-unknown-option.json') | ForEach-Object { @{ Name = $_ } }
}

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:exporter = Join-Path $script:repoRoot 'tests' 'scan-parity' 'Export-ParityExpectations.ps1'
    $script:committed = Join-Path $script:repoRoot 'tests' 'scan-parity' 'fixtures' 'parity'
    $script:profiles = Join-Path $script:repoRoot 'tests' 'scan' 'fixtures' 'profiles'
    $script:schemaFile = Join-Path $script:repoRoot 'src' 'manifests' 'schema' 'bcdr-manifest.schema.json'
    $script:entrySchemaFile = Join-Path $script:repoRoot 'src' 'manifests' 'schema' 'scan-module-entry.schema.json'
    $script:catalogFolder = Join-Path $script:repoRoot 'src' 'manifests' 'catalog' 'scan-engines'
    $script:cellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')

    # A child process, because -Check reports through its exit code and the harness and CI call the script the same way.
    function Invoke-Exporter {
        param([Parameter(Mandatory)][string[]]$Argument)
        $output = & pwsh -NoProfile -NonInteractive -File $script:exporter @Argument 2>&1
        $exitCode = $LASTEXITCODE
        [pscustomobject]@{ ExitCode = $exitCode; Output = @($output | ForEach-Object { [string]$_ }) }
    }

    # The same JSON with the keys in ordinal order and no white space: two texts are one document when these are equal.
    function ConvertTo-Sorted {
        param($Value)
        if ($Value -is [System.Collections.IDictionary]) {
            $sorted = [ordered]@{}
            foreach ($key in @($Value.Keys | Sort-Object -CaseSensitive)) { $sorted[$key] = ConvertTo-Sorted -Value $Value[$key] }
            return $sorted
        }
        if ($Value -is [System.Collections.IList]) {
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Value) { $list.Add((ConvertTo-Sorted -Value $item)) }
            return , $list
        }
        $Value
    }

    function Get-CanonicalJson {
        param([Parameter(Mandatory)][string]$Text)
        ConvertTo-Json -InputObject (ConvertTo-Sorted -Value (ConvertFrom-Json -InputObject $Text -AsHashtable -Depth 50)) -Depth 50 -Compress
    }

    function Get-FileNameSet {
        param([Parameter(Mandatory)][string]$Path)
        [string[]]@(Get-ChildItem -LiteralPath $Path -File | ForEach-Object { $_.Name } | Sort-Object -CaseSensitive)
    }

    # A temp copy of the committed expectations, to be broken by a test.
    function New-ExpectationCopy {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $copy = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $copy | Out-Null
        Copy-Item -Path (Join-Path $script:committed '*') -Destination $copy
        $copy
    }

    # A small fixture folder, so the cases that need a real run of the resolver stay quick.
    function New-FixtureCopy {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string[]]$Name)
        $copy = Join-Path $TestDrive ('fx-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $copy | Out-Null
        foreach ($item in $Name) { Copy-Item -LiteralPath (Join-Path $script:profiles $item) -Destination $copy }
        $copy
    }

    function Test-WrappedModules {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param([Parameter(Mandatory)][string]$ModulesJson)
        [bool](Test-Json -Json ('{"spec":{"modules":' + $ModulesJson + '}}') -SchemaFile $script:schemaFile -ErrorAction SilentlyContinue)
    }
}

Describe 'Export-ParityExpectations - the committed expectations' {

    It 'writes exactly the files that are committed, and each holds the same document' {
        $out = Join-Path $TestDrive 'written'

        $run = Invoke-Exporter -Argument @('-OutputFolder', $out)

        $run.ExitCode | Should -Be 0
        $names = Get-FileNameSet -Path $out
        $names.Count | Should -BeGreaterOrEqual 17
        $names | Should -BeExactly (Get-FileNameSet -Path $script:committed)
        foreach ($name in $names) {
            $written = Get-CanonicalJson -Text ([System.IO.File]::ReadAllText((Join-Path $out $name)))
            $kept = Get-CanonicalJson -Text ([System.IO.File]::ReadAllText((Join-Path $script:committed $name)))
            $written | Should -BeExactly $kept -Because "$name is what the resolver answers today"
        }
    }

    It 'has one expectation for each top-level fixture, and none for the folders of mock descriptors' {
        $fixtures = [string[]]@(Get-ChildItem -LiteralPath $script:profiles -File -Filter '*.json' | ForEach-Object { $_.BaseName } | Sort-Object -CaseSensitive)
        $expectations = [string[]]@(Get-ChildItem -LiteralPath $script:committed -File | ForEach-Object { $_.Name -replace '\.expected\.json$', '' } | Sort-Object -CaseSensitive)

        $expectations | Should -BeExactly $fixtures
        Get-ChildItem -LiteralPath $script:committed -Directory | Should -BeNullOrEmpty
    }

    It 'gives every fixture an answer for the five CELL types, in order, and every valid one a source' {
        foreach ($file in Get-ChildItem -LiteralPath $script:committed -File) {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName)) -AsHashtable -Depth 50
            $document.fixture | Should -BeExactly ($file.Name -replace '\.expected\.json$', '')
            @($document.results.Keys) | Should -BeExactly $script:cellTypes
            foreach ($cellType in $script:cellTypes) {
                $result = $document.results[$cellType]
                if ($result.valid) {
                    $result.source | Should -BeIn @('defaults', 'overrides')
                    @($result.entries).Count | Should -BeGreaterThan 0
                }
                else {
                    @($result.errors).Count | Should -BeGreaterThan 0
                }
            }
        }
    }

    It 'maps a profile with no key to defaults and one with a key to overrides' {
        $empty = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:committed 'valid-defaults-only.expected.json'))) -AsHashtable -Depth 50
        $keyed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:committed 'valid-override-all-fields.expected.json'))) -AsHashtable -Depth 50

        foreach ($cellType in $script:cellTypes) {
            $empty.results[$cellType].source | Should -BeExactly 'defaults'
            $keyed.results[$cellType].source | Should -BeExactly 'overrides'
        }
    }
}

Describe 'Export-ParityExpectations - -Check' {

    It 'exits 0 and prints nothing on the committed files' {
        $run = Invoke-Exporter -Argument @('-Check')

        $run.ExitCode | Should -Be 0
        $run.Output | Should -BeNullOrEmpty
    }

    It 'exits 1 and names a file whose answer changed' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json', 'invalid-unknown-key.json'
        $out = Join-Path $TestDrive 'check-differs'
        (Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out)).ExitCode | Should -Be 0
        $victim = Join-Path $out 'invalid-unknown-key.expected.json'
        [System.IO.File]::WriteAllText($victim, [System.IO.File]::ReadAllText($victim).Replace('"valid": false', '"valid": true'))

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeExactly @('differs: invalid-unknown-key.expected.json')
    }

    It 'does not count white space or line endings as a difference' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json'
        $out = Join-Path $TestDrive 'check-space'
        (Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out)).ExitCode | Should -Be 0
        $file = Join-Path $out 'valid-defaults-only.expected.json'
        $original = [System.IO.File]::ReadAllText($file)
        $compact = ConvertTo-Json -InputObject (ConvertFrom-Json -InputObject $original -Depth 50) -Depth 50 -Compress
        $compact.Length | Should -BeLessThan $original.Length
        [System.IO.File]::WriteAllText($file, $compact + "`r`n`r`n")

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out, '-Check')

        $run.ExitCode | Should -Be 0
        $run.Output | Should -BeNullOrEmpty
    }

    It 'exits 1 and names a file that is missing' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json', 'valid-passthrough.json'
        $out = Join-Path $TestDrive 'check-missing'
        (Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out)).ExitCode | Should -Be 0
        Remove-Item -LiteralPath (Join-Path $out 'valid-passthrough.expected.json')

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeExactly @('missing: valid-passthrough.expected.json')
    }

    It 'exits 1 and names a file whose fixture is gone, and ignores a file that is not an expectation' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json'
        $out = Join-Path $TestDrive 'check-extra'
        (Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out)).ExitCode | Should -Be 0
        [System.IO.File]::WriteAllText((Join-Path $out 'gone.expected.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $out 'notes.txt'), 'not an expectation')

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeExactly @('extra: gone.expected.json')
    }

    It 'writes nothing, not even the folder' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json'
        $out = Join-Path $TestDrive 'check-writes-nothing'

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeExactly @('missing: valid-defaults-only.expected.json')
        Test-Path -LiteralPath $out | Should -BeFalse
    }
}

Describe 'Export-ParityExpectations - writing' {

    It 'writes nothing under -WhatIf' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json'
        $out = Join-Path $TestDrive 'whatif'

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out, '-WhatIf')

        $run.ExitCode | Should -Be 0
        Test-Path -LiteralPath $out | Should -BeFalse
    }

    It 'removes an expectation whose fixture no longer exists, and leaves other files alone' {
        $fixtures = New-FixtureCopy -Name 'valid-defaults-only.json'
        $out = Join-Path $TestDrive 'stale'
        New-Item -ItemType Directory -Path $out | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $out 'gone.expected.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $out 'notes.txt'), 'keep me')

        (Invoke-Exporter -Argument @('-FixtureFolder', $fixtures, '-OutputFolder', $out)).ExitCode | Should -Be 0

        Get-FileNameSet -Path $out | Should -BeExactly @('notes.txt', 'valid-defaults-only.expected.json')
    }

    It 'refuses a fixture folder that does not exist' {
        $run = Invoke-Exporter -Argument @('-FixtureFolder', (Join-Path $TestDrive 'no-such-folder'), '-OutputFolder', (Join-Path $TestDrive 'never'))

        $run.ExitCode | Should -Not -Be 0
        ($run.Output -join "`n") | Should -Match 'Fixture folder not found'
        Test-Path -LiteralPath (Join-Path $TestDrive 'never') | Should -BeFalse
    }

    It 'refuses a fixture folder without a profile, so a wrong path cannot empty the expectations' {
        $empty = Join-Path $TestDrive 'no-profiles'
        New-Item -ItemType Directory -Path $empty | Out-Null
        $out = New-ExpectationCopy
        $before = Get-FileNameSet -Path $out

        $run = Invoke-Exporter -Argument @('-FixtureFolder', $empty, '-OutputFolder', $out)

        $run.ExitCode | Should -Not -Be 0
        ($run.Output -join "`n") | Should -Match 'holds no profile'
        Get-FileNameSet -Path $out | Should -BeExactly $before
    }
}

Describe 'bcdr-manifest.schema.json - the partial schema for spec.modules' {

    It 'is a JSON Schema 2020-12 document with the identifier of the raw repository, and says it is partial' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:schemaFile)) -AsHashtable -Depth 50

        $schema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $schema['$id'] | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/manifests/schema/bcdr-manifest.schema.json'
        $schema['$id'] | Should -Not -Match 'forge\.(azure|microsoft)\.com'
        $schema.description | Should -Match '^Partial manifest schema'
        $schema.description | Should -Match 'spec\.modules'
    }

    It 'describes only spec.modules and leaves every other property of a manifest open' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:schemaFile)) -AsHashtable -Depth 50

        @($schema.properties.Keys) | Should -BeExactly @('spec')
        @($schema.properties.spec.properties.Keys) | Should -BeExactly @('modules')
        $schema.Keys | Should -Not -Contain 'additionalProperties'
        $schema.Keys | Should -Not -Contain 'required'
        $schema.properties.spec.Keys | Should -Not -Contain 'additionalProperties'
        $open = '{"recovery":{"mode":"basic","regions":["primary"]},"x":[1,2],"spec":{"region":"eastus2","modules":{"defender-ti":{"enabled":true},"partner-scan":{"enabled":true,"partner":"litware"}}}}'
        Test-Json -Json $open -SchemaFile $script:schemaFile | Should -BeTrue
        Test-Json -Json '{"spec":"not a mapping"}' -SchemaFile $script:schemaFile | Should -BeTrue
        Test-Json -Json '{"name":"no spec at all"}' -SchemaFile $script:schemaFile | Should -BeTrue
    }

    It 'bundles an exact copy of scan-module-entry.schema.json, under its own identifier' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:schemaFile)) -AsHashtable -Depth 50
        $standalone = [System.IO.File]::ReadAllText($script:entrySchemaFile)

        @($schema['$defs'].Keys) | Should -BeExactly @('scanModuleEntry')
        $embedded = ConvertTo-Json -InputObject (ConvertTo-Sorted -Value $schema['$defs'].scanModuleEntry) -Depth 50 -Compress
        $embedded | Should -BeExactly (Get-CanonicalJson -Text $standalone) -Because 'the bundled copy must follow the standalone schema'
        $schema['$defs'].scanModuleEntry['$id'] | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/manifests/schema/scan-module-entry.schema.json'
    }

    It 'names exactly the modules of the catalog, each as a scan module entry' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:schemaFile)) -AsHashtable -Depth 50
        $ids = [string[]]@(Get-ChildItem -LiteralPath $script:catalogFolder -File -Filter '*.json' | ForEach-Object {
                (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($_.FullName)) -AsHashtable -Depth 50).id
            } | Sort-Object -CaseSensitive)

        $named = $schema.properties.spec.properties.modules.properties
        $ids.Count | Should -BeGreaterOrEqual 16
        [string[]]@($named.Keys | Sort-Object -CaseSensitive) | Should -BeExactly $ids
        foreach ($id in $ids) {
            $named[$id]['$ref'] | Should -BeExactly 'scan-module-entry.schema.json' -Because "$id is a scan module"
            @($named[$id].Keys) | Should -BeExactly @('$ref')
        }
    }

    It 'passes the shared valid fixture <Name> when it is the spec.modules of a manifest' -ForEach $script:validFixture {
        Test-WrappedModules -ModulesJson ([System.IO.File]::ReadAllText((Join-Path $script:profiles $Name))) | Should -BeTrue
    }

    It 'refuses the shared invalid fixture <Name>, whose fault is in the shape of an entry' -ForEach $script:shapeInvalidFixture {
        Test-WrappedModules -ModulesJson ([System.IO.File]::ReadAllText((Join-Path $script:profiles $Name))) | Should -BeFalse
    }

    It 'leaves the fault of <Name> to the options schema of the descriptor, which this schema cannot see' -ForEach $script:optionInvalidFixture {
        Test-WrappedModules -ModulesJson ([System.IO.File]::ReadAllText((Join-Path $script:profiles $Name))) | Should -BeTrue
    }

    It 'judges <Name> as <Expected>' -ForEach @(
        @{ Name = 'a scan module whose entry is not an object'; Modules = '{"defender-ti":"x"}'; Expected = $false }
        @{ Name = 'a scan module with an empty entry'; Modules = '{"defender-ti":{}}'; Expected = $false }
        @{ Name = 'a scan module with a key the entry does not have'; Modules = '{"defender-ti":{"enabled":true,"zzz":1}}'; Expected = $false }
        @{ Name = 'a scan module with an enabled that is not a boolean'; Modules = '{"defender-ti":{"enabled":"yes"}}'; Expected = $false }
        @{ Name = 'a scan module required with the advisory mode'; Modules = '{"defender-ti":{"enabled":true,"mode":"advisory","required":true}}'; Expected = $false }
        @{ Name = 'a scan module required with the gate mode'; Modules = '{"defender-ti":{"enabled":true,"mode":"gate","required":true}}'; Expected = $true }
        @{ Name = 'a scan module required with no mode, which the CELL type decides'; Modules = '{"defender-ti":{"enabled":true,"required":true}}'; Expected = $true }
        @{ Name = 'a disabled scan module, whatever else it says'; Modules = '{"defender-ti":{"enabled":false,"mode":"advisory","required":true}}'; Expected = $true }
        @{ Name = 'a key that is no scan module, with no scan key'; Modules = '{"partner-scan":{"enabled":true,"partner":"litware"}}'; Expected = $true }
        @{ Name = 'a key that is no scan module, with a mode'; Modules = '{"zzz-engine":{"enabled":true,"mode":"gate"}}'; Expected = $false }
        @{ Name = 'a key that is no scan module, with required'; Modules = '{"zzz-engine":{"enabled":true,"required":false}}'; Expected = $false }
        @{ Name = 'a key that is no scan module, with options'; Modules = '{"zzz-engine":{"enabled":true,"options":{}}}'; Expected = $false }
        @{ Name = 'a key that is no scan module, with a value that is not an object'; Modules = '{"zzz-engine":3}'; Expected = $true }
        @{ Name = 'a spec.modules that is a sequence'; Modules = '[1,2]'; Expected = $true }
        @{ Name = 'a spec.modules that is a string'; Modules = '"text"'; Expected = $true }
        @{ Name = 'a spec.modules that is null'; Modules = 'null'; Expected = $true }
        @{ Name = 'an empty spec.modules'; Modules = '{}'; Expected = $true }
    ) {
        Test-WrappedModules -ModulesJson $Modules | Should -Be $Expected
    }
}
