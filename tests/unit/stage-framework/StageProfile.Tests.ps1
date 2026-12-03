#Requires -Version 7.4
#Requires -Modules Pester

# StageProfile.psm1, the stage catalog and the stage profile resolver.
# What this file guards, in the order of the blocks:
#   1. Get-StageModuleCatalog: both catalog folders, each with its own schema, the four members added to a scan descriptor and nothing else, the ordinal
#      id order, the stage folder rules, every problem of a catalog in one typed error, a changed file checked again.
#   2. ConvertTo-StageManifest: a document with a spec member unchanged, a bare module map wrapped, the typed StageManifestFormat and its four reasons.
#   3. Resolve-StageProfile: the scan stage equals Resolve-ScanProfile on the shared members; the other stages layer the descriptor default, the manifest and the
#      profile file (the highest layer that names a module decides its entry), one id in two places and an id of another stage in the wrong place are errors.
#   4. Test-StageProfile: the unknown module message, a preview module that is required, the typo warning (at most two edits), timeoutMinutes, the closed keys.
# The catalog is the small one in tests/stage-framework/fixtures/stage-profile/catalog (three scan descriptors that are copies of real ones, six stage-module
# descriptors); every negative case is a copy of it under $TestDrive with one planted defect. The real catalog is read by one smoke test and never pinned.

