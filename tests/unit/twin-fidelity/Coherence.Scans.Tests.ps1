#Requires -Version 7.4
#Requires -Modules Pester

# The scans over the product files of the group (the nine entrypoints, the ten libraries, the cleanup handler and the teardown script). Each rule is a function of
# CoherenceScanSupport.ps1 over TEXT, so that this file also runs it on a planted copy that breaks it: a scan that cannot fail proves nothing. What is allowed (the four az doors, the one web call, the three
# sites of the word delete) is a NAMED table with a reason for every entry, and an entry that its function no longer uses fails. The rules judge what the repository holds: no test here reaches Azure or the network.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceScanSupport.ps1')
    $script:HelperCase = @(
        @{ Defect = 'a copy of Invoke-ScanAzRest'; Text = 'function Invoke-ScanAzRest { param($Uri) }'; Word = 'second-helper:planted.ps1:Invoke-ScanAzRest' }
        @{ Defect = 'a copy of Invoke-ScanAzGraph'; Text = 'function Invoke-ScanAzGraph { param($Query) }'; Word = 'second-helper:planted.ps1:Invoke-ScanAzGraph' }
        @{ Defect = 'a function that names AzGraph'; Text = 'function Get-TwinAzGraphRow { 1 }'; Word = 'second-helper:planted.ps1:Get-TwinAzGraphRow' }
        @{ Defect = 'a copy of Invoke-CleanupDelete'; Text = 'function Invoke-CleanupDelete { param($ResourceId) }'; Word = 'second-helper:planted.ps1:Invoke-CleanupDelete' }
        @{ Defect = 'a copy of Assert-NotSourceCellRg'; Text = 'function Assert-NotSourceCellRg { param($TwinRg) }'; Word = 'second-helper:planted.ps1:Assert-NotSourceCellRg' }
    )
    $script:DoorCase = @(
        @{ Defect = 'a call through & az outside a door'; Text = 'function Remove-Thing { & az group delete --name x }'; Word = 'az-outside-door:planted.ps1:Remove-Thing:1' }
        @{ Defect = 'the literal az in an argument list'; Text = 'function Test-Thing { $x = ''az''; $x }'; Word = 'az-outside-door:planted.ps1:Test-Thing:1' }
        @{ Defect = 'an az call at script level'; Text = '& az account list'; Word = 'az-outside-door:planted.ps1:(script):1' }
        @{ Defect = 'Invoke-RestMethod'; Text = 'function Get-Price { Invoke-RestMethod -Uri ''https://example.invalid'' }'; Word = 'rest-method:planted.ps1:Get-Price:1' }
        @{ Defect = 'Invoke-WebRequest outside its door'; Text = 'function Get-Page { Invoke-WebRequest -Uri ''https://example.invalid'' }'; Word = 'web-outside-door:planted.ps1:Get-Page:1' }
        @{ Defect = 'Start-Process'; Text = 'function Run-It { Start-Process notepad }'; Word = 'web-outside-door:planted.ps1:Run-It:1' }
        @{ Defect = 'Invoke-Expression'; Text = 'function Run-It { Invoke-Expression $x }'; Word = 'web-outside-door:planted.ps1:Run-It:1' }
        @{ Defect = 'curl'; Text = 'function Run-It { curl https://example.invalid }'; Word = 'web-outside-door:planted.ps1:Run-It:1' }
    )
    $script:DeleteCase = @(
        @{ Defect = 'a REST call that passes a verb'; Text = 'function Remove-Thing { Invoke-ScanAzRest -Context $c -Uri $u -Method DELETE }'; Word = 'verb-parameter:planted.ps1:Remove-Thing:1' }
        @{ Defect = 'a REST call that passes a splatted table'; Text = 'function Remove-Thing { $a = @{ Uri = 1 }; Invoke-ScanAzRest @a }'; Word = 'verb-parameter:planted.ps1:Remove-Thing:1' }
        @{ Defect = 'a Remove-Az cmdlet'; Text = 'function Remove-Thing { Remove-AzResourceGroup -Name x -Force }'; Word = 'remove-az:planted.ps1:Remove-Thing:1' }
        @{ Defect = 'a group delete phrase'; Text = 'function Remove-Thing { $x = ''group delete --name x''; $x }'; Word = 'delete-phrase:planted.ps1:Remove-Thing:1' }
        @{ Defect = 'an account set phrase'; Text = 'function Select-Thing { $x = ''account set --subscription y''; $x }'; Word = 'delete-phrase:planted.ps1:Select-Thing:1' }
        @{ Defect = 'the word delete as a verb outside a site'; Text = 'function Remove-Thing { $v = ''DELETE''; $v }'; Word = 'delete-literal:planted.ps1:Remove-Thing:1' }
        @{ Defect = 'the word delete as a lower-case argument'; Text = 'function Remove-Thing { Send-It -Verb delete }'; Word = 'delete-literal:planted.ps1:Remove-Thing:1' }
    )
    $script:TagCase = @(
        @{ Defect = 'a forge-role key of a hashtable'; Text = 'function A { $t = @{ ''forge-role'' = ''x'' } }'; Word = 'tag-literal:planted.ps1:A:1' }
        @{ Defect = 'a forge-lab string that expands'; Text = 'function B { "forge-lab-$x" }'; Word = 'tag-literal:planted.ps1:B:1' }
        @{ Defect = 'a forge-role string'; Text = 'function C { ''forge-role'' }'; Word = 'tag-literal:planted.ps1:C:1' }
    )
    $script:AllowlistCase = @(
        @{ Defect = 'two handlers under the cleanup folder'; List = @('src/scripts/dr-pipeline/stage-modules/restore/cleanup/twin-stack.ps1', 'src/scripts/dr-pipeline/stage-modules/restore/cleanup/other.ps1'); Word = 'cleanup-paths:2' }
        @{ Defect = 'a pattern that covers the whole cleanup folder'; List = @('src/scripts/dr-pipeline/stage-modules/restore/cleanup/*', 'src/scripts/dr-pipeline/stage-modules/restore/cleanup/twin-stack.ps1'); Word = 'cleanup-paths:2' }
        @{ Defect = 'no handler at all'; List = @('src/scripts/dr-pipeline/lib/TwinStack.psm1'); Word = 'cleanup-paths:0' }
        @{ Defect = 'one handler of another kind'; List = @('src/scripts/dr-pipeline/stage-modules/restore/cleanup/other.ps1'); Word = 'cleanup-path-not-twin-stack' }
    )
    $script:HarnessCase = @(
        @{ Defect = 'no call of Enter-OfflineEnvironment'; Text = "try { Invoke-Pester }`nfinally { Exit-OfflineEnvironment -State `$s }"; Word = 'enter-missing' }
        @{ Defect = 'Enter-OfflineEnvironment after the first Pester run'; Text = "Invoke-Pester`n`$s = Enter-OfflineEnvironment`ntry { 1 }`nfinally { Exit-OfflineEnvironment -State `$s }"; Word = 'enter-after-pester' }
        @{ Defect = 'no call of Exit-OfflineEnvironment'; Text = "`$s = Enter-OfflineEnvironment`ntry { Invoke-Pester }`nfinally { 1 }"; Word = 'exit-missing' }
        @{ Defect = 'Exit-OfflineEnvironment outside a finally block'; Text = "`$s = Enter-OfflineEnvironment`ntry { Invoke-Pester }`ncatch { 1 }`nExit-OfflineEnvironment -State `$s"; Word = 'exit-not-in-finally' }
        @{ Defect = 'the two commands named only in a comment and a string'; Text = "# Enter-OfflineEnvironment and Exit-OfflineEnvironment`n`$x = 'Enter-OfflineEnvironment'`nInvoke-Pester"; Word = 'enter-missing' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceScanSupport.ps1')
    . (Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' '_common.ps1')
    # The problems of a rule as one text, so that a failure shows what was found and a test never pipes an empty list into Should.
    function Join-Problem { param([AllowNull()][AllowEmptyCollection()][object[]]$Problem) (@($Problem) -join ',') }
    $script:ProductPath = Get-CoherenceProductPath
    $script:ProductSource = Read-CoherenceSource -Path $script:ProductPath
    $script:BicepSource = Get-CoherenceBicepSource
    function Get-FolderSource {
        param([Parameter(Mandatory)][string[]]$Part)
        $text = [ordered]@{}
        foreach ($file in @(Get-ChildItem -LiteralPath (Get-CoherencePath -Part $Part) -Filter '*.ps1' -File | Sort-Object -Property Name)) { $text[$file.Name] = [System.IO.File]::ReadAllText($file.FullName) }
        $text
    }
}

Describe 'the product files of the group' {
    It 'are 21 files named by path: the nine entrypoints, the ten libraries, the cleanup handler and the teardown script, and every one is there' {
        $script:ProductPath.Count | Should -Be 21
        foreach ($name in $script:ProductPath.Keys) { Test-Path -LiteralPath $script:ProductPath[$name] -PathType Leaf | Should -BeTrue -Because $name }
        @($script:ProductPath.Keys | Where-Object { $_ -like 'stage-modules/deploy/*' }).Count | Should -Be 9
        @($script:ProductPath.Keys | Where-Object { $_ -like 'lib/*' }).Count | Should -Be 10
    }
    It 'every file of the tables of what is allowed is one of them, and every entry has a function and a reason' {
        foreach ($entry in @($script:CoherenceAzDoor) + @($script:CoherenceWebDoor) + @($script:CoherenceDeleteSite)) {
            $script:ProductPath.Contains($entry.File) | Should -BeTrue -Because $entry.File
            $entry.Function | Should -Not -BeNullOrEmpty
            $entry.Reason.Length | Should -BeGreaterThan 20 -Because $entry.Function
        }
    }
}

Describe 'no second copy of a shared helper' {
    It 'no function of the group is one more Invoke-ScanAzGraph, Invoke-ScanAzRest, Invoke-CleanupDelete or Assert-NotSourceCellRg' {
        Join-Problem (Get-CoherenceHelperProblem -Source $script:ProductSource) | Should -BeExactly ''
    }
    It 'finds <Defect> in a planted file' -ForEach $script:HelperCase {
        $problem = @(Get-CoherenceHelperProblem -Source ([ordered]@{ 'planted.ps1' = $Text }))
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'finds nothing in a planted file that holds only its own functions' {
        Join-Problem (Get-CoherenceHelperProblem -Source ([ordered]@{ 'planted.ps1' = 'function Get-Thing { 1 }; function Test-Other { 2 }' })) | Should -BeExactly ''
    }
}

Describe 'az, the web and the shell' {
    It 'az is started and named only inside the four doors of the table, no file calls Invoke-RestMethod, and the one web call is the registry probe of avm-blocks' {
        Join-Problem (Get-CoherenceDoorProblem -Source $script:ProductSource -AzDoor $script:CoherenceAzDoor -WebDoor $script:CoherenceWebDoor) | Should -BeExactly ''
    }
    It 'the table names four az doors and one web door' {
        @($script:CoherenceAzDoor).Count | Should -Be 4
        @($script:CoherenceWebDoor).Count | Should -Be 1
    }
    It 'finds <Defect> in a planted file' -ForEach $script:DoorCase {
        $problem = @(Get-CoherenceDoorProblem -Source ([ordered]@{ 'planted.ps1' = $Text }) -AzDoor @() -WebDoor @())
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'lets a door do what it is named for, and nothing beside it' {
        $door = @($script:CoherenceAzDoor | Where-Object { $_.Function -ceq 'Invoke-TwinStackCli' })
        $text = "function Invoke-TwinStackCli { param(`$A) & az stack sub create @A }`nfunction Other { & az group list }"
        $problem = @(Get-CoherenceDoorProblem -Source ([ordered]@{ 'lib/TwinStack.psm1' = $text }) -AzDoor $door -WebDoor @())
        Join-Problem $problem | Should -BeExactly 'az-outside-door:lib/TwinStack.psm1:Other:2'
    }
    It 'refuses a door that its function does not use any more (a stale entry)' {
        $door = @($script:CoherenceAzDoor | Where-Object { $_.Function -ceq 'Invoke-TwinStackCli' })
        $problem = @(Get-CoherenceDoorProblem -Source ([ordered]@{ 'lib/TwinStack.psm1' = 'function Invoke-TwinStackCli { 1 }' }) -AzDoor $door -WebDoor @())
        Join-Problem $problem | Should -BeExactly 'door-stale:lib/TwinStack.psm1:Invoke-TwinStackCli'
    }
    It 'refuses a web door that its function does not use any more, and a web call that is not the door''s command' {
        $door = @($script:CoherenceWebDoor)
        $stale = @(Get-CoherenceDoorProblem -Source ([ordered]@{ 'lib/AvmBlocks.psm1' = 'function Invoke-AvmRegistryProbe { 1 }' }) -AzDoor @() -WebDoor $door)
        Join-Problem $stale | Should -BeExactly 'door-stale:lib/AvmBlocks.psm1:Invoke-AvmRegistryProbe'
        $other = @(Get-CoherenceDoorProblem -Source ([ordered]@{ 'lib/AvmBlocks.psm1' = 'function Invoke-AvmRegistryProbe { Start-Process x }' }) -AzDoor @() -WebDoor $door)
        ($other -ccontains 'web-outside-door:lib/AvmBlocks.psm1:Invoke-AvmRegistryProbe:1') | Should -BeTrue -Because (Join-Problem $other)
    }
}

Describe 'no DELETE call site but the stack delete' {
    It 'no file passes a verb to Invoke-ScanAzRest, removes anything by a cmdlet or holds the word delete but in the three sites of the table' {
        Join-Problem (Get-CoherenceDeleteProblem -Source $script:ProductSource -DeleteSite $script:CoherenceDeleteSite) | Should -BeExactly ''
    }
    It 'finds <Defect> in a planted file' -ForEach $script:DeleteCase {
        $problem = @(Get-CoherenceDeleteProblem -Source ([ordered]@{ 'planted.ps1' = $Text }) -DeleteSite @())
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'does not take the name of a member of a local file call for the word delete' {
        Join-Problem (Get-CoherenceDeleteProblem -Source ([ordered]@{ 'planted.ps1' = 'function Clear-Thing { [System.IO.File]::Delete($p) }' }) -DeleteSite @()) | Should -BeExactly ''
    }
    It 'refuses a site that its function does not hold any more (a stale entry)' {
        $site = @($script:CoherenceDeleteSite | Where-Object { $_.Function -ceq 'Remove-TwinStack' })
        Join-Problem (Get-CoherenceDeleteProblem -Source ([ordered]@{ 'lib/TwinStack.psm1' = 'function Remove-TwinStack { 1 }' }) -DeleteSite $site) | Should -BeExactly 'site-stale:lib/TwinStack.psm1:Remove-TwinStack'
    }
    It 'lets the site of the table hold the word and nothing else' {
        $site = @($script:CoherenceDeleteSite | Where-Object { $_.Function -ceq 'Remove-TwinStack' })
        $text = "function Remove-TwinStack { `$a = @('stack', 'sub', 'delete') }`nfunction Other { `$v = 'delete' }"
        Join-Problem (Get-CoherenceDeleteProblem -Source ([ordered]@{ 'lib/TwinStack.psm1' = $text }) -DeleteSite $site) | Should -BeExactly 'delete-literal:lib/TwinStack.psm1:Other:2'
    }
}

Describe 'no forge-role and no forge-lab literal in a PowerShell or Bicep file of the group' {
    It 'the product files hold none: the registry tags come only from Get-ForgeRunTag' {
        Join-Problem (Get-CoherenceTagLiteralProblem -Source $script:ProductSource) | Should -BeExactly ''
    }
    It 'finds <Defect> in a planted file' -ForEach $script:TagCase {
        $problem = @(Get-CoherenceTagLiteralProblem -Source ([ordered]@{ 'planted.ps1' = $Text }))
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'finds a planted tag key in a Bicep text, in code and in a comment, and none in a text that only names drillId' {
        Join-Problem (Get-CoherenceTagLiteralProblem -BicepSource ([ordered]@{ 'a.bicep' = "var t = { 'forge-role': 'x' }" })) | Should -BeExactly 'tag-literal:a.bicep'
        Join-Problem (Get-CoherenceTagLiteralProblem -BicepSource ([ordered]@{ 'b.bicep' = '// forge-lab is set by the registry' })) | Should -BeExactly 'tag-literal:b.bicep'
        Join-Problem (Get-CoherenceTagLiteralProblem -BicepSource ([ordered]@{ 'c.bicep' = "var t = { drillId: 'x' }" })) | Should -BeExactly ''
    }
}

Describe 'the group allowlist names one cleanup handler' {
    It 'refuses a list with <Defect>' -ForEach $script:AllowlistCase {
        $problem = @(Get-CoherenceAllowlistProblem -Allowlist $List)
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
}

Describe 'the two back-off policies are the same' {
    It 'TopologyReader.psm1 and DriftEngine.psm1 hold the same RetryAttempts and the same RetryDelaySeconds' {
        $left = Get-CoherenceBackoff -Text $script:ProductSource['lib/TopologyReader.psm1']
        $right = Get-CoherenceBackoff -Text $script:ProductSource['lib/DriftEngine.psm1']
        $left['RetryAttempts'] | Should -Not -BeNullOrEmpty
        $left['RetryDelaySeconds'] | Should -Not -BeNullOrEmpty
        Join-Problem (Get-CoherenceBackoffProblem -Left $left -Right $right) | Should -BeExactly ''
    }
    It 'refuses a copy whose attempts differ, a copy whose delays differ and a copy that has no policy' {
        $real = Get-CoherenceBackoff -Text '$script:RetryAttempts = 3; $script:RetryDelaySeconds = @(1, 2)'
        $attempts = Get-CoherenceBackoff -Text '$script:RetryAttempts = 5; $script:RetryDelaySeconds = @(1, 2)'
        Join-Problem (Get-CoherenceBackoffProblem -Left $real -Right $attempts) | Should -BeExactly 'backoff-differs:RetryAttempts'
        $delays = Get-CoherenceBackoff -Text '$script:RetryAttempts = 3; $script:RetryDelaySeconds = @(1, 3)'
        Join-Problem (Get-CoherenceBackoffProblem -Left $real -Right $delays) | Should -BeExactly 'backoff-differs:RetryDelaySeconds'
        $none = Get-CoherenceBackoff -Text 'function F { 1 }'
        Join-Problem (Get-CoherenceBackoffProblem -Left $real -Right $none) | Should -BeExactly 'backoff-missing:RetryAttempts,backoff-missing:RetryDelaySeconds'
        Join-Problem (Get-CoherenceBackoffProblem -Left $real -Right $real) | Should -BeExactly ''
    }
}

Describe 'the offline guard and the mocks, read from the calls' {
    It 'refuses a planted harness with <Defect>: the rule names <Word>' -ForEach $script:HarnessCase {
        $problem = @(Get-CoherenceHarnessProblem -Text $Text)
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'accepts a planted harness that has the shape of the seven' {
        Join-Problem (Get-CoherenceHarnessProblem -Text "`$s = Enter-OfflineEnvironment`ntry { Invoke-Pester -Configuration `$c }`nfinally { Exit-OfflineEnvironment -State `$s }") | Should -BeExactly ''
    }
    It 'no Pester or support file of the group asserts on a mock with Assert-MockCalled or Assert-VerifiableMock, and a planted one is found by the call and not by the word' {
        $source = Get-FolderSource -Part @('tests', 'unit', 'twin-fidelity')
        foreach ($name in @((Get-FolderSource -Part @('tests', 'twin-fidelity')).Keys)) { $source['twin-fidelity/' + $name] = [System.IO.File]::ReadAllText((Get-CoherencePath -Part @('tests', 'twin-fidelity', $name))) }
        $source.Count | Should -BeGreaterThan 25
        Join-Problem (Get-CoherenceMockAssertionProblem -Source $source) | Should -BeExactly ''
        Join-Problem (Get-CoherenceMockAssertionProblem -Source ([ordered]@{ 'p.ps1' = "Assert-MockCalled Get-Thing -Times 1`n# Assert-VerifiableMock in a comment`n`$x = 'Assert-MockCalled'`nAssert-VerifiableMock" })) | Should -BeExactly 'mock-assertion:p.ps1:1,mock-assertion:p.ps1:4'
    }
}
