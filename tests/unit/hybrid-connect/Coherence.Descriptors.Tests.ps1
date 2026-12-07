#Requires -Version 7.4
#Requires -Modules Pester

# The eight public hybrid-connect descriptors pin the same invariants:
# id and file name, stage and class, group and maturity, disabled in the five CELL types, tokens that are canonical or in the closed table of extras,
# one implementation script, no measurement member, and every reason that the source of a module can hand back. Each rule is the function
# Get-CoherenceDescriptorProblem (or Get-CoherenceReturnedReason) of Coherence.Support.ps1, and the second half of this file proves that it refuses made-up bad input.
# Nothing here reaches Azure.

BeforeDiscovery {
    $contract = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' 'fixtures' 'chain' 'descriptor-contract.json')) | ConvertFrom-Json -AsHashtable
    $script:ModuleRow = @($contract['modules'] | ForEach-Object { @{ Id = [string]$_['id']; Stage = [string]$_['stage']; Script = [string]$_['script'] } })
    $script:ReasonRow = @($contract['modules'] | Where-Object { @($_['reasonSources']).Count -gt 0 } | ForEach-Object { @{ Id = [string]$_['id'] } })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
    # What the file loads is put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1') -ErrorAction Stop
    $script:Contract = Read-CoherenceJson -Path (Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'chain' 'descriptor-contract.json')
    $script:Catalog = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:MeasurementName = @(Get-CanonicalMeasurementName | ForEach-Object { [string]$_.Name })

    function Get-RealDescriptor {
        param([Parameter(Mandatory)][string]$Id)
        $row = @($script:Contract['modules'] | Where-Object { $_['id'] -ceq $Id })[0]
        $path = Join-Path $script:Catalog $row['stage'] "$Id.json"
        $text = [System.IO.File]::ReadAllText($path)
        [pscustomobject]@{ Row = $row; Path = $path; Text = $text; Descriptor = ($text | ConvertFrom-Json -AsHashtable -Depth 64) }
    }

    function Get-TokenOfDescriptor {
        param([Parameter(Mandatory)][System.Collections.IDictionary]$Descriptor)
        $token = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in @($Descriptor['prerequisites'])) { $token.Add([string]$entry['id']) }
        foreach ($entry in @($Descriptor['reasons'])) { if ($entry -is [string] -and $entry.Length -gt 0) { $token.Add($entry) } }
        @($token | Select-Object -Unique)
    }

    function Get-DescriptorFinding {
        # The problems of one descriptor against the contract, with canonical tokens from the shared stage-module registry.
        param([Parameter(Mandatory)][System.Collections.IDictionary]$Descriptor, [Parameter(Mandatory)][System.Collections.IDictionary]$Row, [string]$FileId = '', [System.Collections.IDictionary]$Contract = $script:Contract)
        $canonical = @(Get-TokenOfDescriptor -Descriptor $Descriptor | Where-Object { Test-CoherenceReasonCanonical -Token $_ })
        $problem = Get-CoherenceDescriptorProblem -Descriptor $Descriptor -Row $Row -Contract $Contract -FileId $(if ($FileId.Length -gt 0) { $FileId } else { [string]$Row['id'] }) -CanonicalToken $canonical -MeasurementName $script:MeasurementName
        , $problem
    }
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'the descriptor <Id>' -ForEach $script:ModuleRow {

    It 'validates against the public stage-module descriptor schema' {
        $real = Get-RealDescriptor -Id $Id
        (Test-Json -Json $real.Text -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'keeps every rule of the family: id and file name, stage and class, group, maturity, disabled in the five CELL types, tokens, one script, no measurement member' {
        $real = Get-RealDescriptor -Id $Id
        $problem = Get-DescriptorFinding -Descriptor $real.Descriptor -Row $real.Row -FileId ([System.IO.Path]::GetFileNameWithoutExtension($real.Path))
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'has its entry point: a script of its stage that carries the name of the id (the operator script and no module script for connect-install)' {
        $real = Get-RealDescriptor -Id $Id
        $stageFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' $Stage
        if ($Id -ceq 'connect-install') {
            Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' $Script) -PathType Leaf | Should -BeTrue
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules') -Recurse -File -Filter 'connect-install*' -ErrorAction SilentlyContinue) | Should -HaveCount 0
        }
        else {
            Test-Path -LiteralPath (Join-Path $stageFolder $Script) -PathType Leaf | Should -BeTrue
            $Script | Should -BeExactly "$Id.ps1"
        }
        $real.Descriptor['implementation']['script'] | Should -BeExactly $Script
    }
}

Describe 'the group has one operator script and seven module scripts' {

    It 'has a module script of its stage for every descriptor except connect-install, which alone has none' {
        $withoutScript = @($script:Contract['modules'] | Where-Object { -not (Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' $_['stage'] $_['script'])) } | ForEach-Object { [string]$_['id'] })
        ($withoutScript -join ',') | Should -BeExactly 'connect-install'
        @($script:Contract['modules']).Count | Should -Be 8
    }
}

Describe 'every reason that the source of <Id> can hand back is listed in its descriptor' -ForEach $script:ReasonRow {

    It 'lists each constant that its scripts give as the reason of a result, among the prerequisite ids and the reasons' {
        $real = Get-RealDescriptor -Id $Id
        $listed = Get-TokenOfDescriptor -Descriptor $real.Descriptor
        $given = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($source in @($real.Row['reasonSources'])) {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot $source))
            $found = Get-CoherenceReturnedReason -Text $text -IncludeHashtableKey:([bool]$(if ($real.Row.Contains('reasonHashtableKey')) { $real.Row['reasonHashtableKey'] } else { $false }))
            foreach ($token in $found) { [void]$given.Add($token) }
        }
        $given.Count | Should -BeGreaterThan 0 -Because 'a module that returns no reason would make this test vacuous'
        $missing = @($given | Where-Object { $_ -cnotin $listed })
        $missing | Should -BeNullOrEmpty -Because "the descriptor lists $($listed -join ', ') and the source gives $(@($given) -join ', ')"
    }
}

Describe 'Get-CoherenceDescriptorProblem refuses a descriptor that breaks a rule of the family (proof of the rule)' {

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'an enabled descriptor'; Id = 'mars-restore'; Mutate = { param($d) $d['defaults']['byCellType']['forensic']['enabled'] = $true }; Expect = 'is not disabled in forensic' }
        @{ Case = 'a descriptor that is required in one CELL type'; Id = 'connect-discovery'; Mutate = { param($d) $d['defaults']['byCellType']['validation-twin']['required'] = $true }; Expect = 'is required in validation-twin' }
        @{ Case = 'a descriptor in the mode gate'; Id = 'egress-cost-model'; Mutate = { param($d) $d['defaults']['byCellType']['analytics']['mode'] = 'gate' }; Expect = 'mode is not advisory in analytics' }
        @{ Case = 'a required member of value true somewhere else'; Id = 'file-sync-ingest'; Mutate = { param($d) $d['billing']['required'] = $true }; Expect = 'a required member is true at /billing/required' }
        @{ Case = 'a preview maturity'; Id = 'storage-mover-ingest'; Mutate = { param($d) $d['maturity'] = 'preview' }; Expect = 'the maturity is preview' }
        @{ Case = 'another class'; Id = 'connect-recommend'; Mutate = { param($d) $d['class'] = 'protection-posture' }; Expect = 'the class is not the pinned one' }
        @{ Case = 'another stage'; Id = 'mabs-restore'; Mutate = { param($d) $d['stage'] = 'protect' }; Expect = 'the stage is not the pinned one' }
        @{ Case = 'another group'; Id = 'connect-install'; Mutate = { param($d) $d['group'] = 'other' }; Expect = 'the group is not hybrid-connect' }
        @{ Case = 'a sixth CELL type'; Id = 'mars-restore'; Mutate = { param($d) $d['defaults']['byCellType']['edge'] = @{ enabled = $false; mode = 'advisory'; required = $false } }; Expect = 'do not list exactly the five CELL types' }
        @{ Case = 'a missing CELL type'; Id = 'mars-restore'; Mutate = { param($d) $d['defaults']['byCellType'].Remove('analytics') }; Expect = 'do not list exactly the five CELL types' }
        @{ Case = 'an implementation with a second member'; Id = 'egress-cost-model'; Mutate = { param($d) $d['implementation']['module'] = 'EgressCostModel.psm1' }; Expect = 'the implementation is not the one script of its row' }
        @{ Case = 'an implementation that names another script'; Id = 'connect-install'; Mutate = { param($d) $d['implementation']['script'] = 'connect-install.ps1' }; Expect = 'the implementation is not the one script of its row' }
        @{ Case = 'a token that is neither canonical, nor of the Shared Contract, nor an extra'; Id = 'storage-mover-ingest'; Mutate = { param($d) $d['reasons'] = @('made-up-reason') }; Expect = "the token 'made-up-reason' is neither canonical" }
        @{ Case = 'a prerequisite id that is not in any list'; Id = 'file-sync-ingest'; Mutate = { param($d) $d['prerequisites'] += @(@{ id = 'made-up-prerequisite'; kind = 'customer-config'; description = 'x' }) }; Expect = "the token 'made-up-prerequisite' is neither canonical" }
        @{ Case = 'a measurement member'; Id = 'storage-mover-ingest'; Mutate = { param($d) $d['measurements'] = @() }; Expect = 'the descriptor has a measurements member' }
        @{ Case = 'an emits member'; Id = 'file-sync-ingest'; Mutate = { param($d) $d['options']['emits'] = @('ingest.lag') }; Expect = 'the descriptor has a emits member' }
        @{ Case = 'a string that is a canonical measurement name'; Id = 'egress-cost-model'; Mutate = { param($d) $d['billing']['notes'] = 'ingest.lag' }; Expect = 'is a canonical measurement name' }
        @{ Case = 'a key that is a canonical measurement name'; Id = 'file-sync-ingest'; Mutate = { param($d) $d['options']['ingest.lag'] = 1 }; Expect = 'a string at /options/ingest.lag is a canonical measurement name' }
        @{ Case = 'another id'; Id = 'connect-recommend'; Mutate = { param($d) $d['id'] = 'connect-recommender' }; Expect = 'the id is not the id of its row' }
    ) {
        $real = Get-RealDescriptor -Id $Id
        $copy = $real.Text | ConvertFrom-Json -AsHashtable -Depth 64
        & $Mutate $copy
        $problem = Get-DescriptorFinding -Descriptor $copy -Row $real.Row
        (@($problem) -join '; ') | Should -Match ([regex]::Escape($Expect))
    }

    It 'refuses a file name that is not the id' {
        $real = Get-RealDescriptor -Id 'connect-discovery'
        $problem = Get-DescriptorFinding -Descriptor $real.Descriptor -Row $real.Row -FileId 'connect-discovery-copy'
        (@($problem) -join '; ') | Should -Match 'the file name is not the id'
    }

    It 'refuses a row of the table of extras that the descriptor does not hold' {
        $real = Get-RealDescriptor -Id 'connect-discovery'
        $contract = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'chain' 'descriptor-contract.json')) | ConvertFrom-Json -AsHashtable
        $contract['extraTokens'] = @($contract['extraTokens']) + @(@{ module = 'connect-discovery'; word = 'a-token-that-nobody-holds' })
        $problem = Get-DescriptorFinding -Descriptor $real.Descriptor -Row $real.Row -Contract $contract
        (@($problem) -join '; ') | Should -Match "the table of extras names 'a-token-that-nobody-holds'"
    }

    It 'accepts a descriptor that a made-up change does not touch (a copy of the real one with its description rewritten)' {
        $real = Get-RealDescriptor -Id 'mars-restore'
        $copy = $real.Text | ConvertFrom-Json -AsHashtable -Depth 64
        $copy['displayName'] = 'a made-up display name'
        (Get-DescriptorFinding -Descriptor $copy -Row $real.Row) | Should -BeNullOrEmpty
    }
}