BeforeDiscovery {
    $script:CellTypeCase = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics') | ForEach-Object { @{ CellTypeName = $_ } }
    $script:StageCount = @(
        @{ StageName = 'protect'; Count = 1 }, @{ StageName = 'deploy'; Count = 0 }, @{ StageName = 'restore'; Count = 3 }, @{ StageName = 'integrity'; Count = 1 }
        @{ StageName = 'scan'; Count = 3 }, @{ StageName = 'functional'; Count = 1 }, @{ StageName = 'score'; Count = 0 }, @{ StageName = 'respond'; Count = 0 }
    )
    # label | the manifest (JSON) | the stage | the message that must be among the errors
    $script:EntryRefusal = @(
        @{ Label = 'an entry that is not an object'; Json = '{"spec":{"modules":{"example-restore-provider":5}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': entry must be an object" }
        @{ Label = 'an unknown key'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"bogus":1}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': unknown key 'bogus'" }
        @{ Label = 'no enabled'; Json = '{"spec":{"modules":{"example-restore-provider":{"mode":"gate"}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': enabled must be true or false" }
        @{ Label = 'enabled as text'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":"yes"}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': enabled must be true or false" }
        @{ Label = 'a mode that is neither gate nor advisory'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"mode":"both"}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': mode must be 'gate' or 'advisory'" }
        @{ Label = 'a mode in capitals'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"mode":"Gate"}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': mode must be 'gate' or 'advisory'" }
        @{ Label = 'required as text'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"required":"yes"}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': required must be true or false" }
        @{ Label = 'options that are an array'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"options":[]}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': options must be an object" }
        @{ Label = 'required with advisory'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"required":true,"mode":"advisory"}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': required:true needs mode 'gate'" }
        @{ Label = 'required on a preview module'; Json = '{"spec":{"modules":{"example-restore-preview":{"enabled":true,"mode":"gate","required":true}}}}'; StageName = 'restore'; Message = "Module 'example-restore-preview': a preview module cannot be required" }
        @{ Label = 'an option value that breaks its schema'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"options":{"retainCopies":9}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': option 'retainCopies' is invalid: *" }
        @{ Label = 'an option that the closed schema does not know'; Json = '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"options":{"nope":1}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-provider': unknown option 'nope'" }
        @{ Label = 'timeoutMinutes of 0 on a module whose schema is open'; Json = '{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":0}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-planned': timeoutMinutes must be a whole number from 1 to 1440" }
        @{ Label = 'timeoutMinutes of 1441'; Json = '{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":1441}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-planned': timeoutMinutes must be a whole number from 1 to 1440" }
        @{ Label = 'timeoutMinutes of 1.5'; Json = '{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":1.5}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-planned': timeoutMinutes must be a whole number from 1 to 1440" }
        @{ Label = 'timeoutMinutes as text'; Json = '{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":"30"}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-planned': timeoutMinutes must be a whole number from 1 to 1440" }
        @{ Label = 'timeoutMinutes as a boolean'; Json = '{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":true}}}}}'; StageName = 'restore'; Message = "Module 'example-restore-planned': timeoutMinutes must be a whole number from 1 to 1440" }
        @{ Label = 'a module of another stage in the wrong section'; Json = '{"spec":{"validation":{"integrity":{"example-functional-test":{"enabled":true}}}}}'; StageName = 'integrity'; Message = "Module 'example-functional-test' belongs to the stage 'functional', not to 'integrity'" }
        @{ Label = 'one id in two places'; Json = '{"spec":{"modules":{"example-integrity-check":{"enabled":true}},"validation":{"integrity":{"example-integrity-check":{"enabled":false}}}}}'; StageName = 'integrity'; Message = "Module 'example-integrity-check' is set in two places: spec.modules and spec.validation.integrity" }
        @{ Label = 'an unknown module that has the shape of an entry'; Json = '{"spec":{"modules":{"mystery-module":{"enabled":true,"mode":"gate"}}}}'; StageName = 'restore'; Message = "Unknown stage module 'mystery-module'. Known: defender-posture, defender-ti, example-functional-test, example-integrity-check, example-protect-posture, example-restore-planned, example-restore-preview, example-restore-provider, sql-classification" }
        @{ Label = 'spec.modules that is not an object'; Json = '{"spec":{"modules":[]}}'; StageName = 'restore'; Message = 'spec.modules must be an object' }
        @{ Label = 'spec.validation.integrity that is not an object'; Json = '{"spec":{"validation":{"integrity":5}}}'; StageName = 'integrity'; Message = 'spec.validation.integrity must be an object' }
    )
    $script:TimeoutValid = @(@{ Value = 1 }, @{ Value = 15 }, @{ Value = 1440 }, @{ Value = 30.0 })

    # A weight that a descriptor cannot hold (the schema makes it a number from 0 up) and that a row builder may still be handed: what the profile resolver makes of it.
    # Has false leaves the member out. Expected is the weight of the row: the number itself when it is a finite number of a number type, else 1 (the scan foundation's rule).
    $script:WeightCase = @(
        @{ Label = 'a whole number 2'; Has = $true; Value = 2; Expected = 2.0 }
        @{ Label = 'a fraction 2.5'; Has = $true; Value = 2.5; Expected = 2.5 }
        @{ Label = 'zero'; Has = $true; Value = 0; Expected = 0.0 }
        @{ Label = 'a negative number'; Has = $true; Value = -1; Expected = -1.0 }
        @{ Label = '[uint64]::MaxValue'; Has = $true; Value = [uint64]::MaxValue; Expected = [double][uint64]::MaxValue }
        @{ Label = 'a big integer above [long]::MaxValue'; Has = $true; Value = [System.Numerics.BigInteger]::Pow(2, 70); Expected = [double][System.Numerics.BigInteger]::Pow(2, 70) }
        @{ Label = 'a member that is missing'; Has = $false; Value = 0; Expected = 1.0 }
        @{ Label = 'null'; Has = $true; Value = $null; Expected = 1.0 }
        @{ Label = 'text that looks like a number'; Has = $true; Value = '7'; Expected = 1.0 }
        @{ Label = 'a boolean'; Has = $true; Value = $true; Expected = 1.0 }
        @{ Label = 'a character'; Has = $true; Value = [char]1; Expected = 1.0 }
        @{ Label = 'not a number'; Has = $true; Value = [double]::NaN; Expected = 1.0 }
        @{ Label = 'positive infinity'; Has = $true; Value = [double]::PositiveInfinity; Expected = 1.0 }
        @{ Label = 'negative infinity'; Has = $true; Value = [double]::NegativeInfinity; Expected = 1.0 }
        @{ Label = 'a big integer that no double holds'; Has = $true; Value = [System.Numerics.BigInteger]::Pow(10, 400); Expected = 1.0 }
        @{ Label = 'a list'; Has = $true; Value = @(2, 3); Expected = 1.0 }
    )
    # How the default of a descriptor for the CELL type may be spelt, and whether the module is recommended then (only the boolean true is).
    $script:RecommendedCase = @(
        @{ Label = 'the boolean true'; Shape = 'true'; Expected = $true }
        @{ Label = 'the boolean false'; Shape = 'false'; Expected = $false }
        @{ Label = 'the text true'; Shape = 'text'; Expected = $false }
        @{ Label = 'the number 1'; Shape = 'number'; Expected = $false }
        @{ Label = 'null'; Shape = 'null'; Expected = $false }
        @{ Label = 'no enabled member'; Shape = 'no-enabled'; Expected = $false }
        @{ Label = 'no entry for the CELL type'; Shape = 'no-cell-type'; Expected = $false }
        @{ Label = 'no byCellType member'; Shape = 'no-by-cell-type'; Expected = $false }
        @{ Label = 'no defaults member'; Shape = 'no-defaults'; Expected = $false }
    )
}

BeforeAll {
    # Recorded before the first import: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibRoot 'StageProfile.psm1'
    $script:Catalog = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'stage-profile' 'catalog'
    $script:ProfileFixture = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'stage-profile' 'profiles'
    $script:RealCatalog = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
    $script:SurfacePath = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'surface' 'stage-surface.json'
    # The members of a row, in order, as the pinned surface says them: the fixture is the one place that lists them.
    $script:RowMemberText = (@(([System.IO.File]::ReadAllText($script:SurfacePath) | ConvertFrom-Json -Depth 20).vocabularies.profileRow.members) -join '|')
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:AllIds = 'defender-posture, defender-ti, example-functional-test, example-integrity-check, example-protect-posture, example-restore-planned, example-restore-preview, example-restore-provider, sql-classification'

    function New-CatalogCopy {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Parent)
        $root = Join-Path $Parent ([guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $script:Catalog -Destination $root -Recurse
        $root
    }

    function Get-Failure {
        # The ErrorRecord that a script block throws, or $null. The tests read its id, its target (the messages) and its text.
        [CmdletBinding()]
        param([Parameter(Mandatory)][scriptblock]$Block)
        try { $null = & $Block; return $null } catch { return $_ }
    }

    function Read-Doc {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Json)
        ConvertFrom-Json -InputObject $Json -Depth 50
    }

    function Get-ProjectedEntry {
        # The members that the parity check compares: what Resolve-ScanProfile gives for a module, projected to a row, and the two members that the stage profile adds to a row, derived
        # here by hand from the same descriptor: recommended is the default of the CELL type being on, and weight is the number that the descriptor holds.
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Entry, [Parameter(Mandatory)][string]$CellType)
        [pscustomobject]@{
            id          = [string]$Entry.id
            enabled     = [bool]$Entry.enabled
            mode        = [string]$Entry.mode
            required    = [bool]$Entry.required
            options     = (ConvertTo-ScanJson -InputObject $Entry.options -Depth 20 -Compress)
            source      = $(if ([string]$Entry.source -ceq 'override') { 'profile' } else { 'default' })
            reason      = $(if ([bool]$Entry.enabled) { '<null>' } else { 'disabled' })
            class       = [string]$Entry.descriptor.class
            recommended = ($Entry.descriptor.defaults.byCellType.$CellType.enabled -eq $true)
            weight      = [double]$Entry.descriptor.weight
        }
    }

    function Get-ProjectedRow {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Row)
        [pscustomobject]@{
            id          = [string]$Row.id
            enabled     = [bool]$Row.enabled
            mode        = [string]$Row.mode
            required    = [bool]$Row.required
            options     = (ConvertTo-ScanJson -InputObject $Row.options -Depth 20 -Compress)
            source      = [string]$Row.source
            reason      = $(if ($null -eq $Row.reason) { '<null>' } else { [string]$Row.reason })
            class       = [string]$Row.class
            recommended = $Row.recommended
            weight      = $Row.weight
        }
    }

    $script:EmptyManifest = Read-Doc -Json '{}'
    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanProfile.psm1')
    Import-Module $script:ModulePath -ErrorAction Stop
}

AfterAll {
    # A shared library that another file loaded stays, with the instance that its dependents hold: the one-process run of tests/unit must see the module table as it was.
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported unless they are in the top-level table.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'Get-StageModuleCatalog' {
    It 'reads the scan folder and every stage folder, validated, in ordinal id order' {
        $ids = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog | ForEach-Object { $_.id })
        ($ids -join ', ') | Should -BeExactly $script:AllIds
    }

    It 'gives -Stage <StageName> exactly the modules of that stage' -ForEach $script:StageCount {
        $found = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage $StageName)
        $found.Count | Should -Be $Count
        foreach ($descriptor in $found) { $descriptor.stage | Should -BeExactly $StageName }
    }

    It 'adds only stage, maturity, tier and native to a scan descriptor, and keeps its priority' {
        $raw = Get-Content -LiteralPath (Join-Path $script:Catalog 'scan-engines' 'defender-ti.json') -Raw | ConvertFrom-Json
        $descriptor = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage scan) | Where-Object { $_.id -ceq 'defender-ti' }
        $added = @($descriptor.PSObject.Properties.Name | Where-Object { $_ -cnotin $raw.PSObject.Properties.Name })
        ($added | Sort-Object) -join ',' | Should -BeExactly 'maturity,native,stage,tier'
        $descriptor.stage | Should -BeExactly 'scan'
        $descriptor.tier | Should -BeExactly 'P1'
        $descriptor.priority | Should -BeExactly 'P1'
        $descriptor.native | Should -BeTrue
        foreach ($name in $raw.PSObject.Properties.Name) { (ConvertTo-ScanJson -InputObject $descriptor.$name -Depth 20 -Compress) | Should -BeExactly (ConvertTo-ScanJson -InputObject $raw.$name -Depth 20 -Compress) }
    }

    It 'derives maturity from status: available is ga and any other status is planned' {
        $byId = @{}
        foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage scan)) { $byId[$descriptor.id] = $descriptor }
        $byId['defender-posture'].maturity | Should -BeExactly 'ga'
        $byId['defender-ti'].maturity | Should -BeExactly 'planned'
        $byId['sql-classification'].maturity | Should -BeExactly 'planned'
    }

    It 'returns a stage-module descriptor as its file holds it, with no member added' {
        $raw = Get-Content -LiteralPath (Join-Path $script:Catalog 'stage-modules' 'integrity' 'example-integrity-check.json') -Raw | ConvertFrom-Json
        $descriptor = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage integrity)[0]
        ($descriptor.PSObject.Properties.Name -join '|') | Should -BeExactly ($raw.PSObject.Properties.Name -join '|')
        $descriptor.maturity | Should -BeExactly 'ga'
    }

    It 'returns new objects on every call' {
        $first = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage restore)
        $first[0].displayName = 'edited'
        @(Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage restore)[0].displayName | Should -Not -BeExactly 'edited'
    }

    It 'reads the real catalog by default for the scan stage: every real scan descriptor is a stage scan descriptor' {
        $real = @(Get-ScanCatalog)
        $found = @(Get-StageModuleCatalog -CatalogRoot $script:RealCatalog -Stage scan)
        ($found | ForEach-Object { $_.id }) -join ',' | Should -BeExactly (($real | ForEach-Object { $_.id }) -join ',')
        $found.Count | Should -BeGreaterThan 10
    }

    It 'reads the real catalog without -Stage: every real scan descriptor is in it, and the registry and the README of stage-modules are no descriptor' {
        $all = @(Get-StageModuleCatalog -CatalogRoot $script:RealCatalog)
        $scan = @(Get-StageModuleCatalog -CatalogRoot $script:RealCatalog -Stage scan)
        $all.Count | Should -BeGreaterOrEqual $scan.Count
        foreach ($descriptor in $scan) { @($all | Where-Object { $_.id -ceq $descriptor.id }) | Should -HaveCount 1 }
        @($all | Where-Object { $_.id -ceq 'canonical-registry' }) | Should -HaveCount 0
    }

    It 'ignores a file that is not JSON and the registry file at the root of stage-modules' {
        $root = New-CatalogCopy -Parent $TestDrive
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'README.txt'), 'notes', $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'canonical-registry.json'), '{"schemaVersion":1}', $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'restore' 'notes.txt'), 'notes', $script:Utf8)
        @(Get-StageModuleCatalog -CatalogRoot $root).Count | Should -Be 9
    }

    It 'does not read the folder of a stage that was not asked for, and does when none was' {
        $root = New-CatalogCopy -Parent $TestDrive
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'integrity' 'example-integrity-check.json'), '{ broken', $script:Utf8)
        @(Get-StageModuleCatalog -CatalogRoot $root -Stage restore).Count | Should -Be 3
        (Get-Failure { Get-StageModuleCatalog -CatalogRoot $root }).FullyQualifiedErrorId | Should -BeExactly 'StageCatalogInvalid'
    }

    It 'refuses <Label>, with the typed error and the message' -ForEach @(
        @{ Label = 'a root that does not exist'; Plant = 'missing-root'; Message = 'Catalog root folder not found: *' }
        @{ Label = 'a root with neither folder'; Plant = 'no-folders'; Message = 'Catalog root has neither a scan-engines folder nor a stage-modules folder: *' }
        @{ Label = 'a descriptor that breaks the stage-descriptor schema'; Plant = 'bad-schema'; Message = "Descriptor 'restore/example-restore-provider.json' is invalid: *" }
        @{ Label = 'a descriptor that is not JSON'; Plant = 'not-json'; Message = "Descriptor 'restore/example-restore-provider.json' is invalid: *" }
        @{ Label = 'a descriptor whose id is not its file name'; Plant = 'id-name'; Message = "Descriptor 'restore/example-restore-provider.json' has the id 'example-restore-other', which must equal its file name" }
        @{ Label = 'a descriptor in the folder of another stage'; Plant = 'wrong-folder'; Message = "Descriptor 'integrity/example-restore-provider.json' has the stage 'restore', which must equal its folder" }
        @{ Label = 'an id used by a scan descriptor and a stage descriptor'; Plant = 'scan-duplicate'; Message = "Descriptor 'restore/defender-ti.json' repeats the id 'defender-ti' of 'scan-engines/defender-ti.json'" }
        @{ Label = 'a folder that names no stage'; Plant = 'unknown-folder'; Message = "Unknown stage folder 'restoree' in stage-modules" }
        @{ Label = 'a scan folder under stage-modules, because the scan modules live in scan-engines'; Plant = 'scan-folder'; Message = "Unknown stage folder 'scan' in stage-modules" }
        @{ Label = 'a stage folder with no descriptor'; Plant = 'empty-folder'; Message = "Catalog folder has no descriptors: stage-modules/deploy" }
        @{ Label = 'a descriptor that is not UTF-8'; Plant = 'not-utf8'; Message = "Descriptor 'restore/example-restore-provider.json' cannot be read as UTF-8 text" }
        @{ Label = 'a scan descriptor that breaks the scan schema'; Plant = 'bad-scan'; Message = "*Descriptor 'defender-ti.json' is invalid*" }
    ) {
        $root = New-CatalogCopy -Parent $TestDrive
        $restore = Join-Path $root 'stage-modules' 'restore'
        switch ($Plant) {
            'missing-root' { $root = Join-Path $TestDrive 'no-such-root' }
            'no-folders' { $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $root }
            'bad-schema' { $text = [System.IO.File]::ReadAllText((Join-Path $restore 'example-restore-provider.json')); [System.IO.File]::WriteAllText((Join-Path $restore 'example-restore-provider.json'), $text.Replace('"weight": 0', '"weight": "heavy"'), $script:Utf8) }
            'not-json' { [System.IO.File]::WriteAllText((Join-Path $restore 'example-restore-provider.json'), '{ broken', $script:Utf8) }
            'id-name' { $text = [System.IO.File]::ReadAllText((Join-Path $restore 'example-restore-provider.json')); [System.IO.File]::WriteAllText((Join-Path $restore 'example-restore-provider.json'), $text.Replace('"id": "example-restore-provider"', '"id": "example-restore-other"'), $script:Utf8) }
            'wrong-folder' { Move-Item -LiteralPath (Join-Path $restore 'example-restore-provider.json') -Destination (Join-Path $root 'stage-modules' 'integrity' 'example-restore-provider.json') }
            'scan-duplicate' {
                $text = [System.IO.File]::ReadAllText((Join-Path $restore 'example-restore-provider.json'))
                [System.IO.File]::WriteAllText((Join-Path $restore 'defender-ti.json'), $text.Replace('"id": "example-restore-provider"', '"id": "defender-ti"'), $script:Utf8)
            }
            'unknown-folder' { $null = New-Item -ItemType Directory -Path (Join-Path $root 'stage-modules' 'restoree') }
            'scan-folder' { $null = New-Item -ItemType Directory -Path (Join-Path $root 'stage-modules' 'scan') }
            'empty-folder' { $null = New-Item -ItemType Directory -Path (Join-Path $root 'stage-modules' 'deploy') }
            'not-utf8' { [System.IO.File]::WriteAllBytes((Join-Path $restore 'example-restore-provider.json'), [byte[]](0x7B, 0xFF, 0xFE, 0x7D)) }
            'bad-scan' { $text = [System.IO.File]::ReadAllText((Join-Path $root 'scan-engines' 'defender-ti.json')); [System.IO.File]::WriteAllText((Join-Path $root 'scan-engines' 'defender-ti.json'), $text.Replace('"weight": 1', '"weight": "heavy"'), $script:Utf8) }
        }
        $failure = Get-Failure { Get-StageModuleCatalog -CatalogRoot $root }
        $failure | Should -Not -BeNullOrEmpty -Because 'the catalog is invalid'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageCatalogInvalid'
        @($failure.TargetObject | Where-Object { $_ -like $Message }) | Should -HaveCount 1 -Because (@($failure.TargetObject) -join ' | ')
    }

    It 'reports every problem of a catalog in one error, in file order' {
        $root = New-CatalogCopy -Parent $TestDrive
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'restore' 'example-restore-preview.json'), '{ broken', $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'integrity' 'example-integrity-check.json'), '{ broken', $script:Utf8)
        $failure = Get-Failure { Get-StageModuleCatalog -CatalogRoot $root }
        @($failure.TargetObject).Count | Should -Be 2
        $failure.TargetObject[0] | Should -BeLike "Descriptor 'integrity/*"
        $failure.TargetObject[1] | Should -BeLike "Descriptor 'restore/*"
        $failure.Exception.Message | Should -Be (@($failure.TargetObject) -join '; ')
    }

    It 'checks a changed file again, because only a pass is remembered' {
        $root = New-CatalogCopy -Parent $TestDrive
        @(Get-StageModuleCatalog -CatalogRoot $root).Count | Should -Be 9
        [System.IO.File]::WriteAllText((Join-Path $root 'stage-modules' 'restore' 'example-restore-preview.json'), '{ broken', $script:Utf8)
        (Get-Failure { Get-StageModuleCatalog -CatalogRoot $root }).FullyQualifiedErrorId | Should -BeExactly 'StageCatalogInvalid'
    }

    It 'reads a relative -CatalogRoot from the current PowerShell location' {
        $root = New-CatalogCopy -Parent $TestDrive
        Push-Location -LiteralPath (Split-Path -Parent $root)
        try { @(Get-StageModuleCatalog -CatalogRoot (Split-Path -Leaf $root)).Count | Should -Be 9 }
        finally { Pop-Location }
    }

    It 'does not name a stage that differs only by an ignorable character' {
        { Get-StageModuleCatalog -CatalogRoot $script:Catalog -Stage "scan$([char]0x00AD)" } | Should -Throw
    }
}

