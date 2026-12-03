#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The module score-v2: what it refuses, how it fails and what it leaves alone.

.DESCRIPTION
    A value of Context.Extension that is absent, null or of the wrong kind, and an ArtifactsDir that is no existing folder of a full path, are unavailable(input-format) and nothing is written or
    created; an option is unavailable(customer-config); an error of the engine, a result that the schema refuses and a file that cannot be moved into place are unavailable(engine-error), and
    the only text of an error that reaches the result is the typed name InvalidScoreInput. The module never throws, never creates the artifacts folder, never leaves a temporary file and never
    changes the file that is there when it fails. The result and the file of a good run are in ScoreV2Module.Tests.ps1.
#>

BeforeDiscovery {
    $script:BadValueCase = @(
        @{ Name = 'StageResults'; Case = 'null'; Value = $null }
        @{ Name = 'StageResults'; Case = 'an object, which is no list'; Value = @{ a = 1 } }
        @{ Name = 'StageResults'; Case = 'a text'; Value = 'results' }
        @{ Name = 'StageResults'; Case = 'a number'; Value = 5 }
        @{ Name = 'Measured'; Case = 'null'; Value = $null }
        @{ Name = 'Measured'; Case = 'a list'; Value = @(1) }
        @{ Name = 'Measured'; Case = 'a text'; Value = 'measured' }
        @{ Name = 'Measured'; Case = 'a number'; Value = 5 }
        @{ Name = 'Targets'; Case = 'null'; Value = $null }
        @{ Name = 'Targets'; Case = 'an object, which is no list'; Value = @{ a = 1 } }
        @{ Name = 'Targets'; Case = 'a text'; Value = 'targets' }
        @{ Name = 'Recommended'; Case = 'null'; Value = $null }
        @{ Name = 'Recommended'; Case = 'an object, which is no list'; Value = @{ a = 1 } }
        @{ Name = 'Recommended'; Case = 'a text'; Value = 'recommended' }
        @{ Name = 'Weights'; Case = 'null'; Value = $null }
        @{ Name = 'Weights'; Case = 'a list'; Value = @(1) }
        @{ Name = 'Weights'; Case = 'a text'; Value = 'weights' }
        @{ Name = 'Weights'; Case = 'a number'; Value = 5 }
        @{ Name = 'Gates'; Case = 'null'; Value = $null }
        @{ Name = 'Gates'; Case = 'an object, which is no list'; Value = @{ a = 1 } }
        @{ Name = 'Gates'; Case = 'a text'; Value = 'protect' }
        @{ Name = 'Gates'; Case = 'a number'; Value = 5 }
    )
    $script:ValueName = @(
        @{ Name = 'StageResults' }
        @{ Name = 'Measured' }
        @{ Name = 'Targets' }
        @{ Name = 'Recommended' }
        @{ Name = 'Weights' }
        @{ Name = 'Gates' }
    )
    $script:BadFolderCase = @(
        @{ Case = 'an ArtifactsDir that is absent'; Kind = 'absent' }
        @{ Case = 'an ArtifactsDir that is null'; Kind = 'null' }
        @{ Case = 'an ArtifactsDir that is an empty text'; Kind = 'empty' }
        @{ Case = 'an ArtifactsDir that is a number'; Kind = 'number' }
        @{ Case = 'an ArtifactsDir that is a relative path'; Kind = 'relative' }
        @{ Case = 'an ArtifactsDir that is a full path of a folder that does not exist'; Kind = 'missing' }
        @{ Case = 'an ArtifactsDir that is the path of a file'; Kind = 'file' }
    )
    $script:UntypedCase = @(
        @{ Case = 'a plain text'; Kind = 'text' }
        @{ Case = 'an error with another id'; Kind = 'other-id' }
        @{ Case = 'an error whose id is the typed name in lower case'; Kind = 'lower' }
        @{ Case = 'an error whose id is the typed name with a space after it'; Kind = 'space' }
        @{ Case = 'an error whose id is the typed name and more'; Kind = 'longer' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Stage6ScoreV2TestSupport.ps1')
    $script:Import = Import-Stage6ModuleLibrary
    $script:ModuleId = 'score-v2'
    $script:FileName = 'score-v2-result.json'
    $script:Canary = 'canary-secret-text-4f1c'

    function New-ScoreFolder {
        # An artifacts folder that exists and is empty.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the test: it makes a folder under TestDrive and nothing else')]
        param([string]$Name = 'art')

        $folder = Join-Path $TestDrive ("$Name-" + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $folder
    }
    function Get-ScoreModuleAnswer {
        # The one result of the module for a context that carries the six values (valid and made up unless -Override changes them), the folder and a given context member list.
        param([Parameter(Mandatory)][string]$Folder, [hashtable]$Override = @{}, [hashtable]$Extra = @{}, [hashtable]$Option = @{})

        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension -Override $Override) -ArtifactsDir $Folder
        $found = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context -Option $Option -Extra $Extra)
        $found | Should -HaveCount 1
        $found[0]
    }
    function Get-ScoreHandContext {
        # A context made by hand (a test of what the module does with a context that New-StageContext would never build): the extension as a custom object of the given values, the folder as it is.
        param([AllowNull()][object]$Extension, [AllowNull()][object]$ArtifactsDir, [switch]$NoArtifactsDir, [switch]$NoExtension)

        $members = [ordered]@{}
        if (-not $NoExtension) { $members['Extension'] = $Extension }
        if (-not $NoArtifactsDir) { $members['ArtifactsDir'] = $ArtifactsDir }
        [pscustomobject]$members
    }
    function Assert-ScoreRefused {
        # The common claims of a refusal: one valid result, unavailable with the reason, no finding unless told, nothing in the folder and one registry warning exactly when the reason is input-format.
        param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Reason, [string]$Folder = '')

        $Result.coverage.state | Should -BeExactly 'unavailable'
        $Result.coverage.reason | Should -BeExactly $Reason
        $check = Test-StageModuleResult -Result $Result
        $check.Valid | Should -BeTrue
        if ($Reason -ceq 'input-format') {
            @($check.Warnings) | Should -HaveCount 1
            $check.Warnings[0] | Should -BeExactly "coverage/reason: the unavailable reason 'input-format' is not in the canonical registry"
        }
        else { @($check.Warnings) | Should -HaveCount 0 }
        if ($Folder.Length -gt 0 -and (Test-Path -LiteralPath $Folder -PathType Container)) { @(Get-ChildItem -LiteralPath $Folder -Force) | Should -HaveCount 0 }
    }
}

