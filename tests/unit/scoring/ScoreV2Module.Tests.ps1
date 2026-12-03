#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The module score-v2: the result that it returns and the file that it writes.

.DESCRIPTION
    The module takes the six values of Context.Extension (StageResults, Measured, Targets, Recommended, Weights and Gates) and Context.ArtifactsDir, calls the real Get-ScoreV2 once, writes
    score-v2-result.json inside ArtifactsDir (a temporary file of the same folder, moved into place, after the schema accepted the text) and returns one stage-module result for the stage score with
    coverage complete, no finding, no measurement and the name of the file as its evidence. Here: the shape of the result, the bytes of the file, that the file is the engine's own result, that each of
    the six values reaches the engine and that identical inputs give identical bytes. The refusals and the failures are in ScoreV2Module.Errors.Tests.ps1, the surface of the script and its
    descriptor in ScoreV2Module.Descriptors.Tests.ps1. The engine is not mocked here.
#>

BeforeDiscovery {
    $script:ValueCase = @(
        @{ Name = 'StageResults'; Effect = 'securityHealth 0.8 for a medium finding of malware-scan' }
        @{ Name = 'Weights'; Effect = 'securityHealth 0.7 for the weight 3 of malware-scan, which has a medium finding' }
        @{ Name = 'Recommended'; Effect = 'the reason recommended-not-run:x' }
        @{ Name = 'Gates'; Effect = 'the reason stage-gate-failed:protect and overallResult fail' }
        @{ Name = 'Targets'; Effect = 'the reason target-unknown:drill:rto:not-measured and overallResult partial' }
        @{ Name = 'Measured'; Effect = 'the reason target-missed:drill:rto and overallResult fail' }
    )
    $script:ShapeCase = @(
        @{ Shape = 'what ConvertFrom-Json gives' }
        @{ Shape = 'dictionaries' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Stage6ScoreV2TestSupport.ps1')
    $script:Import = Import-Stage6ModuleLibrary
    $script:ModuleId = 'score-v2'
    $script:FileName = 'score-v2-result.json'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path (Get-Stage6RepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'score-v2-result.schema.json'))

    function New-ScoreFolder {
        # An artifacts folder that exists and is empty.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the test: it makes a folder under TestDrive and nothing else')]
        param([string]$Name = 'art')

        $folder = Join-Path $TestDrive ("$Name-" + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $folder
    }
    function Get-ScoreModuleAnswer {
        # The one result of the module for a context built by New-StageContext with the six values (valid and made up unless -Override changes them) and the folder.
        param([Parameter(Mandatory)][string]$Folder, [hashtable]$Override = @{}, [hashtable]$Extra = @{}, [hashtable]$Option = @{}, [AllowEmptyCollection()][object[]]$ComparisonRow = @())

        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension -ComparisonRow $ComparisonRow -Override $Override) -ArtifactsDir $Folder
        $found = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context -Option $Option -Extra $Extra)
        $found | Should -HaveCount 1
        $found[0]
    }
    function Get-ScoreFile {
        # The file of the module in a folder: its bytes and its text.
        param([Parameter(Mandatory)][string]$Folder)

        $path = Join-Path $Folder $script:FileName
        [pscustomobject]@{ Path = $path; Bytes = [System.IO.File]::ReadAllBytes($path); Text = [System.IO.File]::ReadAllText($path, [System.Text.UTF8Encoding]::new($false, $true)) }
    }
    function Get-ScoreValueOverride {
        # The override of the extension that makes the value of the given name matter to the engine (see the table of the test that uses it).
        param([Parameter(Mandatory)][string]$Name)

        $medium = Get-Stage6ModuleStageResult -Severity @('medium')
        $target = [object[]]@(@{ workload = 'drill'; rto = '10m' })
        switch ($Name) {
            'StageResults' { @{ StageResults = $medium } }
            'Weights' { @{ StageResults = $medium; Weights = @{ 'malware-scan' = 3 } } }
            'Recommended' { @{ Recommended = [object[]]@(@{ stage = 'scan'; module = 'x'; weight = 1 }) } }
            'Gates' { @{ Gates = [object[]]@('protect') } }
            'Targets' { @{ Targets = $target } }
            'Measured' { @{ Targets = $target; Measured = (New-Stage6MeasuredObject -Row @(New-Stage6ComparisonRow -Verdict missed -ValueSeconds 1200 -TargetSeconds 600)) } }
        }
    }
}

AfterAll {
    Remove-Stage6ModuleLibrary -State $script:Import
}