Describe 'ConvertTo-StageManifest' {
    It 'returns a document that has a spec member unchanged, as the same object' {
        $document = Read-Doc -Json '{"spec":{"modules":{}},"metadata":{"name":"x"}}'
        [object]::ReferenceEquals((ConvertTo-StageManifest -Document $document), $document) | Should -BeTrue
    }

    It 'allows a partial manifest: a document whose spec has no modules is returned unchanged' {
        $document = Read-Doc -Json '{"spec":{}}'
        [object]::ReferenceEquals((ConvertTo-StageManifest -Document $document), $document) | Should -BeTrue
    }

    It 'wraps any other object as the bare module map of spec.modules' -ForEach @(
        @{ Json = '{"example-restore-provider":{"enabled":true}}' }
        @{ Json = '{}' }
        @{ Json = '{"Spec":{"modules":{}}}' }
        @{ Json = '{"specs":1}' }
    ) {
        $document = Read-Doc -Json $Json
        $manifest = ConvertTo-StageManifest -Document $document
        ($manifest.PSObject.Properties.Name -join ',') | Should -BeExactly 'spec'
        ($manifest.spec.PSObject.Properties.Name -join ',') | Should -BeExactly 'modules'
        [object]::ReferenceEquals($manifest.spec.modules, $document) | Should -BeTrue
    }

    It 'reads a file with spec as it is, and a bare module map wrapped' {
        $withSpec = ConvertTo-StageManifest -Path (Join-Path $script:ProfileFixture 'with-spec.json')
        ($withSpec.spec.modules.PSObject.Properties.Name -join ',') | Should -BeExactly 'example-restore-provider,defender-ti'
        $bare = ConvertTo-StageManifest -Path (Join-Path $script:ProfileFixture 'bare-map.json')
        ($bare.spec.modules.PSObject.Properties.Name -join ',') | Should -BeExactly 'example-integrity-check,defender-ti,example-restore-provider'
    }

    It 'reads a relative -Path from the current PowerShell location' {
        Copy-Item -LiteralPath (Join-Path $script:ProfileFixture 'bare-map.json') -Destination (Join-Path $TestDrive 'here.json')
        Push-Location -LiteralPath $TestDrive
        try { (ConvertTo-StageManifest -Path 'here.json').spec.modules.'defender-ti'.enabled | Should -BeFalse }
        finally { Pop-Location }
    }

    It 'raises StageManifestFormat with the reason <Reason> for <Label>' -ForEach @(
        @{ Label = 'a JSON array'; Reason = 'not-an-object'; Text = '[]' }
        @{ Label = 'a JSON string'; Reason = 'not-an-object'; Text = '"text"' }
        @{ Label = 'a JSON number'; Reason = 'not-an-object'; Text = '5' }
        @{ Label = 'a JSON null'; Reason = 'not-an-object'; Text = 'null' }
        @{ Label = 'broken JSON'; Reason = 'invalid-json'; Text = '{"a": ' }
        @{ Label = 'an empty file'; Reason = 'invalid-json'; Text = '' }
    ) {
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, $Text, $script:Utf8)
        $failure = Get-Failure { ConvertTo-StageManifest -Path $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageManifestFormat'
        $failure.Exception.GetType().Name | Should -BeExactly 'StageManifestFormat'
        $failure.Exception.Reason | Should -BeExactly $Reason
    }

    It 'raises the reason unreadable for a file that is missing' {
        $failure = Get-Failure { ConvertTo-StageManifest -Path (Join-Path $TestDrive 'no-such-file.json') }
        $failure.Exception.Reason | Should -BeExactly 'unreadable'
    }

    It 'raises the reason not-an-object for a document that is no object: <Label>' -ForEach @(
        @{ Label = 'text'; Value = 'text' }
        @{ Label = 'a number'; Value = 5 }
        @{ Label = 'a list'; Value = @(1, 2) }
    ) {
        $failure = Get-Failure { ConvertTo-StageManifest -Document $Value }
        $failure.Exception.Reason | Should -BeExactly 'not-an-object'
    }

    It 'raises the reason not-an-object for a $null document' {
        $failure = Get-Failure { ConvertTo-StageManifest -Document $null }
        $failure.Exception.Reason | Should -BeExactly 'not-an-object'
    }

    It 'raises the reason bad-input when both inputs or neither is given' {
        (Get-Failure { ConvertTo-StageManifest }).Exception.Reason | Should -BeExactly 'bad-input'
        (Get-Failure { ConvertTo-StageManifest -Document $script:EmptyManifest -Path (Join-Path $script:ProfileFixture 'bare-map.json') }).Exception.Reason | Should -BeExactly 'bad-input'
    }

    It 'does not echo what the file holds in a message' {
        $path = Join-Path $TestDrive 'planted.json'
        [System.IO.File]::WriteAllText($path, '{"planted-value-q9x": ', $script:Utf8)
        (Get-Failure { ConvertTo-StageManifest -Path $path }).Exception.Message | Should -Not -Match 'q9x'
    }
}