Describe 'Get-CoherenceReturnedReason reads the reasons that a source can hand back (proof of the rule)' {

    It 'reads the constant of -Reason of New-StageModuleResult, of New-UnavailableResult and of New-MarsStop, bare or quoted, and nothing else' {
        $text = @'
New-StageModuleResult -Stage protect -ModuleId x -CoverageState unavailable -Reason made-up-one
function Get-Thing { New-UnavailableResult -Reason 'made-up-two' }
throw (New-MarsStop -Reason "made-up-three" -Detail 'a detail')
New-ConnectCheck -Id 'a-check' -State fail -Reason 'a-detail-of-a-check'
New-StageModuleResult -Stage protect -ModuleId x -CoverageState unavailable -Reason $variable
'@
        $found = Get-CoherenceReturnedReason -Text $text
        ($found -join ',') | Should -BeExactly 'made-up-one,made-up-three,made-up-two'
    }

    It 'reads the Reason and reason members of a hashtable literal only when it is asked to' {
        $text = "`$fail = [pscustomobject]@{ Ok = `$false; Reason = 'made-up-key'; Detail = 'd' }`n`$other = @{ reason = 'made-up-lower' }"
        $none = Get-CoherenceReturnedReason -Text $text
        $none.Count | Should -Be 0
        $keyed = Get-CoherenceReturnedReason -Text $text -IncludeHashtableKey
        ($keyed -join ',') | Should -BeExactly 'made-up-key,made-up-lower'
    }

    It 'refuses a source that does not parse' {
        { Get-CoherenceReturnedReason -Text 'function {' } | Should -Throw
    }

    It 'finds a reason that a descriptor does not list: a made-up source with a reason that no made-up descriptor lists' {
        $found = Get-CoherenceReturnedReason -Text "New-StageModuleResult -Stage protect -ModuleId x -CoverageState partial -Reason timeout -Scope @{}"
        $listed = @('customer-config', 'engine-error')
        @($found | Where-Object { $_ -cnotin $listed }) | Should -Be @('timeout')
    }
}

