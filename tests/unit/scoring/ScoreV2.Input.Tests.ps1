#Requires -Version 7.4

# ScoreV2: the input contract and the one error InvalidScoreInput, the shapes that the engine reads, the module contract and the purity of the engine. The tables hold plain data that is built in BeforeDiscovery; no row has a script block.

BeforeDiscovery {
    # Builders of the rows: a module result in the members that the engine reads, the six arguments of Get-ScoreV2, a comparison row and one row of a table. The first module of every
    # case has an id with the word canary, so that every refusal also proves that the message holds no id; the text that is wrong in a row is CANARY.
    function New-Mod {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Stage = 'scan', [string]$Id = 'canary-scan', [string]$Mode = 'advisory', [bool]$Required = $false)
        @{ stage = $Stage; module = @{ id = $Id }; mode = $Mode; required = $Required; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() }
    }
    function Edit-Mod {
        param([hashtable]$Module, [hashtable]$Set = @{}, [string[]]$Remove = @())
        foreach ($key in $Set.Keys) { $Module[$key] = $Set[$key] }
        foreach ($key in $Remove) { $Module.Remove($key) }
        $Module
    }
    function New-Case {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param($StageResults = @((New-Mod)), $Measurements = $null, $Targets = @(), $Recommended = @(), $Weights = @{}, $Gates = @())
        @{ StageResults = $StageResults; Measurements = $Measurements; Targets = $Targets; Recommended = $Recommended; Weights = $Weights; Gates = $Gates }
    }
    function New-Row {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Workload = 'web', [string]$Metric = 'rto', [string]$Verdict = 'met', [string]$Reason = '')
        $row = [ordered]@{ workload = $Workload; metric = $Metric; verdict = $Verdict }
        if ($Reason.Length -gt 0) { $row['reason'] = $Reason }
        $row
    }
    function New-Measurement {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([object[]]$Row)
        @{ comparison = [object[]]@($Row) }
    }
    function New-Refusal {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Name, $Case, [string]$Where, [string]$Member = '')
        @{ Name = $Name; Case = $Case; Where = $Where; Member = $Member }
    }
    function New-Recommendation {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Stage = 'deploy', [string]$Module = 'twin-builder')
        @{ stage = $Stage; module = $Module }
    }

    $script:RefusalRow = @(
        # StageResults as a whole and its items
        (New-Refusal 'a StageResults that is null' (New-Case -StageResults $null) 'StageResults is not a list')
        (New-Refusal 'a StageResults that is text' (New-Case -StageResults 'CANARY') 'StageResults is not a list')
        (New-Refusal 'a StageResults that is one dictionary' (New-Case -StageResults @{ stage = 'CANARY' }) 'StageResults is not a list')
        (New-Refusal 'an item that is null' (New-Case -StageResults @((New-Mod), $null)) 'StageResults item 2')
        (New-Refusal 'an item that is text' (New-Case -StageResults @('CANARY')) 'StageResults item 1')
        (New-Refusal 'an item that is a number' (New-Case -StageResults @(7)) 'StageResults item 1')
        (New-Refusal 'an item with no stage and no engine' (New-Case -StageResults @((Edit-Mod (New-Mod) -Remove 'stage'))) 'StageResults item 1' 'stage')
        (New-Refusal 'a stage that is a number' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ stage = 5 }))) 'StageResults item 1' 'stage')
        (New-Refusal 'a stage that is none of the eight' (New-Case -StageResults @((New-Mod -Id 'first-one'), (Edit-Mod (New-Mod -Id 'second-one') -Set @{ stage = 'CANARY-STAGE' }))) 'StageResults item 2' 'stage')
        (New-Refusal 'a stage in another letter case' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ stage = 'Scan' }))) 'StageResults item 1' 'stage')
        (New-Refusal 'an item with neither module data nor a scores member' (New-Case -StageResults @(@{ stage = 'scan'; status = 'CANARY' })) 'StageResults item 1')
        # the module id
        (New-Refusal 'a module id with a capital letter and a space' (New-Case -StageResults @((New-Mod -Id 'CANARY ID'))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module id that is empty' (New-Case -StageResults @((New-Mod -Id ''))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module id that starts with a dash' (New-Case -StageResults @((New-Mod -Id '-canary'))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module id of 65 characters' (New-Case -StageResults @((New-Mod -Id ('c' * 65)))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module id that is null' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ module = @{ id = $null } }))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module id that is a number' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ module = @{ id = 5 } }))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module that is text' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ module = 'CANARY' }))) 'StageResults item 1' 'module.id')
        (New-Refusal 'a module id that two items share, in two stages' (New-Case -StageResults @((New-Mod -Id 'canary-same'), (New-Mod -Stage 'protect' -Id 'canary-same'))) 'StageResults item 2')
        # mode and required
        (New-Refusal 'a mode that is missing' (New-Case -StageResults @((Edit-Mod (New-Mod) -Remove 'mode'))) 'StageResults item 1' 'mode')
        (New-Refusal 'a mode that is none of the two' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ mode = 'CANARY-MODE' }))) 'StageResults item 1' 'mode')
        (New-Refusal 'a mode in another letter case' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ mode = 'Gate' }))) 'StageResults item 1' 'mode')
        (New-Refusal 'a mode that is a number' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ mode = 1 }))) 'StageResults item 1' 'mode')
        (New-Refusal 'a required flag that is missing' (New-Case -StageResults @((Edit-Mod (New-Mod) -Remove 'required'))) 'StageResults item 1' 'required')
        (New-Refusal 'a required flag that is text' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ required = 'true' }))) 'StageResults item 1' 'required')
        (New-Refusal 'a required flag that is a number' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ required = 1 }))) 'StageResults item 1' 'required')
        (New-Refusal 'a required flag that is null' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ required = $null }))) 'StageResults item 1' 'required')
        (New-Refusal 'a required module in advisory mode' (New-Case -StageResults @((New-Mod -Mode 'advisory' -Required $true))) 'StageResults item 1' 'required')
        # coverage
        (New-Refusal 'a coverage that is missing' (New-Case -StageResults @((Edit-Mod (New-Mod) -Remove 'coverage'))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a coverage that is text' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = 'CANARY' }))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a coverage with no state' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = @{ fraction = 1 } }))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a coverage state that is none of the five' (New-Case -StageResults @((New-Mod -Id 'first-one'), (Edit-Mod (New-Mod -Id 'second-one') -Set @{ coverage = @{ state = 'CANARY-STATE'; fraction = 1 } }))) 'StageResults item 2' 'coverage')
        (New-Refusal 'a coverage state in another letter case' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = @{ state = 'Complete'; fraction = 1 } }))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a coverage state that is a number' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = @{ state = 5; fraction = 1 } }))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a partial coverage with no fraction' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = @{ state = 'partial' } }))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a partial coverage with a fraction that is text' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = @{ state = 'partial'; fraction = 'CANARY' } }))) 'StageResults item 1' 'coverage')
        (New-Refusal 'a partial coverage with a fraction that is NaN' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ coverage = @{ state = 'partial'; fraction = [double]::NaN } }))) 'StageResults item 1' 'coverage')
        # findings
        (New-Refusal 'a finding with a severity that is none of the five' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = @(@{ severity = 'CANARY-SEV' }) }))) 'StageResults item 1' 'findings')
        (New-Refusal 'a finding with a severity in another letter case' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = @(@{ severity = 'High' }) }))) 'StageResults item 1' 'findings')
        (New-Refusal 'a finding with no severity' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = @(@{ id = 'canary-finding' }) }))) 'StageResults item 1' 'findings')
        (New-Refusal 'a finding with a severity that is a number' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = @(@{ severity = 5 }) }))) 'StageResults item 1' 'findings')
        (New-Refusal 'a finding that is text' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = @('CANARY') }))) 'StageResults item 1' 'findings')
        (New-Refusal 'findings that are text' (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = 'CANARY' }))) 'StageResults item 1' 'findings')
        # the corroboration modules are read: their coverage and findings count, and their ids are never repeated
        (New-Refusal 'a corroboration module with a coverage that is text' (New-Case -StageResults @((New-Mod), @{ stage = 'score'; module = @{ id = 'advisor-signal' }; coverage = 'CANARY'; findings = @() })) 'StageResults item 2' 'coverage')
        (New-Refusal 'a corroboration module that two items share' (New-Case -StageResults @(
                    @{ stage = 'score'; module = @{ id = 'advisor-signal' }; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() }
                    @{ stage = 'score'; module = @{ id = 'advisor-signal' }; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() })) 'StageResults item 2')
        (New-Refusal 'a corroboration id that is also the id of a module of the stage scan' (New-Case -StageResults @(
                    @{ stage = 'score'; module = @{ id = 'advisor-signal' }; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() }
                    (New-Mod -Id 'advisor-signal'))) 'StageResults item 2')
        # Recommended
        (New-Refusal 'a Recommended that is text' (New-Case -Recommended 'CANARY') 'Recommended is not a list')
        (New-Refusal 'a Recommended that is one dictionary' (New-Case -Recommended (New-Recommendation)) 'Recommended is not a list')
        (New-Refusal 'a recommended item that is null' (New-Case -Recommended @($null)) 'Recommended item 1')
        (New-Refusal 'a recommended item that is text' (New-Case -Recommended @('CANARY')) 'Recommended item 1')
        (New-Refusal 'a recommended stage that is missing' (New-Case -Recommended @(@{ module = 'twin-builder' })) 'Recommended item 1' 'stage')
        (New-Refusal 'a recommended stage that is none of the eight' (New-Case -Recommended @((New-Recommendation), (New-Recommendation -Stage 'CANARY-STAGE' -Module 'other-one'))) 'Recommended item 2' 'stage')
        (New-Refusal 'a recommended stage that is a number' (New-Case -Recommended @(@{ stage = 5; module = 'twin-builder' })) 'Recommended item 1' 'stage')
        (New-Refusal 'a recommended module that is missing' (New-Case -Recommended @(@{ stage = 'deploy' })) 'Recommended item 1' 'module')
        (New-Refusal 'a recommended module with a capital letter' (New-Case -Recommended @((New-Recommendation -Module 'CANARY-Module'))) 'Recommended item 1' 'module')
        (New-Refusal 'a recommended module that is a number' (New-Case -Recommended @(@{ stage = 'deploy'; module = 5 })) 'Recommended item 1' 'module')
        (New-Refusal 'a recommended module that also has a result' (New-Case -StageResults @((New-Mod -Id 'canary-scan')) -Recommended @((New-Recommendation -Stage 'scan' -Module 'canary-scan'))) 'Recommended item 1')
        (New-Refusal 'a recommended module that two items name' (New-Case -Recommended @((New-Recommendation), (New-Recommendation))) 'Recommended item 2')
        (New-Refusal 'a recommended weight below 0' (New-Case -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = -1 })) 'Recommended item 1' 'weight')
        (New-Refusal 'a recommended weight that is text' (New-Case -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = 'CANARY' })) 'Recommended item 1' 'weight')
        (New-Refusal 'a recommended weight that is a Boolean' (New-Case -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = $true })) 'Recommended item 1' 'weight')
        (New-Refusal 'a recommended weight that is NaN' (New-Case -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = [double]::NaN })) 'Recommended item 1' 'weight')
        (New-Refusal 'a recommended weight that is infinite' (New-Case -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = [double]::PositiveInfinity })) 'Recommended item 1' 'weight')
        (New-Refusal 'a recommended weight that is null' (New-Case -Recommended @(@{ stage = 'deploy'; module = 'twin-builder'; weight = $null })) 'Recommended item 1' 'weight')
        # Weights
        (New-Refusal 'a Weights that is text' (New-Case -Weights 'CANARY') 'Weights')
        (New-Refusal 'a Weights that is a list' (New-Case -Weights @(1, 2)) 'Weights')
        (New-Refusal 'a Weights with a key that is no text' (New-Case -Weights @{ 1 = 2 }) 'Weights')
        (New-Refusal 'a weight below 0' (New-Case -Weights @{ 'canary-scan' = -1 }) 'Weights')
        (New-Refusal 'a weight that is NaN' (New-Case -Weights @{ 'canary-scan' = [double]::NaN }) 'Weights')
        (New-Refusal 'a weight that is infinite' (New-Case -Weights @{ 'canary-scan' = [double]::PositiveInfinity }) 'Weights')
        (New-Refusal 'a weight that is text' (New-Case -Weights @{ 'canary-scan' = '3' }) 'Weights')
        (New-Refusal 'a weight that is a Boolean' (New-Case -Weights @{ 'canary-scan' = $true }) 'Weights')
        (New-Refusal 'a weight that is null' (New-Case -Weights @{ 'canary-scan' = $null }) 'Weights')
        (New-Refusal 'weights that add up to more than a double holds' (New-Case -StageResults @((New-Mod -Id 'a-one'), (New-Mod -Id 'b-one')) -Weights @{ 'a-one' = 1.7e308; 'b-one' = 1.7e308 }) 'Weights')
        # Targets
        (New-Refusal 'a Targets that is null' (New-Case -Targets $null) 'Targets is not a list')
        (New-Refusal 'a Targets that is text' (New-Case -Targets 'CANARY') 'Targets is not a list')
        (New-Refusal 'a Targets that is one dictionary' (New-Case -Targets @{ workload = 'web'; rto = '30m' }) 'Targets is not a list')
        (New-Refusal 'a target row that is null' (New-Case -Targets @($null)) 'Targets item 1')
        (New-Refusal 'a target row that is text' (New-Case -Targets @('CANARY')) 'Targets item 1')
        (New-Refusal 'a target workload that is a number' (New-Case -Targets @(@{ workload = 5; rto = '30m' })) 'Targets item 1' 'workload')
        (New-Refusal 'a target workload of 129 characters' (New-Case -Targets @(@{ workload = ('c' * 129); rto = '30m' })) 'Targets item 1' 'workload')
        (New-Refusal 'a target workload with a slash' (New-Case -Targets @(@{ workload = 'CANARY/web'; rto = '30m' })) 'Targets item 1' 'workload')
        (New-Refusal 'a workload and metric that two rows share' (New-Case -Targets @(@{ workload = 'web'; rto = '30m' }, @{ workload = 'web'; rto = '1h' })) 'Targets item 2')
        (New-Refusal 'a drill row with no workload and one named drill' (New-Case -Targets @(@{ rto = '30m' }, @{ workload = 'drill'; rto = '1h' })) 'Targets item 2')
        (New-Refusal 'a drill row with no workload and one with an empty workload' (New-Case -Targets @(@{ rto = '30m' }, @{ workload = ''; rto = '1h' })) 'Targets item 2')
        # Measurements
        (New-Refusal 'a Measurements that is text' (New-Case -Measurements 'CANARY') 'Measurements is not an object')
        (New-Refusal 'a Measurements with no comparison' (New-Case -Measurements @{ schemaVersion = '1.0' }) 'Measurements' 'comparison')
        (New-Refusal 'a comparison that is text' (New-Case -Measurements @{ comparison = 'CANARY' }) 'Measurements' 'comparison')
        (New-Refusal 'a comparison that is one dictionary' (New-Case -Measurements @{ comparison = (New-Row) }) 'Measurements' 'comparison')
        (New-Refusal 'a comparison row that is null' (New-Case -Measurements @{ comparison = @($null) }) 'Measurements comparison item 1')
        (New-Refusal 'a comparison row that is text' (New-Case -Measurements @{ comparison = @('CANARY') }) 'Measurements comparison item 1')
        (New-Refusal 'a comparison workload that is missing' (New-Case -Measurements (New-Measurement -Row @((Edit-Mod ([hashtable](New-Row)) -Remove 'workload')))) 'Measurements comparison item 1' 'workload')
        (New-Refusal 'a comparison workload that is empty' (New-Case -Measurements (New-Measurement -Row @((New-Row -Workload '')))) 'Measurements comparison item 1' 'workload')
        (New-Refusal 'a comparison workload with a slash' (New-Case -Measurements (New-Measurement -Row @((New-Row -Workload 'CANARY/web')))) 'Measurements comparison item 1' 'workload')
        (New-Refusal 'a comparison workload of 129 characters' (New-Case -Measurements (New-Measurement -Row @((New-Row -Workload ('c' * 129))))) 'Measurements comparison item 1' 'workload')
        (New-Refusal 'a comparison metric that is none of the two' (New-Case -Measurements (New-Measurement -Row @((New-Row), (New-Row -Workload 'api' -Metric 'CANARY')))) 'Measurements comparison item 2' 'metric')
        (New-Refusal 'a comparison metric in another letter case' (New-Case -Measurements (New-Measurement -Row @((New-Row -Metric 'RTO')))) 'Measurements comparison item 1' 'metric')
        (New-Refusal 'a comparison verdict that is none of the three' (New-Case -Measurements (New-Measurement -Row @((New-Row -Verdict 'CANARY')))) 'Measurements comparison item 1' 'verdict')
        (New-Refusal 'a comparison verdict in another letter case' (New-Case -Measurements (New-Measurement -Row @((New-Row -Verdict 'Met')))) 'Measurements comparison item 1' 'verdict')
        (New-Refusal 'a comparison verdict that is missing' (New-Case -Measurements (New-Measurement -Row @((Edit-Mod ([hashtable](New-Row)) -Remove 'verdict')))) 'Measurements comparison item 1' 'verdict')
        (New-Refusal 'an unknown comparison row with no reason' (New-Case -Measurements (New-Measurement -Row @((New-Row -Verdict 'unknown')))) 'Measurements comparison item 1' 'reason')
        (New-Refusal 'an unknown comparison row with a reason that the measured-recovery contract does not name' (New-Case -Measurements (New-Measurement -Row @((New-Row -Verdict 'unknown' -Reason 'CANARY')))) 'Measurements comparison item 1' 'reason')
        (New-Refusal 'a workload and metric that two comparison rows share' (New-Case -Measurements (New-Measurement -Row @((New-Row), (New-Row -Verdict 'missed')))) 'Measurements comparison item 2')
        # Gates
        (New-Refusal 'a Gates that is text' (New-Case -Gates 'CANARY') 'Gates is not a list')
        (New-Refusal 'a Gates that is one dictionary' (New-Case -Gates @{ stage = 'scan' }) 'Gates is not a list')
        (New-Refusal 'a gate name that is a number' (New-Case -Gates @(5)) 'Gates item 1')
        (New-Refusal 'a gate name that is none of the eight' (New-Case -Gates @('scan', 'CANARY-STAGE')) 'Gates item 2')
        (New-Refusal 'a gate name in another letter case' (New-Case -Gates @('Scan')) 'Gates item 1')
        (New-Refusal 'a gate name that is null' (New-Case -Gates @($null)) 'Gates item 1')
    )

    $script:AcceptedList = [System.Collections.ArrayList]::new()
    [void]$script:AcceptedList.Add((New-Mod))
    $script:AcceptedGeneric = [System.Collections.Generic.List[object]]::new()
    $script:AcceptedGeneric.Add(@{ workload = 'web'; rto = '30m' })
    $script:AcceptedRow = @(
        @{ Name = 'a module with no findings member'; Case = (New-Case -StageResults @((Edit-Mod (New-Mod) -Remove 'findings'))) }
        @{ Name = 'a module whose findings member is null'; Case = (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ findings = $null }))) }
        @{ Name = 'Recommended, Weights, Gates and Measurements that are null'; Case = (New-Case -Recommended $null -Weights $null -Gates $null -Measurements $null) }
        @{ Name = 'a stage score item that is no corroboration module and holds nothing valid'; Case = (New-Case -StageResults @((New-Mod), @{ stage = 'score'; module = @{ id = 'CANARY ID' }; mode = 5; coverage = 'x'; findings = 7 })) }
        @{ Name = 'a corroboration module with no mode and no required flag'; Case = (New-Case -StageResults @((New-Mod), @{ stage = 'score'; module = @{ id = 'wara-benchmark' }; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() })) }
        @{ Name = 'lists that are an ArrayList and a generic List'; Case = (New-Case -StageResults $script:AcceptedList -Targets $script:AcceptedGeneric -Gates ([System.Collections.ArrayList]@('scan'))) }
        @{ Name = 'members that the engine does not know, in every item'; Case = (New-Case -StageResults @((Edit-Mod (New-Mod) -Set @{ evidence = 'live'; description = 'text' })) -Targets @(@{ workload = 'web'; rto = '30m'; policies = @(@{ name = 'x' }) })) }
        @{ Name = 'a target row with two null metrics and one with no workload'; Case = (New-Case -Targets @(@{ workload = 'web'; rto = $null; rpo = $null }, @{ rpo = '1h' })) }
        @{ Name = 'a workload label of exactly 128 characters'; Case = (New-Case -Targets @(@{ workload = ('c' * 128); rto = '30m' })) }
        @{ Name = 'a workload label with a colon and a space'; Case = (New-Case -Targets @(@{ workload = 'a b:c'; rto = '30m' })) }
        @{ Name = 'Weights as a custom object'; Case = (New-Case -Weights ([pscustomobject]@{ 'canary-scan' = 2 })) }
        @{ Name = 'Weights as an ordered dictionary with the weight 0 and a fraction'; Case = (New-Case -Weights ([ordered]@{ 'canary-scan' = 0.5; 'other-one' = 0 })) }
        @{ Name = 'a module id of exactly 64 characters'; Case = (New-Case -StageResults @((New-Mod -Id ('a' * 64)))) }
        @{ Name = 'a weight that is a decimal'; Case = (New-Case -Weights @{ 'canary-scan' = [decimal]2 }) }
        @{ Name = 'a weight that is a single'; Case = (New-Case -Weights @{ 'canary-scan' = [single]2 }) }
        @{ Name = 'a weight that is an int16'; Case = (New-Case -Weights @{ 'canary-scan' = [int16]2 }) }
        @{ Name = 'a weight that is a byte'; Case = (New-Case -Weights @{ 'canary-scan' = [byte]2 }) }
        @{ Name = 'a weight that is a long'; Case = (New-Case -Weights @{ 'canary-scan' = [long]2 }) }
        @{ Name = 'a recommended row with no weight member'; Case = (New-Case -Recommended @((New-Recommendation))) }
        @{ Name = 'a stage that is repeated in Gates'; Case = (New-Case -Gates @('scan', 'scan')) }
        @{ Name = 'a scan result: an engine id and no stage'; Case = (New-Case -StageResults @(@{ engine = @{ id = 'canary-scan' }; mode = 'advisory'; required = $false; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() })) }
    )
    $script:ShapeCase = @('s04-missed-rto-cap', 's09-required-incomplete', 's15-missed-and-unknown')
    $script:ShapeName = @('hashtable', 'ordered', 'object', 'dictionary', 'json')
    $script:ShapeRow = foreach ($case in $script:ShapeCase) { foreach ($shape in $script:ShapeName) { @{ Case = $case; Shape = $shape } } }
    $script:CultureRow = @(@{ Culture = 'de-DE' }, @{ Culture = 'tr-TR' }, @{ Culture = 'lt-LT' })

    # The builders are for the rows only: they are taken away, so that no other file of a run in one process meets a name of this one.
    Remove-Item -Path 'Function:\New-Mod', 'Function:\Edit-Mod', 'Function:\New-Case', 'Function:\New-Row', 'Function:\New-Measurement', 'Function:\New-Refusal', 'Function:\New-Recommendation' -ErrorAction SilentlyContinue
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreV2Module
    $script:ModulePath = Get-ScoreV2ModulePath
    $script:CultureCase = @('s04-missed-rto-cap', 's07-rounding-midpoint-even', 's09-required-incomplete', 's11-self-reported-ignored', 's14-severity-table', 's15-missed-and-unknown')

    function Get-ScoreFailure {
        # The error record that a call throws, or $null when it returns.
        param([Parameter(Mandatory)][hashtable]$Case)
        $caught = $null
        try { [void](Get-ScoreV2 @Case) }
        catch { $caught = $_ }
        $caught
    }

    function Invoke-ScoreChild {
        # A command in a new pwsh with nothing preloaded: its output as one text and its exit code.
        param([Parameter(Mandatory)][string]$Code)
        $exe = (Get-Process -Id $PID).Path
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes('$ProgressPreference = ''SilentlyContinue''' + "`n" + $Code))
        $output = & $exe -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $encoded 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = (@($output | ForEach-Object { "$_" }) -join "`n") }
    }

    function ConvertTo-ScoreQuoted {
        param([Parameter(Mandatory)][string]$Text)
        "'" + $Text.Replace("'", "''") + "'"
    }
}