Describe 'Resolve-StageProfile for the scan stage: what Resolve-ScanProfile returns, projected to the row' {
    BeforeAll {
        $script:ScanProfileOk = Join-Path $TestDrive 'scan-ok.json'
        [System.IO.File]::WriteAllText($script:ScanProfileOk, '{"defender-ti":{"enabled":false},"defender-posture":{"enabled":true,"mode":"gate","required":true,"options":{"timeoutMinutes":30}},"sql-classification":{"enabled":true},"custom-key":{"x":1}}', $script:Utf8)
        $script:ScanProfileBad = Join-Path $TestDrive 'scan-bad.json'
        [System.IO.File]::WriteAllText($script:ScanProfileBad, '{"sql-classification":{"enabled":true,"mode":"gate"},"defender-ti":{"enabled":true,"options":{"bogus":1}},"unknown-thing":{"enabled":true,"mode":"gate"}}', $script:Utf8)
        $script:ScanCatalog = Join-Path $script:Catalog 'scan-engines'
    }

    It 'gives the same id, enabled, mode, required, options, source, reason and class for <CellTypeName> with no profile, and the recommended and weight that the descriptor says' -ForEach $script:CellTypeCase {
        $expected = @((Resolve-ScanProfile -CellType $CellTypeName -CatalogPath $script:ScanCatalog).entries | ForEach-Object { Get-ProjectedEntry -Entry $_ -CellType $CellTypeName })
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType $CellTypeName -Stage scan -CatalogRoot $script:Catalog)
        $rows.Count | Should -Be $expected.Count
        for ($index = 0; $index -lt $rows.Count; $index++) {
            ((Get-ProjectedRow -Row $rows[$index]) | ConvertTo-Json -Compress) | Should -BeExactly ($expected[$index] | ConvertTo-Json -Compress)
            $rows[$index].stage | Should -BeExactly 'scan'
        }
    }

    It 'gives the same members for <CellTypeName> with a profile file, and source profile for the entries it names' -ForEach $script:CellTypeCase {
        $expected = @((Resolve-ScanProfile -CellType $CellTypeName -ProfilePath $script:ScanProfileOk -CatalogPath $script:ScanCatalog -WarningAction SilentlyContinue).entries | ForEach-Object { Get-ProjectedEntry -Entry $_ -CellType $CellTypeName })
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType $CellTypeName -Stage scan -ProfilePath $script:ScanProfileOk -CatalogRoot $script:Catalog -WarningAction SilentlyContinue)
        for ($index = 0; $index -lt $rows.Count; $index++) {
            ((Get-ProjectedRow -Row $rows[$index]) | ConvertTo-Json -Compress) | Should -BeExactly ($expected[$index] | ConvertTo-Json -Compress)
        }
        ($rows | Where-Object { $_.source -ceq 'profile' } | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'defender-posture,defender-ti,sql-classification'
        ($rows | Where-Object { $_.id -ceq 'defender-ti' }).reason | Should -BeExactly 'disabled'
        ($rows | Where-Object { $_.id -ceq 'defender-posture' }).reason | Should -BeNullOrEmpty
    }

    It 'gives the members of a row in the order of the contract, ordered by id' {
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType forensic -Stage scan -CatalogRoot $script:Catalog)
        ($rows[0].PSObject.Properties.Name -join '|') | Should -BeExactly $script:RowMemberText
        ($rows | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'defender-posture,defender-ti,sql-classification'
        ($rows | Where-Object { $_.id -ceq 'sql-classification' }).class | Should -BeExactly 'classification'
    }

    It 'refuses what Resolve-ScanProfile refuses, with the same messages, as StageProfileInvalid' {
        $scanFailure = Get-Failure { Resolve-ScanProfile -CellType forensic -ProfilePath $script:ScanProfileBad -CatalogPath $script:ScanCatalog }
        $stageFailure = Get-Failure { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType forensic -Stage scan -ProfilePath $script:ScanProfileBad -CatalogRoot $script:Catalog }
        $scanFailure.FullyQualifiedErrorId | Should -BeExactly 'ScanProfileInvalid'
        $stageFailure.FullyQualifiedErrorId | Should -BeExactly 'StageProfileInvalid'
        @($stageFailure.TargetObject) | Should -Be @($scanFailure.TargetObject)
        @($stageFailure.TargetObject).Count | Should -BeGreaterThan 1
    }

    It 'refuses a catalog that Get-ScanCatalog refuses, as StageCatalogInvalid' {
        $root = New-CatalogCopy -Parent $TestDrive
        [System.IO.File]::WriteAllText((Join-Path $root 'scan-engines' 'defender-ti.json'), '{ broken', $script:Utf8)
        (Get-Failure { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType forensic -Stage scan -CatalogRoot $root }).FullyQualifiedErrorId | Should -BeExactly 'StageCatalogInvalid'
    }

    It 'passes the typo hints of the Scan resolver on as warnings' {
        $path = Join-Path $TestDrive 'scan-typo.json'
        [System.IO.File]::WriteAllText($path, '{"defender-tj":{"x":1}}', $script:Utf8)
        $null = Resolve-StageProfile -Manifest $script:EmptyManifest -CellType forensic -Stage scan -ProfilePath $path -CatalogRoot $script:Catalog -WarningVariable hint -WarningAction SilentlyContinue
        @($hint).Count | Should -Be 1
        "$($hint[0])" | Should -Match "did you mean 'defender-ti'"
    }

    It 'reads no member of the manifest for the scan stage: a scan entry in spec.modules changes nothing' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"defender-ti":{"enabled":false,"mode":"gate"}}}}'
        $plain = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType forensic -Stage scan -CatalogRoot $script:Catalog)
        $with = @(Resolve-StageProfile -Manifest $manifest -CellType forensic -Stage scan -CatalogRoot $script:Catalog)
        ($with | ConvertTo-Json -Depth 8 -Compress) | Should -BeExactly ($plain | ConvertTo-Json -Depth 8 -Compress)
    }

    It 'resolves the real catalog like Resolve-ScanProfile does' {
        $expected = @((Resolve-ScanProfile -CellType validation-twin).entries | ForEach-Object { $_.id })
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage scan -CatalogRoot $script:RealCatalog)
        ($rows | ForEach-Object { $_.id }) -join ',' | Should -BeExactly ($expected -join ',')
    }
}