AfterAll {
    Remove-Stage6ModuleLibrary -State $script:Import
}

Describe 'score-v2: the values of the extension and the artifacts folder' {

    It 'answers unavailable(input-format) when <Name> is <Case>, writes nothing and does not throw' -ForEach $script:BadValueCase {
        $folder = New-ScoreFolder
        $context = New-Stage6ModuleContext -Extension (Get-Stage6ModuleExtension -Override @{ $Name = $Value }) -ArtifactsDir $folder
        { $script:Answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context) } | Should -Not -Throw
        $script:Answer | Should -HaveCount 1
        Assert-ScoreRefused -Result $script:Answer[0] -Reason 'input-format' -Folder $folder
        @($script:Answer[0].findings) | Should -HaveCount 0
    }

    It 'answers unavailable(input-format) when the extension has no <Name> member at all, and writes nothing' -ForEach $script:ValueName {
        $folder = New-ScoreFolder
        $extension = [ordered]@{}
        foreach ($entry in (Get-Stage6ModuleExtension).GetEnumerator()) { if ($entry.Key -cne $Name) { $extension[$entry.Key] = $entry.Value } }
        $answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context (Get-ScoreHandContext -Extension ([pscustomobject]$extension) -ArtifactsDir $folder))
        $answer | Should -HaveCount 1
        Assert-ScoreRefused -Result $answer[0] -Reason 'input-format' -Folder $folder
    }

    It 'answers unavailable(input-format) for the context of the pool call, whose six values are null, and for an extension that is no object' {
        $folder = New-ScoreFolder
        $pool = New-Stage6ModuleContext -ArtifactsDir $folder
        $answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context $pool)
        $answer | Should -HaveCount 1
        Assert-ScoreRefused -Result $answer[0] -Reason 'input-format' -Folder $folder
        foreach ($context in @((Get-ScoreHandContext -NoExtension -ArtifactsDir $folder), (Get-ScoreHandContext -Extension $null -ArtifactsDir $folder), (Get-ScoreHandContext -Extension 'extension' -ArtifactsDir $folder))) {
            $one = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context)
            $one | Should -HaveCount 1
            Assert-ScoreRefused -Result $one[0] -Reason 'input-format' -Folder $folder
        }
    }

    It 'answers unavailable(input-format) for <Case>, and creates nothing' -ForEach $script:BadFolderCase {
        $parent = New-ScoreFolder
        $extension = [pscustomobject](Get-Stage6ModuleExtension)
        $missing = Join-Path $parent 'not-there'
        $file = Join-Path $parent 'a-file.json'
        [System.IO.File]::WriteAllText($file, '{}')
        $context = switch ($Kind) {
            'absent' { Get-ScoreHandContext -Extension $extension -NoArtifactsDir }
            'null' { Get-ScoreHandContext -Extension $extension -ArtifactsDir $null }
            'empty' { Get-ScoreHandContext -Extension $extension -ArtifactsDir '' }
            'number' { Get-ScoreHandContext -Extension $extension -ArtifactsDir 5 }
            'relative' { Get-ScoreHandContext -Extension $extension -ArtifactsDir (Join-Path 'relative' 'art') }
            'missing' { Get-ScoreHandContext -Extension $extension -ArtifactsDir $missing }
            'file' { Get-ScoreHandContext -Extension $extension -ArtifactsDir $file }
        }
        $before = Get-Stage6FileState -Folder $parent
        $answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context)
        $answer | Should -HaveCount 1
        Assert-ScoreRefused -Result $answer[0] -Reason 'input-format'
        @($answer[0].findings) | Should -HaveCount 0
        Test-Path -LiteralPath $missing | Should -BeFalse
        Get-Stage6FileState -Folder $parent | Should -Be $before
        Test-Path -LiteralPath (Join-Path 'relative' $script:FileName) | Should -BeFalse
    }

    It 'answers unavailable(customer-config) for any option, before it looks at the values: the engine would refuse these, and nothing is written' {
        $folder = New-ScoreFolder
        $answer = Get-ScoreModuleAnswer -Folder $folder -Option @{ anything = 1 } -Override @{ StageResults = [object[]]@(5) }
        Assert-ScoreRefused -Result $answer -Reason 'customer-config' -Folder $folder
        @($answer.findings) | Should -HaveCount 0
    }
}