AfterAll { Remove-ScoreV2Module -State $script:Import }

Describe 'InvalidScoreInput: what the engine refuses.' {
    It 'refuses <Name> with the error InvalidScoreInput that names <Where> and never repeats an id or a value' -ForEach $script:RefusalRow {
        $failure = Get-ScoreFailure -Case $Case
        $failure | Should -Not -BeNullOrEmpty -Because 'the input is invalid and must not give a result'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'InvalidScoreInput'
        $failure.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::InvalidData)
        $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
        $failure.TargetObject | Should -BeNullOrEmpty
        $failure.Exception.Message | Should -BeLike "*$Where*"
        if ($Member.Length -gt 0) { $failure.Exception.Message | Should -BeLike "*'$Member'*" }
        $failure.Exception.Message | Should -Not -Match 'canary'
    }
}

Describe 'InvalidScoreInput: what the engine accepts.' {
    It 'accepts <Name> and gives a result of the version 2.0' -ForEach $script:AcceptedRow {
        $result = Get-ScoreV2 @Case
        $result.scoreVersion | Should -BeExactly '2.0'
        $result.overallResult | Should -BeIn @('pass', 'partial', 'fail')
    }

    It 'reads a module without a findings member as a module without findings, as Get-StageGateOutcome does: the score 1' {
        $module = New-ScoreModule -Stage 'scan' -Id 'malware-scan'
        $module.Remove('findings')
        (Get-ScoreComponentOf -Result (Invoke-ScoreV2 -Result @($module)) -Dimension 'securityHealth' -Id 'malware-scan').score | Should -Be 1
    }
}