Describe 'Resolve-StageProfile for the other stages' {
    It 'returns the default of each module for <CellTypeName>, ordered by id, with the reason and the class' -ForEach $script:CellTypeCase {
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType $CellTypeName -Stage restore -CatalogRoot $script:Catalog)
        ($rows | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'example-restore-planned,example-restore-preview,example-restore-provider'
        foreach ($row in $rows) {
            ($row.PSObject.Properties.Name -join '|') | Should -BeExactly $script:RowMemberText
            $row.stage | Should -BeExactly 'restore'
            $row.source | Should -BeExactly 'default'
            $row.class | Should -BeExactly 'restore-provider'
            $expectedReason = if (-not $row.enabled) { 'disabled' } elseif ($row.id -ceq 'example-restore-planned') { 'maturity-planned' } else { $null }
            $row.reason | Should -Be $expectedReason
        }
    }

    It 'takes the default of the CELL type from the descriptor' {
        $ephemeral = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType recovery-twin-ephemeral -Stage restore -CatalogRoot $script:Catalog)
        $provider = $ephemeral | Where-Object { $_.id -ceq 'example-restore-provider' }
        $provider.enabled | Should -BeTrue
        $provider.mode | Should -BeExactly 'gate'
        $provider.required | Should -BeTrue
        $provider.options.timeoutMinutes | Should -Be 120
        $analytics = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType analytics -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-provider' }
        $analytics.enabled | Should -BeFalse
        $analytics.reason | Should -BeExactly 'disabled'
    }

    It 'gives a disabled row precedence over the maturity reason, and an enabled planned row the maturity reason' {
        $enabled = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-planned' }
        $enabled.enabled | Should -BeTrue
        $enabled.reason | Should -BeExactly 'maturity-planned'
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-restore-planned":{"enabled":false}}}}'
        $off = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-planned' }
        $off.enabled | Should -BeFalse
        $off.reason | Should -BeExactly 'disabled'
    }

    It 'writes the options as an ordinal dictionary in key order, the descriptor defaults first overridden by the entry' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"options":{"retainCopies":2}}}}}'
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-provider' }
        $row.options | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        ($row.options.Keys -join ',') | Should -BeExactly 'retainCopies,timeoutMinutes'
        $row.options.retainCopies | Should -Be 2
        $row.options.timeoutMinutes | Should -Be 120
    }

    It 'takes an entry from the manifest over the default, and labels the row manifest' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"mode":"gate","required":true}}}}'
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-provider' }
        $row.source | Should -BeExactly 'manifest'
        $row.mode | Should -BeExactly 'gate'
        $row.required | Should -BeTrue
    }

    It 'lets the profile file replace the entry of the manifest as a whole, and labels the row profile' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"mode":"gate","required":true,"options":{"retainCopies":4}}}}}'
        $rows = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -ProfilePath (Join-Path $script:ProfileFixture 'bare-map.json') -CatalogRoot $script:Catalog)
        $row = $rows | Where-Object { $_.id -ceq 'example-restore-provider' }
        $row.source | Should -BeExactly 'profile'
        $row.mode | Should -BeExactly 'advisory' -Because 'the profile entry names no mode, and an entry never inherits from a lower layer'
        $row.required | Should -BeFalse
        $row.options.retainCopies | Should -Be 2
        @($rows | Where-Object { $_.source -ceq 'manifest' }).Count | Should -Be 0
    }

    It 'reads a profile file that holds spec.modules and spec.validation for the stage it is asked about' {
        $profileFile = Join-Path $script:ProfileFixture 'with-spec.json'
        $integrity = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage integrity -ProfilePath $profileFile -CatalogRoot $script:Catalog)
        $integrity | Should -HaveCount 1
        $integrity[0].source | Should -BeExactly 'profile'
        $integrity[0].required | Should -BeTrue
        $integrity[0].options.maxItems | Should -Be 500
        $integrity[0].options.packs | Should -Be @('files@1')
        $functional = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage functional -ProfilePath $profileFile -CatalogRoot $script:Catalog)
        $functional[0].enabled | Should -BeFalse
        $functional[0].reason | Should -BeExactly 'disabled'
        $restore = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage restore -ProfilePath $profileFile -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-provider' }
        $restore.mode | Should -BeExactly 'gate'
    }

    It 'reads spec.validation.integrity as a source of the stage integrity only, and keeps testPacks out of the rows' {
        $manifest = Read-Doc -Json '{"spec":{"validation":{"integrity":{"example-integrity-check":{"enabled":false},"testPacks":[{"id":"files"}]}}}}'
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage integrity -CatalogRoot $script:Catalog)[0]
        $row.source | Should -BeExactly 'manifest'
        $row.enabled | Should -BeFalse
        $broken = Read-Doc -Json '{"spec":{"validation":{"integrity":5}}}'
        @(Resolve-StageProfile -Manifest $broken -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog).Count | Should -Be 3
    }

    It 'skips an entry of a module of another stage that sits in spec.modules, and does not call it unknown' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-functional-test":{"enabled":false},"example-integrity-check":{"enabled":false,"mode":"advisory"}}}}'
        $rows = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog)
        ($rows | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'example-restore-planned,example-restore-preview,example-restore-provider'
        @($rows | Where-Object { $_.source -cne 'default' }).Count | Should -Be 0
    }

    It 'returns no row for a stage that has no module, and does not fail' {
        @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage score -CatalogRoot $script:Catalog).Count | Should -Be 0
    }

    It 'keeps enabled:false from changing the default mode and the required flag, as the Scan resolver does' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-restore-provider":{"enabled":false,"mode":"advisory","required":false,"options":{"retainCopies":1}}}}}'
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType recovery-twin-ephemeral -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-provider' }
        $row.enabled | Should -BeFalse
        $row.mode | Should -BeExactly 'gate'
        $row.required | Should -BeTrue
        $row.options.Keys -contains 'retainCopies' | Should -BeFalse
    }

    It 'refuses <Label> with StageProfileInvalid and the message' -ForEach $script:EntryRefusal {
        $manifest = Read-Doc -Json $Json
        $failure = Get-Failure { Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage $StageName -CatalogRoot $script:Catalog }
        $failure | Should -Not -BeNullOrEmpty -Because 'the manifest is invalid'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageProfileInvalid'
        @($failure.TargetObject | Where-Object { $_ -like $Message }) | Should -HaveCount 1 -Because (@($failure.TargetObject) -join ' | ')
        $failure.Exception.Message | Should -Be (@($failure.TargetObject) -join '; ')
    }

    It 'accepts timeoutMinutes of <Value> on a module whose schema is open' -ForEach $script:TimeoutValid {
        $manifest = Read-Doc -Json ('{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":' + [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture) + '}}}}}')
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-planned' }
        $row.options.timeoutMinutes | Should -Be $Value
    }

    It 'warns for a key within two edits of a module id and passes it through, and does not warn at three' -ForEach @(
        @{ Key = 'example-restore-provide'; Hint = 'example-restore-provider' }
        @{ Key = 'example-restore-provdier'; Hint = 'example-restore-provider' }
        @{ Key = 'example-restore-pxovidxx'; Hint = '' }
        @{ Key = 'mystery-key'; Hint = '' }
    ) {
        $manifest = Read-Doc -Json ('{"spec":{"modules":{"' + $Key + '":{"enabled":true}}}}')
        $rows = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog -WarningVariable warned -WarningAction SilentlyContinue)
        $rows.Count | Should -Be 3
        if ($Hint) {
            @($warned).Count | Should -Be 1
            "$($warned[0])" | Should -BeExactly "Module key '$Key' is not a stage module and passes through unchanged; did you mean '$Hint'?"
        }
        else { @($warned).Count | Should -Be 0 }
    }

    It 'refuses a manifest that is not an object, a profile file that is invalid and a missing profile file' {
        (Get-Failure { Resolve-StageProfile -Manifest 'text' -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog }).FullyQualifiedErrorId | Should -BeExactly 'StageProfileInvalid'
        $path = Join-Path $TestDrive 'broken-profile.json'
        [System.IO.File]::WriteAllText($path, '{ broken', $script:Utf8)
        $failure = Get-Failure { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage restore -ProfilePath $path -CatalogRoot $script:Catalog }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageProfileInvalid'
        $failure.TargetObject[0] | Should -BeLike "Stage profile 'broken-profile.json' is not valid JSON*"
        (Get-Failure { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage restore -ProfilePath (Join-Path $TestDrive 'nothing.json') -CatalogRoot $script:Catalog }).TargetObject[0] | Should -BeLike "Stage profile 'nothing.json' cannot be read*"
    }

    It 'refuses a stage or a CELL type that differs from a valid one only by an ignorable character' {
        { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage "restore$([char]0x00AD)" -CatalogRoot $script:Catalog } | Should -Throw
        { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType "forensic$([char]0x00AD)" -Stage restore -CatalogRoot $script:Catalog } | Should -Throw
    }

    It 'orders the rows and the messages by ordinal comparison, whatever the culture of the thread' {
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog)
            ($rows | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'example-restore-planned,example-restore-preview,example-restore-provider'
            $ids = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog | ForEach-Object { $_.id })
            ($ids -join ', ') | Should -BeExactly $script:AllIds
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    }

    It 'reads the default catalog, an absolute path built from the module folder, when no -CatalogRoot is given' {
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage scan)
        $rows.Count | Should -Be @((Resolve-ScanProfile -CellType validation-twin).entries).Count
    }
}