Describe 'score-v2: the failures of the engine, of the schema and of the file' {

    BeforeEach {
        $script:Folder = New-ScoreFolder
        $script:Earlier = Join-Path $script:Folder $script:FileName
        [System.IO.File]::WriteAllText($script:Earlier, 'an earlier file of a run that went well')
    }

    It 'answers unavailable(engine-error) with one info finding of category configuration that names InvalidScoreInput, when the engine refuses its input, and leaves the earlier file as it was' {
        $answer = Get-ScoreModuleAnswer -Folder $script:Folder -Override @{ StageResults = [object[]]@(5) }
        $answer.coverage.state | Should -BeExactly 'unavailable'
        $answer.coverage.reason | Should -BeExactly 'engine-error'
        @($answer.findings) | Should -HaveCount 1
        $answer.findings[0].id | Should -BeExactly 'score-v2-engine-error'
        $answer.findings[0].severity | Should -BeExactly 'info'
        $answer.findings[0].category | Should -BeExactly 'configuration'
        $answer.findings[0].title | Should -BeExactly 'The ScoreV2 engine refused its input: InvalidScoreInput'
        (ConvertTo-Json -InputObject $answer -Depth 8 -Compress) | Should -Not -BeLike '*is not an object*' -Because 'the message of the engine never reaches the result'
        $check = Test-StageModuleResult -Result $answer
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
        [System.IO.File]::ReadAllText($script:Earlier) | Should -BeExactly 'an earlier file of a run that went well'
        @(Get-ChildItem -LiteralPath $script:Folder -Force | ForEach-Object { $_.Name }) | Should -Be @('score-v2-result.json')
    }

    It 'carries the typed error name and nothing else of a typed error that has a message with a secret' {
        Mock Get-ScoreV2 { throw ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('canary-secret-text-4f1c'), 'InvalidScoreInput', [System.Management.Automation.ErrorCategory]::InvalidData, $null)) }
        $answer = Get-ScoreModuleAnswer -Folder $script:Folder
        $answer.coverage.reason | Should -BeExactly 'engine-error'
        $answer.findings[0].title | Should -BeExactly 'The ScoreV2 engine refused its input: InvalidScoreInput'
        (ConvertTo-Json -InputObject $answer -Depth 8 -Compress) | Should -Not -BeLike "*$script:Canary*"
        Should -Invoke Get-ScoreV2 -Times 1 -Exactly
    }

    It 'gives a fixed text and no name for <Case> and keeps its message out of the result' -ForEach $script:UntypedCase {
        $id = switch ($Kind) { 'other-id' { 'SomethingElse' } 'lower' { 'invalidscoreinput' } 'space' { 'InvalidScoreInput ' } 'longer' { 'InvalidScoreInput2' } default { 'Unused' } }
        if ($Kind -ceq 'text') { Mock Get-ScoreV2 { throw 'canary-secret-text-4f1c' } }
        else { Mock Get-ScoreV2 { throw ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('canary-secret-text-4f1c'), $id, [System.Management.Automation.ErrorCategory]::InvalidData, $null)) } }
        $answer = Get-ScoreModuleAnswer -Folder $script:Folder
        $answer.coverage.reason | Should -BeExactly 'engine-error'
        @($answer.findings) | Should -HaveCount 1
        $answer.findings[0].title | Should -BeExactly 'The ScoreV2 engine failed with an error that has no typed name'
        $answer.findings[0].severity | Should -BeExactly 'info'
        (ConvertTo-Json -InputObject $answer -Depth 8 -Compress) | Should -Not -BeLike "*$script:Canary*"
        [System.IO.File]::ReadAllText($script:Earlier) | Should -BeExactly 'an earlier file of a run that went well'
    }

    It 'answers unavailable(engine-error) with no finding when the engine gives something that the schema refuses, and writes nothing' -ForEach @(
        @{ Case = 'an object with a member of its own'; Result = [pscustomobject]@{ nonsense = 1 } }
        @{ Case = 'null'; Result = $null }
        @{ Case = 'a text'; Result = 'a result' }
    ) {
        Mock Get-ScoreV2 { $Result }
        $answer = Get-ScoreModuleAnswer -Folder $script:Folder
        $answer.coverage.state | Should -BeExactly 'unavailable'
        $answer.coverage.reason | Should -BeExactly 'engine-error'
        @($answer.findings) | Should -HaveCount 0
        (Test-StageModuleResult -Result $answer).Valid | Should -BeTrue
        [System.IO.File]::ReadAllText($script:Earlier) | Should -BeExactly 'an earlier file of a run that went well'
        @(Get-ChildItem -LiteralPath $script:Folder -Force | ForEach-Object { $_.Name }) | Should -Be @('score-v2-result.json')
    }

    It 'answers unavailable(engine-error) and leaves no temporary file when the file cannot be moved into place' {
        $folder = New-ScoreFolder
        [void](New-Item -ItemType Directory -Path (Join-Path $folder $script:FileName) -Force)
        $answer = Get-ScoreModuleAnswer -Folder $folder
        $answer.coverage.state | Should -BeExactly 'unavailable'
        $answer.coverage.reason | Should -BeExactly 'engine-error'
        @($answer.findings) | Should -HaveCount 0
        @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { $_.Name }) | Should -Be @('score-v2-result.json')
        Test-Path -LiteralPath (Join-Path $folder $script:FileName) -PathType Container | Should -BeTrue
        (Test-StageModuleResult -Result $answer).Valid | Should -BeTrue
    }

    It 'calls the engine once, with each of the six values under its own parameter' {
        $extension = Get-Stage6ModuleExtension -Override @{ Gates = [object[]]@('protect'); Weights = @{ 'malware-scan' = 3 }; Recommended = [object[]]@(@{ stage = 'scan'; module = 'x'; weight = 1 }) }
        $text = ConvertTo-Json -InputObject (Get-ScoreV2 -StageResults $extension['StageResults'] -Measurements $extension['Measured'] -Targets $extension['Targets'] -Recommended $extension['Recommended'] -Weights $extension['Weights'] -Gates $extension['Gates']) -Depth 30
        $prepared = ConvertFrom-Json -InputObject $text
        # The mock reads $prepared and not $script:prepared: with an entrypoint script on the call stack, $script: in the body of a mock is the script scope of that script.
        Mock Get-ScoreV2 { $prepared }
        $context = New-Stage6ModuleContext -Extension $extension -ArtifactsDir $script:Folder
        $answer = @(Invoke-Stage6Module -Id $script:ModuleId -Context $context)
        $answer[0].coverage.state | Should -BeExactly 'complete'
        Should -Invoke Get-ScoreV2 -Times 1 -Exactly
        Should -Invoke Get-ScoreV2 -Times 1 -Exactly -ParameterFilter { @($StageResults).Count -eq 7 -and @($Targets).Count -eq 0 -and @($Recommended).Count -eq 1 -and @($Gates).Count -eq 1 -and $Gates[0] -ceq 'protect' -and $Weights['malware-scan'] -eq 3 -and $Measurements.schemaVersion -ceq '1.0' }
    }
}