Describe 'score-v2: the result of the module' {

    It 'is one native stage-module result of the stage score for the module, complete over one result, with no finding, no measurement and the file name as its one evidence pointer, valid with no registry warning' {
        $folder = New-ScoreFolder
        $result = Get-ScoreModuleAnswer -Folder $folder
        $result.schemaVersion | Should -BeExactly '2.0'
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'score-v2'
        $result.module.version | Should -BeExactly '1.0.0'
        $result.module.class | Should -BeExactly 'score-engine'
        $result.module.maturity | Should -BeExactly 'ga'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'result'
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.skipped | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.scope.failed | Should -Be 0
        @($result.findings) | Should -HaveCount 0
        @($result.measurements) | Should -HaveCount 0
        @($result.evidence.PSObject.Properties.Name) | Should -Be @('artifactPath')
        $result.evidence.artifactPath | Should -BeExactly 'score-v2-result.json'
        foreach ($name in @('cost', 'scores')) { @($result.PSObject.Properties.Name) | Should -Not -Contain $name }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
    }

    It 'writes score-v2-result.json inside the artifacts folder and nothing else there, no temporary file included' {
        $folder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $folder
        @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { $_.Name }) | Should -Be @('score-v2-result.json')
    }

    It 'writes the file as UTF-8 with no byte order mark, line feeds only and one line feed at the end, and it is JSON' {
        $folder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $folder
        $file = Get-ScoreFile -Folder $folder
        $bytes = $file.Bytes
        $bytes.Length | Should -BeGreaterThan 100
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        ($bytes -contains 13) | Should -BeFalse -Because 'a carriage return would make the bytes depend on the platform'
        $bytes[$bytes.Length - 1] | Should -Be 10
        $bytes[$bytes.Length - 2] | Should -Not -Be 10
        $file.Text.StartsWith('{', [System.StringComparison]::Ordinal) | Should -BeTrue
        { ConvertFrom-Json -InputObject $file.Text } | Should -Not -Throw
    }

    It 'writes a file that satisfies score-v2-result.schema.json, which refuses an empty object, and that holds no scores member' {
        Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
        $folder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $folder
        $file = Get-ScoreFile -Folder $folder
        Test-Json -Json $file.Text -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeTrue
        $file.Text | Should -Not -Match '"scores"'
    }

    It 'writes the result that Get-ScoreV2 gives for the same six values, member for member' {
        $override = Get-ScoreValueOverride -Name 'Measured'
        $override['Recommended'] = [object[]]@(@{ stage = 'scan'; module = 'x'; weight = 1 })
        $override['Gates'] = [object[]]@('protect')
        $folder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $folder -Override $override
        $extension = Get-Stage6ModuleExtension -Override $override
        $direct = Get-ScoreV2 -StageResults $extension['StageResults'] -Measurements $extension['Measured'] -Targets $extension['Targets'] -Recommended $extension['Recommended'] -Weights $extension['Weights'] -Gates $extension['Gates']
        $written = ConvertFrom-Json -InputObject (Get-ScoreFile -Folder $folder).Text
        (ConvertTo-Json -InputObject $written -Depth 30 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $direct -Depth 30)) -Depth 30 -Compress)
        $written.overallResult | Should -BeExactly 'fail'
    }

    It 'writes overall 100, the grade Excellent and overallResult pass for seven complete modules with no finding, no target and nothing recommended' {
        $folder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $folder
        $written = ConvertFrom-Json -InputObject (Get-ScoreFile -Folder $folder).Text
        $written.scoreVersion | Should -BeExactly '2.0'
        $written.overall | Should -Be 100
        $written.grade | Should -BeExactly 'Excellent'
        $written.pass | Should -BeTrue
        $written.overallResult | Should -BeExactly 'pass'
        @($written.dimensions | ForEach-Object { $_.name }) | Should -Be @('dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth')
    }

    It 'hands <Name> to the engine: the file differs from the one of the plain input and shows <Effect>' -ForEach $script:ValueCase {
        $plainFolder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $plainFolder
        $folder = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $folder -Override (Get-ScoreValueOverride -Name $Name)
        $plain = Get-ScoreFile -Folder $plainFolder
        $file = Get-ScoreFile -Folder $folder
        $file.Text | Should -Not -BeExactly $plain.Text
        $written = ConvertFrom-Json -InputObject $file.Text
        switch ($Name) {
            'StageResults' { $written.securityHealth | Should -Be 0.8 }
            'Weights' { $written.securityHealth | Should -Be 0.7 }
            'Recommended' { @($written.reasons) | Should -Contain 'recommended-not-run:x' }
            'Gates' {
                @($written.reasons) | Should -Contain 'stage-gate-failed:protect'
                $written.overallResult | Should -BeExactly 'fail'
            }
            'Targets' {
                @($written.reasons) | Should -Contain 'target-unknown:drill:rto:not-measured'
                $written.overallResult | Should -BeExactly 'partial'
            }
            'Measured' {
                @($written.reasons) | Should -Contain 'target-missed:drill:rto'
                $written.overallResult | Should -BeExactly 'fail'
            }
        }
    }

    It 'gives the same bytes for the same input, in another folder, a second time in the same folder, and with -WhatIf, which is not looked at' {
        $override = Get-ScoreValueOverride -Name 'Measured'
        $first = New-ScoreFolder
        $second = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $first -Override $override
        $null = Get-ScoreModuleAnswer -Folder $second -Override $override
        $null = Get-ScoreModuleAnswer -Folder $first -Override $override
        $whatIf = New-ScoreFolder
        $answer = Get-ScoreModuleAnswer -Folder $whatIf -Override $override -Extra @{ WhatIf = $true }
        $answer.coverage.state | Should -BeExactly 'complete'
        $one = (Get-ScoreFile -Folder $first).Bytes
        $one.Length | Should -BeGreaterThan 100
        (Get-ScoreFile -Folder $second).Bytes | Should -Be $one
        (Get-ScoreFile -Folder $whatIf).Bytes | Should -Be $one
    }

    It 'replaces a file of the same name that is there, and leaves the other files of the folder alone' {
        $folder = New-ScoreFolder
        [System.IO.File]::WriteAllText((Join-Path $folder $script:FileName), 'an earlier text that is no JSON')
        [System.IO.File]::WriteAllText((Join-Path $folder 'stage-5-result.json'), '{"keep":"me"}')
        $null = Get-ScoreModuleAnswer -Folder $folder
        (Get-ScoreFile -Folder $folder).Text | Should -Not -BeLike '*an earlier text*'
        { ConvertFrom-Json -InputObject (Get-ScoreFile -Folder $folder).Text } | Should -Not -Throw
        [System.IO.File]::ReadAllText((Join-Path $folder 'stage-5-result.json')) | Should -BeExactly '{"keep":"me"}'
        @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('score-v2-result.json', 'stage-5-result.json')
    }

    It 'writes inside the artifacts folder only: no file or folder of the parent folder changes but the one new file, whatever the form of the path' {
        $folder = New-ScoreFolder
        [void](New-Item -ItemType Directory -Path (Join-Path $folder 'sub') -Force)
        $parent = Split-Path -Parent $folder
        $before = Get-Stage6FileState -Folder $parent
        $dotted = Join-Path (Join-Path $folder 'sub') '..'
        $beforeSub = Get-Stage6FileState -Folder (Join-Path $folder 'sub')
        $null = Get-ScoreModuleAnswer -Folder $dotted
        $after = Get-Stage6FileState -Folder $parent
        $added = @($after | Where-Object { $_ -notin $before })
        $added | Should -HaveCount 1
        $added[0] | Should -BeLike ('F ' + [System.IO.Path]::DirectorySeparatorChar + (Split-Path -Leaf $folder) + [System.IO.Path]::DirectorySeparatorChar + 'score-v2-result.json *')
        @($before | Where-Object { $_ -notin $after }) | Should -HaveCount 0
        Get-Stage6FileState -Folder (Join-Path $folder 'sub') | Should -Be $beforeSub
    }

    It 'takes the six values in the shape that <Shape> gives, and writes the same bytes as for objects' -ForEach $script:ShapeCase {
        $override = Get-ScoreValueOverride -Name 'Measured'
        $override['Gates'] = [object[]]@('protect')
        $override['Weights'] = @{ 'malware-scan' = 3 }
        $reference = New-ScoreFolder
        $null = Get-ScoreModuleAnswer -Folder $reference -Override $override
        $extension = Get-Stage6ModuleExtension -Override $override
        $text = ConvertTo-Json -InputObject $extension -Depth 30 -Compress
        $shaped = @{}
        $asTable = $Shape -ceq 'dictionaries'
        $parsed = ConvertFrom-Json -InputObject $text -AsHashtable:$asTable -Depth 30
        foreach ($name in @('StageResults', 'Measured', 'Targets', 'Recommended', 'Weights', 'Gates')) {
            if ($asTable) { $shaped[$name] = $parsed[$name] } else { $shaped[$name] = $parsed.$name }
        }
        $folder = New-ScoreFolder
        $answer = Get-ScoreModuleAnswer -Folder $folder -Override $shaped
        $answer.coverage.state | Should -BeExactly 'complete'
        (Get-ScoreFile -Folder $folder).Bytes | Should -Be (Get-ScoreFile -Folder $reference).Bytes
    }

    It 'says nothing and writes nothing for -Preflight' {
        $folder = New-ScoreFolder
        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension) -ArtifactsDir $folder
        @(Invoke-Stage6Module -Id $script:ModuleId -Context $context -Extra @{ Preflight = $true }) | Should -HaveCount 0
        @(Get-ChildItem -LiteralPath $folder -Force) | Should -HaveCount 0
    }
}