Describe 'an option that the option schema requires and no default supplies (resolver and checker alike)' {
    BeforeAll {
        # A catalog copy with one more integrity module: the example integrity check, under another id, with no default for maxItems, which its schema requires.
        $script:RequiredRoot = New-CatalogCopy -Parent $TestDrive
        $source = [System.IO.File]::ReadAllText((Join-Path $script:Catalog 'stage-modules' 'integrity' 'example-integrity-check.json'))
        $planted = $source.Replace('"id": "example-integrity-check"', '"id": "example-required-option"').Replace('"defaults": { "maxItems": 100, "timeoutMinutes": 30 }', '"defaults": { "timeoutMinutes": 30 }')
        if ($planted -ceq $source -or $planted.Contains('"maxItems": 100') -or -not $planted.Contains('"required": ["maxItems"]')) { throw 'The planted descriptor was not built as meant.' }
        [System.IO.File]::WriteAllText((Join-Path $script:RequiredRoot 'stage-modules' 'integrity' 'example-required-option.json'), $planted, $script:Utf8)
        $script:RequiredDescriptors = @(Get-StageModuleCatalog -CatalogRoot $script:RequiredRoot)
    }

    It 'has the planted descriptor in the catalog, requiring maxItems and not defaulting it' {
        $descriptor = @($script:RequiredDescriptors | Where-Object { $_.id -ceq 'example-required-option' })
        $descriptor | Should -HaveCount 1
        @($descriptor[0].options.schema.required) | Should -Be @('maxItems')
        $descriptor[0].options.defaults.PSObject.Properties.Name | Should -Not -Contain 'maxItems'
    }

    It 'refuses an entry that omits the option: StageProfileInvalid, and the message names the module and the option (PA9)' -ForEach @(
        @{ Label = 'an entry with no options'; Json = '{"spec":{"modules":{"example-required-option":{"enabled":true}}}}' }
        @{ Label = 'an entry with empty options'; Json = '{"spec":{"validation":{"integrity":{"example-required-option":{"enabled":true,"options":{}}}}}}' }
        @{ Label = 'an entry whose other option is set'; Json = '{"spec":{"modules":{"example-required-option":{"enabled":true,"options":{"timeoutMinutes":20}}}}}' }
    ) {
        $failure = Get-Failure { Resolve-StageProfile -Manifest (Read-Doc -Json $Json) -CellType validation-twin -Stage integrity -CatalogRoot $script:RequiredRoot }
        $failure | Should -Not -BeNullOrEmpty -Because $Label
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageProfileInvalid'
        @($failure.TargetObject) | Should -Be @("Module 'example-required-option': option 'maxItems' is required")
    }

    It 'accepts an entry that supplies the option, and keeps its value in the row (PA9)' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-required-option":{"enabled":true,"options":{"maxItems":50}}}}}'
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage integrity -CatalogRoot $script:RequiredRoot) | Where-Object { $_.id -ceq 'example-required-option' }
        $row.enabled | Should -BeTrue
        $row.source | Should -BeExactly 'manifest'
        $row.options.maxItems | Should -Be 50
    }

    It 'does not ask a disabled entry for the option, because a disabled entry ignores the rest' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-required-option":{"enabled":false}}}}'
        $row = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage integrity -CatalogRoot $script:RequiredRoot) | Where-Object { $_.id -ceq 'example-required-option' }
        $row.enabled | Should -BeFalse
        $row.reason | Should -BeExactly 'disabled'
    }

    It 'makes Test-StageProfile refuse the entry that omits the option, in the same words, and accept the one that supplies it (PA9)' {
        $omits = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-required-option":{"enabled":true}}}}') -Catalog $script:RequiredDescriptors
        $omits.Valid | Should -BeFalse
        @($omits.Errors) | Should -Be @("Module 'example-required-option': option 'maxItems' is required")
        $supplies = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-required-option":{"enabled":true,"options":{"maxItems":50}}}}}') -Catalog $script:RequiredDescriptors
        $supplies.Valid | Should -BeTrue
        $disabled = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-required-option":{"enabled":false}}}}') -Catalog $script:RequiredDescriptors
        $disabled.Valid | Should -BeTrue
    }
}