Describe 'ingest.lag: both ingest results carry it as a measurement, and no finding carries the figure' {

    BeforeAll {
        $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
        $libDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
        Import-Module (Join-Path $libDir 'IngestPath.psm1') -ErrorAction Stop
        Import-Module (Join-Path $libDir 'StageOrchestrator.psm1') -ErrorAction Stop
        $script:LagRow = Get-CanonicalMeasurementName -Name 'ingest.lag'
    }

    AfterAll {
        Exit-NoAzureGuard -Saved $script:NoAzure
    }

    It 'holds in the result of <Module>: one ingest.lag with the unit of its registry row, accepted by Test-StageModuleResult, and no finding that holds the figure' -ForEach @(
        @{ Module = 'storage-mover'; RpoTarget = '1d' }
        @{ Module = 'file-sync'; RpoTarget = '1h' }
    ) {
        $script:LagRow | Should -Not -BeNullOrEmpty -Because 'ingest.lag is a canonical name'
        $script:LagRow.Name | Should -BeExactly 'ingest.lag'
        $answer = Get-CoherenceIngestResult -Module $Module -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Option @{ rpoTarget = $RpoTarget }
        $check = Test-StageModuleResult -Result $answer.Result
        $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
        @($check.Warnings).Count | Should -Be 0 -Because ($check.Warnings -join '; ')
        @($answer.Result.findings).Count | Should -BeGreaterThan 0 -Because 'a result with no finding would make the scan of the findings vacuous'
        $problem = @(Get-CoherenceIngestLagProblem -Result $answer.Result -Unit $script:LagRow.Unit)
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'a result with no measurement'; Measurement = @(); Finding = @(); Expect = 'holds 0 measurements named ingest.lag' }
        @{ Case = 'a result with the lag twice'; Measurement = @(@{ name = 'ingest.lag'; value = 5; unit = 's'; source = 'platform' }, @{ name = 'ingest.lag'; value = 6; unit = 's'; source = 'platform' }); Finding = @(); Expect = 'holds 2 measurements named ingest.lag' }
        @{ Case = 'a measurement that has a near name only'; Measurement = @(@{ name = 'ingest.latency'; value = 5; unit = 's'; source = 'platform' }); Finding = @(); Expect = 'holds 0 measurements named ingest.lag' }
        @{ Case = 'a lag in milliseconds'; Measurement = @(@{ name = 'ingest.lag'; value = 5; unit = 'ms'; source = 'platform' }); Finding = @(); Expect = "the unit of ingest.lag is 'ms', not 's'" }
        @{ Case = 'a lag that the timer of Forge made'; Measurement = @(@{ name = 'ingest.lag'; value = 5; unit = 's'; source = 'forge-timer' }); Finding = @(); Expect = "the source of ingest.lag is 'forge-timer', not platform" }
        @{ Case = 'a lag that is a text'; Measurement = @(@{ name = 'ingest.lag'; value = '5'; unit = 's'; source = 'platform' }); Finding = @(); Expect = 'the value of ingest.lag is not a number that is zero or more' }
        @{ Case = 'a lag below zero'; Measurement = @(@{ name = 'ingest.lag'; value = -1; unit = 's'; source = 'platform' }); Finding = @(); Expect = 'the value of ingest.lag is not a number that is zero or more' }
        @{ Case = 'a finding that holds the figure in its title'; Measurement = @(@{ name = 'ingest.lag'; value = 198000; unit = 's'; source = 'platform' }); Finding = @(@{ id = 'ingest-job-failed'; severity = 'high'; title = 'The last success is 198000 seconds old'; remediation = 'Run the job.' }); Expect = "the finding 'ingest-job-failed' holds the lag figure in title" }
        @{ Case = 'a finding that holds the figure in its remediation'; Measurement = @(@{ name = 'ingest.lag'; value = 86400; unit = 's'; source = 'platform' }); Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; title = 'The ingest is stale'; remediation = 'Check the sync, it stopped 86400 s ago.' }); Expect = "the finding 'ingest-stale' holds the lag figure in remediation" }
        @{ Case = 'a finding that holds the figure in a member that is an object'; Measurement = @(@{ name = 'ingest.lag'; value = 198000; unit = 's'; source = 'platform' }); Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; evidence = @{ age = 198000 } }); Expect = "the finding 'ingest-stale' holds the lag figure in evidence" }
        @{ Case = 'a finding that says lag and gives a number'; Measurement = @(@{ name = 'ingest.lag'; value = 198000; unit = 's'; source = 'platform' }); Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; title = 'The ingest lag is 3 days' }); Expect = "the finding 'ingest-stale' has a number beside the word lag in title" }
        @{ Case = 'a finding that gives a number and then says lag'; Measurement = @(@{ name = 'ingest.lag'; value = 198000; unit = 's'; source = 'platform' }); Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; title = '3 days of ingest LAG' }); Expect = "the finding 'ingest-stale' has a number beside the word lag in title" }
    ) {
        $result = [pscustomobject]@{ measurements = @($Measurement | ForEach-Object { [pscustomobject]$_ }); findings = @($Finding | ForEach-Object { [pscustomobject]$_ }) }
        (@(Get-CoherenceIngestLagProblem -Result $result -Unit 's') -join '; ') | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'a result with the lag as a measurement and a finding that gives no figure'; Finding = @(@{ id = 'ingest-job-failed'; severity = 'high'; title = 'The ingest job failed'; remediation = 'Run the job again.' }) }
        @{ Case = 'a finding that says lag and gives no number'; Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; title = 'The ingest lag is above the target of the owner' }) }
        @{ Case = 'a finding whose number holds the figure as the digits of a longer number'; Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; title = 'Ticket 19800012 is open' }) }
        @{ Case = 'a finding whose number ends with the digits of the figure'; Finding = @(@{ id = 'ingest-stale'; severity = 'medium'; title = 'Ticket 1198000 is open' }) }
        @{ Case = 'a finding that says lagging and gives a number'; Finding = @(@{ id = 'ingest-job-failed'; severity = 'high'; title = 'A lagging job failed 2 times' }) }
        @{ Case = 'a finding with a number and no word lag'; Finding = @(@{ id = 'ingest-job-failed'; severity = 'high'; title = 'The job failed 2 times'; remediation = 'Run the job again.' }) }
        @{ Case = 'a result with no finding'; Finding = @() }
    ) {
        $result = [pscustomobject]@{ measurements = @([pscustomobject]@{ name = 'ingest.lag'; value = 198000; unit = 's'; source = 'platform' }); findings = @($Finding | ForEach-Object { [pscustomobject]$_ }) }
        $problem = @(Get-CoherenceIngestLagProblem -Result $result -Unit 's')
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }
}