Describe 'the shapes of the input.' {
    It 'gives the same result for the case <Case> when every record and list is a <Shape>' -ForEach $script:ShapeRow {
        $tree = Read-ScoreFixture -Name $Case -Kind input -As text
        $plain = Get-ScoreV2Argument -Case $tree
        $expected = ConvertTo-ScoreTree -InputObject (Get-ScoreV2 @plain)
        $shaped = @{}
        foreach ($name in @($plain.Keys)) { $shaped[$name] = ConvertTo-ScoreShape -Value $plain[$name] -Shape $Shape }
        $actual = ConvertTo-ScoreTree -InputObject (Get-ScoreV2 @shaped)
        @(Compare-ScoreTree -Expected $expected -Actual $actual).Count | Should -Be 0 -Because ((Compare-ScoreTree -Expected $expected -Actual $actual) -join '; ')
    }

    It 'does not change its input: the arguments are the same text before and after the call' {
        $tree = Read-ScoreFixture -Name 's15-missed-and-unknown' -Kind input -As text
        $plain = Get-ScoreV2Argument -Case $tree
        $before = ConvertTo-Json -InputObject $plain -Depth 30 -Compress
        [void](Get-ScoreV2 @plain)
        (ConvertTo-Json -InputObject $plain -Depth 30 -Compress) | Should -BeExactly $before
    }

    It 'carries nothing from one call to the next: a call between two equal calls changes neither of them' {
        $first = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name 's15-missed-and-unknown' -Kind input -As text)
        $other = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name 's09-required-incomplete' -Kind input -As text)
        $one = ConvertTo-Json -InputObject (Get-ScoreV2 @first) -Depth 30 -Compress
        [void](Get-ScoreV2 @other)
        $two = ConvertTo-Json -InputObject (Get-ScoreV2 @first) -Depth 30 -Compress
        $two | Should -BeExactly $one
    }

    It 'gives the same result under the culture <Culture> for the six cases that hold numbers, sorts and reasons' -ForEach $script:CultureRow {
        $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $differences = [System.Collections.Generic.List[string]]::new()
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo($Culture)
            foreach ($name in $script:CultureCase) {
                $argument = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name $name -Kind input -As text)
                $expected = Read-ScoreJsonText -Text (Remove-ScoreDerivation -Json ([System.IO.File]::ReadAllText((Get-ScoreFixturePath -Name $name -Kind expected))))
                foreach ($line in @(Compare-ScoreTree -Expected $expected -Actual (ConvertTo-ScoreTree -InputObject (Get-ScoreV2 @argument)))) { $differences.Add("$name $line") }
            }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
        $differences.Count | Should -Be 0 -Because ($differences -join '; ')
    }
}