Describe 'the rows carry recommended and weight, read from the descriptor' {
    BeforeAll {
        $script:AllStages = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
        $script:DescriptorById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $script:Catalog)) { $script:DescriptorById[[string]$descriptor.id] = $descriptor }
        # A profile file for the scan stage: one module that the descriptor recommends is switched off, one that it does not recommend is switched on.
        $script:ScanToggle = Join-Path $TestDrive 'scan-toggle.json'
        [System.IO.File]::WriteAllText($script:ScanToggle, '{"defender-ti":{"enabled":false},"sql-classification":{"enabled":true},"defender-posture":{"enabled":true,"mode":"gate","required":true}}', $script:Utf8)
    }

    It 'gives every row of every stage the recommended and weight of its descriptor for <CellTypeName>' -ForEach $script:CellTypeCase {
        $seen = 0
        foreach ($stageName in $script:AllStages) {
            foreach ($row in @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType $CellTypeName -Stage $stageName -CatalogRoot $script:Catalog)) {
                $descriptor = $script:DescriptorById[[string]$row.id]
                $row.recommended | Should -BeOfType ([bool])
                $row.recommended | Should -Be ($descriptor.defaults.byCellType.$CellTypeName.enabled -eq $true) -Because "$($row.id) for $CellTypeName"
                $row.weight | Should -BeOfType ([double])
                $row.weight | Should -Be ([double]$descriptor.weight) -Because "$($row.id) for $CellTypeName"
                $seen++
            }
        }
        $seen | Should -Be 9 -Because 'the catalog of the fixture has nine modules, three of them in the stage scan'
    }

    It 'compares a catalog that has recommended and not recommended modules and the weights 0, 1 and 2, so that the comparison above can fail' {
        $rows = foreach ($cellType in @('validation-twin', 'recovery-twin-ephemeral', 'forensic', 'analytics')) {
            foreach ($stageName in $script:AllStages) { Resolve-StageProfile -Manifest $script:EmptyManifest -CellType $cellType -Stage $stageName -CatalogRoot $script:Catalog }
        }
        (@($rows | ForEach-Object { [string]$_.recommended } | Select-Object -Unique | Sort-Object) -join ',') | Should -BeExactly 'False,True'
        (@($rows | ForEach-Object { $_.weight } | Select-Object -Unique | Sort-Object) -join ',') | Should -BeExactly '0,1,2'
    }

    It 'keeps recommended when a profile file switches a scan module off or on, and gives the switched-off module the reason disabled' {
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage scan -ProfilePath $script:ScanToggle -CatalogRoot $script:Catalog)
        $off = $rows | Where-Object { $_.id -ceq 'defender-ti' }
        $off.enabled | Should -BeFalse
        $off.reason | Should -BeExactly 'disabled'
        $off.recommended | Should -BeTrue -Because 'the descriptor recommends it for this CELL type, and a profile file that switches it off does not change what the descriptor recommends'
        $off.weight | Should -Be 1
        $on = $rows | Where-Object { $_.id -ceq 'sql-classification' }
        $on.enabled | Should -BeTrue
        $on.source | Should -BeExactly 'profile'
        $on.recommended | Should -BeFalse -Because 'the descriptor does not recommend it, and a profile file that switches it on does not change that'
        $kept = $rows | Where-Object { $_.id -ceq 'defender-posture' }
        $kept.recommended | Should -BeTrue
        $kept.weight | Should -Be 2
        $kept.mode | Should -BeExactly 'gate'
    }

    It 'keeps recommended false for a module that the descriptor leaves off and the profile file leaves off too (analytics)' {
        $rows = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType analytics -Stage scan -ProfilePath $script:ScanToggle -CatalogRoot $script:Catalog)
        $off = $rows | Where-Object { $_.id -ceq 'defender-ti' }
        $off.enabled | Should -BeFalse
        $off.recommended | Should -BeFalse
    }

    It 'keeps recommended and weight when a manifest switches a stage module off, and when it switches on one that the descriptor does not recommend' {
        $manifest = Read-Doc -Json '{"spec":{"modules":{"example-integrity-check":{"enabled":false}}}}'
        $off = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage integrity -CatalogRoot $script:Catalog)[0]
        $off.enabled | Should -BeFalse
        $off.reason | Should -BeExactly 'disabled'
        $off.source | Should -BeExactly 'manifest'
        $off.recommended | Should -BeTrue
        $off.weight | Should -Be 2
        $on = @(Resolve-StageProfile -Manifest (Read-Doc -Json '{"spec":{"modules":{"example-integrity-check":{"enabled":true}}}}') -CellType forensic -Stage integrity -CatalogRoot $script:Catalog)[0]
        $on.enabled | Should -BeTrue
        $on.recommended | Should -BeFalse -Because 'the descriptor leaves the module off for a forensic CELL'
        $on.weight | Should -Be 2
    }

    It 'does not tie recommended to the maturity: a planned module that is on by default is recommended and has the reason maturity-planned' {
        $planned = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-planned' }
        $planned.enabled | Should -BeTrue
        $planned.reason | Should -BeExactly 'maturity-planned'
        $planned.recommended | Should -BeTrue
        $off = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType recovery-twin-ephemeral -Stage restore -CatalogRoot $script:Catalog) | Where-Object { $_.id -ceq 'example-restore-planned' }
        $off.enabled | Should -BeFalse
        $off.recommended | Should -BeFalse
    }

    It 'writes a weight of 0 as a number and not as a missing weight' {
        $posture = @(Resolve-StageProfile -Manifest $script:EmptyManifest -CellType validation-twin -Stage protect -CatalogRoot $script:Catalog)[0]
        $posture.id | Should -BeExactly 'example-protect-posture'
        $posture.weight | Should -BeOfType ([double])
        $posture.weight | Should -Be 0
    }

    It 'reads the weight of a descriptor that has <Label>: the row says <Expected>' -ForEach $script:WeightCase {
        $row = InModuleScope StageProfile -Parameters @{ Has = $Has; Value = $Value } -ScriptBlock {
            param($Has, $Value)
            $descriptor = [pscustomobject]@{
                id = 'weight-probe'; stage = 'protect'; class = 'protection-posture'; maturity = 'ga'
                defaults = [pscustomobject]@{ byCellType = [pscustomobject]@{ 'validation-twin' = [pscustomobject]@{ enabled = $true; mode = 'advisory'; required = $false } } }
            }
            if ($Has) { $descriptor | Add-Member -NotePropertyName weight -NotePropertyValue $Value }
            New-StageRow -Descriptor $descriptor -Enabled $true -Mode 'advisory' -Required $false -Options ([ordered]@{}) -Source 'default' -CellType 'validation-twin'
        }
        $row.weight | Should -BeOfType ([double])
        $row.weight | Should -Be $Expected
    }

    It 'reads the default of a descriptor that is <Label> as recommended: <Expected>' -ForEach $script:RecommendedCase {
        $row = InModuleScope StageProfile -Parameters @{ Shape = $Shape } -ScriptBlock {
            param($Shape)
            $entry = switch ($Shape) {
                'true' { [pscustomobject]@{ enabled = $true } }
                'false' { [pscustomobject]@{ enabled = $false } }
                'text' { [pscustomobject]@{ enabled = 'true' } }
                'number' { [pscustomobject]@{ enabled = 1 } }
                'null' { [pscustomobject]@{ enabled = $null } }
                default { [pscustomobject]@{ mode = 'advisory' } }
            }
            $byCellType = if ($Shape -ceq 'no-cell-type') { [pscustomobject]@{ forensic = $entry } } else { [pscustomobject]@{ 'validation-twin' = $entry } }
            $descriptor = [pscustomobject]@{ id = 'recommended-probe'; stage = 'protect'; class = 'protection-posture'; maturity = 'ga'; weight = 1 }
            if ($Shape -cne 'no-defaults') {
                $defaults = if ($Shape -ceq 'no-by-cell-type') { [pscustomobject]@{} } else { [pscustomobject]@{ byCellType = $byCellType } }
                $descriptor | Add-Member -NotePropertyName defaults -NotePropertyValue $defaults
            }
            New-StageRow -Descriptor $descriptor -Enabled $true -Mode 'advisory' -Required $false -Options ([ordered]@{}) -Source 'default' -CellType 'validation-twin'
        }
        $row.recommended | Should -BeOfType ([bool])
        $row.recommended | Should -Be $Expected
    }
}

Describe 'Test-StageProfile' {
    BeforeAll {
        $script:Descriptors = @(Get-StageModuleCatalog -CatalogRoot $script:Catalog)
    }

    It 'returns Valid, Errors and Warnings, and Valid for a document with no entry' {
        $check = Test-StageProfile -Document $script:EmptyManifest -Catalog $script:Descriptors
        ($check.PSObject.Properties.Name -join ',') | Should -BeExactly 'Valid,Errors,Warnings'
        $check.Valid | Should -BeTrue
        @($check.Errors).Count | Should -Be 0
    }

    It 'rejects an unknown module with the message that names the known ones' {
        $check = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"mystery-module":{"enabled":true,"mode":"gate"}}}}') -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        @($check.Errors) | Should -Be @("Unknown stage module 'mystery-module'. Known: $($script:AllIds)")
    }

    It 'rejects required:true on a preview module, and not on a ga module' {
        $preview = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-restore-preview":{"enabled":true,"mode":"gate","required":true}}}}') -Catalog $script:Descriptors
        $preview.Valid | Should -BeFalse
        @($preview.Errors) | Should -Be @("Module 'example-restore-preview': a preview module cannot be required")
        (Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"mode":"gate","required":true}}}}') -Catalog $script:Descriptors).Valid | Should -BeTrue
    }

    It 'warns, and does not fail, for a key within two edits of a known id' -ForEach @(
        @{ Key = 'example-restore-provide'; Hint = 'example-restore-provider' }
        @{ Key = 'example-restore-provdier'; Hint = 'example-restore-provider' }
        @{ Key = 'defender-tj'; Hint = 'defender-ti' }
    ) {
        $check = Test-StageProfile -Document (Read-Doc -Json ('{"spec":{"modules":{"' + $Key + '":{"enabled":true}}}}')) -Catalog $script:Descriptors
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -Be @("Module key '$Key' is not a stage module and passes through unchanged; did you mean '$Hint'?")
    }

    It 'does not warn for a key that is three edits away, one that is far from every id, or a testPacks list' -ForEach @(
        @{ Key = 'example-restore-pxovidxx'; Value = '{"enabled":true}' }
        @{ Key = 'something-else-entirely'; Value = '{"enabled":true}' }
        @{ Key = 'testPacks'; Value = '[{"id":"files"}]' }
    ) {
        $check = Test-StageProfile -Document (Read-Doc -Json ('{"spec":{"validation":{"integrity":{"' + $Key + '":' + $Value + '}}}}')) -Catalog $script:Descriptors
        $check.Valid | Should -BeTrue
        @($check.Warnings).Count | Should -Be 0
    }

    It 'accepts timeoutMinutes of <Value> and rejects 0, 1441, 1.5, text and a boolean' -ForEach $script:TimeoutValid {
        $good = Test-StageProfile -Document (Read-Doc -Json ('{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":' + [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture) + '}}}}}')) -Catalog $script:Descriptors
        $good.Valid | Should -BeTrue
        foreach ($bad in '0', '1441', '1.5', '"30"', 'true', 'null') {
            $check = Test-StageProfile -Document (Read-Doc -Json ('{"spec":{"modules":{"example-restore-planned":{"enabled":true,"options":{"timeoutMinutes":' + $bad + '}}}}}')) -Catalog $script:Descriptors
            $check.Valid | Should -BeFalse -Because "timeoutMinutes $bad"
            @($check.Errors) | Should -Contain "Module 'example-restore-planned': timeoutMinutes must be a whole number from 1 to 1440"
        }
    }

    It 'applies the entry rules to every stage, with the same messages as the resolver: <Label>' -ForEach ($script:EntryRefusal | Where-Object { $_.Label -notlike 'a module of another stage*' }) {
        $check = Test-StageProfile -Document (Read-Doc -Json $Json) -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -like $Message }) | Should -HaveCount 1 -Because (@($check.Errors) -join ' | ')
    }

    It 'refuses a module of another stage in spec.validation, and one id in two places, whatever the stage' {
        $check = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-integrity-check":{"enabled":true}},"validation":{"integrity":{"example-integrity-check":{"enabled":true},"example-functional-test":{"enabled":true}}}}}') -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        @($check.Errors) | Should -Contain "Module 'example-integrity-check' is set in two places: spec.modules and spec.validation.integrity"
        @($check.Errors) | Should -Contain "Module 'example-functional-test' belongs to the stage 'functional', not to 'integrity'"
    }

    It 'applies the advisory-only rule of the class of a scan module and accepts a bare module map' {
        $bare = Read-Doc -Json '{"sql-classification":{"enabled":true,"mode":"gate","required":true},"defender-ti":{"enabled":false}}'
        $check = Test-StageProfile -Document $bare -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        @($check.Errors) | Should -Be @("Module 'sql-classification': class classification is advisory only: mode 'gate' is not allowed", "Module 'sql-classification': class classification is advisory only: required:true is not allowed")
    }

    It 'returns Valid false, and never throws, for a document that is no object' -ForEach @(
        @{ Value = 'text' }
        @{ Value = 5 }
        @{ Value = @(1, 2) }
    ) {
        $check = Test-StageProfile -Document $Value -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        @($check.Errors).Count | Should -Be 1
    }

    It 'lists the problems in a fixed order, so that two runs give the same messages' {
        $json = '{"spec":{"modules":{"zzz-unknown":{"enabled":true,"mode":"gate"},"example-restore-provider":5,"aaa-unknown":{"enabled":true,"mode":"gate"}}}}'
        $first = @((Test-StageProfile -Document (Read-Doc -Json $json) -Catalog $script:Descriptors).Errors)
        $second = @((Test-StageProfile -Document (Read-Doc -Json $json) -Catalog $script:Descriptors).Errors)
        $second | Should -Be $first
        $first.Count | Should -Be 3
        $first[0] | Should -BeLike "Unknown stage module 'aaa-unknown'*"
        $first[1] | Should -BeLike "Unknown stage module 'zzz-unknown'*"
        $first[2] | Should -BeExactly "Module 'example-restore-provider': entry must be an object"
    }

    It 'lists the errors of the entries in id order (ordinal) even when the document lists the modules in another order (PL2)' {
        # example-restore-provider sits in spec.modules and is read first; example-integrity-check sits in spec.validation.integrity and is read after it,
        # and the id order is the reverse. One error each, so only the order of the two can tell a sort by id from the order of the document.
        $json = '{"spec":{"modules":{"example-restore-provider":{"enabled":"yes"}},"validation":{"integrity":{"example-integrity-check":{"enabled":"no"}}}}}'
        $check = Test-StageProfile -Document (Read-Doc -Json $json) -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        @($check.Errors) | Should -Be @("Module 'example-integrity-check': enabled must be true or false", "Module 'example-restore-provider': enabled must be true or false")
    }

    It 'does not echo a value of the document in a message' {
        $check = Test-StageProfile -Document (Read-Doc -Json '{"spec":{"modules":{"example-restore-provider":{"enabled":true,"options":{"retainCopies":"planted-value-q9x"}},"example-restore-preview":{"enabled":true,"mode":"planted-value-q9x"}}}}') -Catalog $script:Descriptors
        $check.Valid | Should -BeFalse
        (@($check.Errors) -join "`n") | Should -Not -Match 'q9x'
    }
}

Describe 'the module surface that this file relies on' {
    It 'exports exactly the four functions of the pinned surface' {
        $fixture = [System.IO.File]::ReadAllText($script:SurfacePath) | ConvertFrom-Json -AsHashtable
        $exports = @($fixture.exports['StageProfile.psm1'])
        $exports.Count | Should -Be 4
        (@((Get-Module StageProfile).ExportedFunctions.Keys) | Sort-Object -CaseSensitive) | Should -Be (@($exports) | Sort-Object -CaseSensitive)
    }
}