Describe 'the module contract.' {
    It 'exports exactly the function Get-ScoreV2 and nothing else' {
        $module = Get-Module -Name 'ScoreV2'
        $module | Should -Not -BeNullOrEmpty
        ($module.ExportedCommands.Keys | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'Get-ScoreV2'
        $module.ExportedVariables.Count | Should -Be 0
        $module.ExportedAliases.Count | Should -Be 0
    }

    It 'has the parameters of the interface: StageResults, Measurements and Targets are mandatory, Recommended, Weights and Gates are optional, and all six are of the type object' {
        $command = Get-Command -Name 'Get-ScoreV2' -Module 'ScoreV2'
        $command.CmdletBinding | Should -BeTrue
        $command.OutputType.Type.Name | Should -Contain 'PSObject'
        $wanted = [ordered]@{ StageResults = $true; Measurements = $true; Targets = $true; Recommended = $false; Weights = $false; Gates = $false }
        foreach ($name in $wanted.Keys) {
            $parameter = $command.Parameters[$name]
            $parameter | Should -Not -BeNullOrEmpty -Because "the parameter $name"
            $parameter.ParameterType | Should -Be ([object]) -Because "the parameter $name"
            $parameter.Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -Be $wanted[$name] -Because "the parameter $name"
        }
        @($command.Parameters.Keys | Where-Object { $_ -cnotin $wanted.Keys -and $_ -cnotin [System.Management.Automation.Cmdlet]::CommonParameters -and $_ -cnotin [System.Management.Automation.Cmdlet]::OptionalCommonParameters }).Count | Should -Be 0
    }

    It 'starts with the version requirement and strict mode, is plain ASCII, and gives every function CmdletBinding' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $ast.ScriptRequirements.RequiredPSVersion | Should -Be ([version]'7.4')
        $statement = $ast.EndBlock.Statements | Select-Object -First 1
        $statement.Extent.Text | Should -BeExactly 'Set-StrictMode -Version Latest'
        $bytes = [System.IO.File]::ReadAllBytes($script:ModulePath)
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        $functions = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 20
        foreach ($function in $functions) {
            $block = $function.Body.ParamBlock
            $count = 0
            if ($null -ne $block) { $count = @($block.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' }).Count }
            $count | Should -Be 1 -Because "the function $($function.Name)"
        }
    }

    It 'holds the constants of definition.json: the version, the weights, the stage map, the stage order, the threshold, the grades, the cap, the decimals, the rounding, the limit, the reason codes and the corroboration modules' {
        $difference = @(Get-ScoreConstantDifference -Definition (Read-ScoreDefinition) -Module (Get-Module -Name 'ScoreV2'))
        $difference.Count | Should -Be 0 -Because ($difference -join '; ')
    }

    It 'has a comparison that can fail: a definition that differs in <Title> is told apart from the constants' -ForEach @(
        @{ Title = 'the version'; Set = @{ 'version' = '2.1' } }
        @{ Title = 'a dimension weight'; Set = @{ 'dimensionWeights.recoveryHealth' = 0.35 } }
        @{ Title = 'the dimension of a stage'; Set = @{ 'stageDimension.deploy' = 'dataHealth' } }
        @{ Title = 'the pass threshold'; Set = @{ 'passThreshold' = 75 } }
        @{ Title = 'the start of a grade'; Set = @{ 'grades.1.from' = 80 } }
        @{ Title = 'the cap'; Set = @{ 'recoveryCap' = 0.6 } }
        @{ Title = 'the decimals of a dimension'; Set = @{ 'dimensionDecimals' = 3 } }
        @{ Title = 'the decimals of the overall'; Set = @{ 'overallDecimals' = 2 } }
        @{ Title = 'the rounding'; Set = @{ 'rounding' = 'AwayFromZero' } }
        @{ Title = 'the limit of the reasons'; Set = @{ 'reasonLimit' = 24 } }
        @{ Title = 'a reason code'; Set = @{ 'reasonCodes.9' = 'below-the-threshold' } }
        @{ Title = 'a corroboration module'; Set = @{ 'corroborationModules.0' = 'wara-collector' } }
    ) {
        $definition = Read-ScoreDefinition
        [void](Edit-ScoreTree -Tree $definition -Set $Set)
        $difference = @(Get-ScoreConstantDifference -Definition $definition -Module (Get-Module -Name 'ScoreV2'))
        $difference.Count | Should -BeGreaterThan 0 -Because "the comparison has to see $Title"
    }

    It 'reads the words of the measured-recovery object and the module id grammar of the stage-result contract: the metrics, the verdicts, the reasons of an unknown row, the label rules and the token' {
        $c204 = Read-ScoreJsonText -Text (Get-ScoreC204SchemaText)
        $row = $c204['$defs']['row']['properties']
        $module = Get-Module -Name 'ScoreV2'
        $read = { param($name) Get-Variable -Name $name -Scope Script -ValueOnly }
        $reason = & $module $read 'ComparisonReason'
        $reason.Count | Should -Be $row['reason']['enum'].Count
        foreach ($word in $row['reason']['enum']) { $reason.Contains($word) | Should -BeTrue -Because "the reason $word" }
        $verdict = & $module $read 'VerdictSet'
        $verdict.Count | Should -Be $row['verdict']['enum'].Count
        foreach ($word in $row['verdict']['enum']) { $verdict.Contains($word) | Should -BeTrue -Because "the verdict $word" }
        $metric = & $module $read 'MetricSet'
        $metric.Count | Should -Be $row['metric']['enum'].Count
        foreach ($word in $row['metric']['enum']) { $metric.Contains($word) | Should -BeTrue -Because "the metric $word" }
        (& $module $read 'NotMeasured') | Should -BeIn $row['reason']['enum']
        (& $module $read 'MaxLabelLength') | Should -Be $c204['$defs']['workload']['maxLength']
        $c204['$defs']['workload']['pattern'] | Should -BeExactly '^[^/]+\z'
        $c201 = Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-module-result.schema.json')))
        $token = ([string]$c201['$defs']['token']['pattern']).Replace('^', '').Replace('(?![\s\S])', '')
        $own = ([string](& $module $read 'ModuleIdPattern')).Replace('\A', '').Replace('\z', '')
        $own | Should -BeExactly $token
    }
}

Describe 'the purity of the engine.' {
    It 'reads no clock, no file, no network, no environment, no randomness and no Azure, writes nothing to the host and sorts with no culture: nothing of the kind is in the file' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $forbiddenCommand = @(
            'Invoke-ScanAzRest', 'az', 'Get-Date', 'Get-Random', 'Start-Sleep', 'Write-Host', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Out-File', 'Set-Content', 'Add-Content', 'Get-Content'
            'New-Item', 'Remove-Item', 'Copy-Item', 'Test-Path', 'Get-ChildItem', 'Invoke-Expression', 'Start-Process', 'Invoke-Command', 'Get-Process', 'Measure-Object', 'Sort-Object', 'Group-Object'
        )
        $forbiddenType = @('datetime', 'System.DateTime', 'datetimeoffset', 'System.DateTimeOffset', 'environment', 'System.Environment', 'random', 'System.Random', 'guid', 'System.Guid', 'console', 'System.Console')
        $found = [System.Collections.Generic.List[string]]::new()
        foreach ($node in $ast.FindAll({ param($item) $item -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $node.GetCommandName()
            if ($null -ne $name -and $name -in $forbiddenCommand) { $found.Add("command $name") }
        }
        foreach ($node in $ast.FindAll({ param($item) $item -is [System.Management.Automation.Language.MemberExpressionAst] }, $true)) {
            if ($node.Expression -isnot [System.Management.Automation.Language.TypeExpressionAst]) { continue }
            $type = $node.Expression.TypeName.FullName
            if ($type -in $forbiddenType -or $type -like 'System.IO.*' -or $type -like 'IO.*' -or $type -like 'System.Net.*' -or $type -like 'System.Diagnostics.*' -or $type -like 'System.Threading.*') { $found.Add("type $type") }
        }
        foreach ($node in $ast.FindAll({ param($item) $item -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
            if ($node.VariablePath.DriveName -ceq 'env') { $found.Add("variable env:$($node.VariablePath.UserPath)") }
        }
        $found.Count | Should -Be 0 -Because ($found -join '; ')
    }

    It 'calls none of the commands that would read a clock, a file or Azure, or write to the host, while it scores the sixteen cases' {
        $forbidden = @('Invoke-ScanAzRest', 'Get-Date', 'Get-Random', 'Start-Sleep', 'Write-Host', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Out-File', 'Set-Content', 'Add-Content', 'Get-Content', 'New-Item', 'Test-Path', 'Get-ChildItem', 'Invoke-Expression', 'Start-Process')
        foreach ($name in $forbidden) { Mock -CommandName $name -ModuleName 'ScoreV2' -MockWith { throw 'the engine called a command that it must not call' } }
        foreach ($case in $script:ScoreCaseName) {
            $argument = Get-ScoreV2Argument -Case (Read-ScoreFixture -Name $case -Kind input -As text)
            { [void](Get-ScoreV2 @argument) } | Should -Not -Throw -Because $case
        }
        foreach ($name in $forbidden) { Should -Invoke -CommandName $name -ModuleName 'ScoreV2' -Times 0 -Exactly }
    }
}

Describe 'the sibling module that the engine reuses.' {
    BeforeAll {
        $script:AlonePath = Join-Path $TestDrive 'alone'
        $script:TogetherPath = Join-Path $TestDrive 'together'
        [void](New-Item -ItemType Directory -Path $script:AlonePath, $script:TogetherPath)
        Copy-Item -LiteralPath $script:ModulePath -Destination (Join-Path $script:AlonePath 'ScoreV2.psm1')
        Copy-Item -LiteralPath $script:ModulePath -Destination (Join-Path $script:TogetherPath 'ScoreV2.psm1')
        # A stand-in for the sibling: the two helpers with answers that no real result gives, so that a score that holds them proves that the engine called the helpers.
        Set-Content -LiteralPath (Join-Path $script:TogetherPath 'ScanEngine.Common.psm1') -Encoding ascii -Value @(
            'function Get-DerivedEngineScore { param($Finding) 0.25 }'
            'function Get-CoverageFactor { param($Coverage) 1.0 }'
            'Export-ModuleMember -Function Get-DerivedEngineScore, Get-CoverageFactor'
        )
    }

    It 'fails to load from a folder that has no sibling when nothing is loaded, and names the file that is missing' {
        $child = Invoke-ScoreChild -Code ("`$ErrorActionPreference = 'Stop'`ntry { Import-Module -Name $(ConvertTo-ScoreQuoted (Join-Path $script:AlonePath 'ScoreV2.psm1')); 'RESULT=IMPORTED' } catch { 'RESULT=FAILED ' + `$_.Exception.Message }")
        $child.Text | Should -BeLike '*RESULT=FAILED*'
        $child.Text | Should -BeLike '*ScanEngine.Common.psm1*'
    }

    It 'loads the sibling that is next to it when nothing is loaded, and takes the two scores from its helpers and from nowhere else' {
        $code = @(
            "`$ErrorActionPreference = 'Stop'"
            "Import-Module -Name $(ConvertTo-ScoreQuoted (Join-Path $script:TogetherPath 'ScoreV2.psm1'))"
            "`$module = @{ stage = 'scan'; module = @{ id = 'stand-in' }; mode = 'advisory'; required = `$false; coverage = @{ state = 'complete'; fraction = 1 }; findings = @() }"
            "`$result = Get-ScoreV2 -StageResults @(`$module) -Measurements `$null -Targets @()"
            "'RESULT=' + `$result.securityHealth"
        ) -join "`n"
        $child = Invoke-ScoreChild -Code $code
        $child.Text | Should -BeLike '*RESULT=0.25*'
    }

    It 'finds the two helpers through the caller when the caller has loaded them: the module under test works from any folder' {
        $code = @(
            "`$ErrorActionPreference = 'Stop'"
            "Import-Module -Name $(ConvertTo-ScoreQuoted (Get-ScoreSiblingPath))"
            "Import-Module -Name $(ConvertTo-ScoreQuoted $script:ModulePath)"
            "`$result = Get-ScoreV2 -StageResults @() -Measurements `$null -Targets @()"
            "'RESULT=' + `$result.scoreVersion"
        ) -join "`n"
        $child = Invoke-ScoreChild -Code $code
        $child.Text | Should -BeLike '*RESULT=2.0*'
    }
}
