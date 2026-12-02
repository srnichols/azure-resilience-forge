#Requires -Version 7.4
#Requires -Modules Pester

# The sample data of the demo results source (src/control-plane/src/Forge.ControlPlane/Catalog/demo-results). The files
# are hand-written, the control plane is their only source and no sync applies to them. What they guard: each file parses and says in its
# description that it is sample data, every value comes from a closed vocabulary of the contracts (typed here as the contracts say them, not
# read back from the code that serves the samples), the two posture measurement names are the two canonical names of the measurement
# table (canonical-registry.json), the posture count of each sample drill equals the number of sample items of its CELL that were never proven, and
# nothing in a sample looks like a real subscription, tenant, host or secret. That every sample drill is a drill that the demo scenarios
# seed is checked by a .NET test, which reads both (StageResultsServiceTests).

BeforeDiscovery {
    $script:SampleFileName = @('stage-drills.json', 'protected-items.json', 'protection-posture.json')
}

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:folder = Join-Path $script:repoRoot 'src' 'control-plane' 'src' 'Forge.ControlPlane' 'Catalog' 'demo-results'

    function Read-Sample {
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:folder $Name))
        [pscustomobject]@{ Text = $text; Json = ConvertFrom-Json -InputObject $text -Depth 20 -NoEnumerate }
    }

    $script:stages = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
    $script:modes = @('gate', 'advisory')
    $script:coverageStates = @('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')
    $script:overallResults = @('pass', 'partial', 'fail', 'error')
    $script:verdicts = @('met', 'missed', 'unknown')
    $script:bases = @('rto-app', 'rto-data', 'rpo')
    $script:sources = @('platform', 'in-guest', 'forge-timer', 'estimate', 'none')
    $script:confidences = @('high', 'medium', 'low', 'none')
    $script:bounds = @('exact', 'lower-bound', 'none')
    $script:reasons = @('not-measured', 'no-target', 'estimate', 'lower-bound', 'clock-order', 'invalid-target')
    $script:itemStates = @('proven', 'failing', 'partial', 'never-proven')
    $script:severities = @('critical', 'high', 'medium', 'low', 'info')
    $script:gateDecisions = @('pass', 'warn', 'block')
    $script:token = '^[a-z0-9][a-z0-9-]{0,63}$'
    $script:postureNames = @('posture.items.protected', 'posture.items.neverdrilled')
    $script:drills = (Read-Sample -Name 'stage-drills.json').Json.drills
    $script:items = (Read-Sample -Name 'protected-items.json').Json.items
    $script:postures = (Read-Sample -Name 'protection-posture.json').Json.postures
}

Describe 'Demo samples - the files' {

    # The list of files is built in BeforeDiscovery; this asserts how many there are, so an empty list fails here instead of passing nothing.
    It 'discovers the <Count> sample files' -ForEach @(@{ Count = $script:SampleFileName.Count }) {
        $Count | Should -Be 3
    }

    It 'has <_> that parses and says that it is sample data' -ForEach $script:SampleFileName {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:folder $_))

        { ConvertFrom-Json -InputObject $text -Depth 20 } | Should -Not -Throw
        (ConvertFrom-Json -InputObject $text -Depth 20).description | Should -Match 'sample'
    }

    It 'holds exactly the three sample files' {
        @(Get-ChildItem -LiteralPath $script:folder -File | Select-Object -ExpandProperty Name | Sort-Object) | Should -Be @('protected-items.json', 'protection-posture.json', 'stage-drills.json')
    }

    It 'holds nothing that looks like a subscription or tenant id, a host name, an address or a secret' -ForEach $script:SampleFileName {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:folder $_))

        $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        $text | Should -Not -Match '(?i)https?://|\.azure\.|\.windows\.net|\.microsoft\.com'
        $text | Should -Not -Match '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b'
        $text | Should -Not -Match '(?i)password|secret|token|sig=|AccountKey'
    }
}

Describe 'Demo samples - stage-drills.json' {

    It 'has drills with unique operation ids, token cell ids and a result of the contract' {
        $script:drills.Count | Should -BeGreaterThan 0
        @($script:drills | ForEach-Object { $_.operationId } | Sort-Object -Unique).Count | Should -Be $script:drills.Count
        foreach ($drill in $script:drills) {
            $drill.operationId | Should -Match '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'
            $drill.cellId | Should -Match '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'
            $drill.customerId | Should -Match '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'
            $drill.overallResult | Should -BeIn $script:overallResults
            $drill.completedDaysAgo | Should -BeGreaterThan 0
            $drill.score | Should -BeGreaterOrEqual 0
            $drill.score | Should -BeLessOrEqual 100
            $drill.scoreVersion | Should -Match '^[0-9]+\.[0-9]+$'
        }
    }

    It 'has measured objects that use only the closed lists, a reason exactly when the verdict is unknown, and bounded seconds' {
        foreach ($drill in $script:drills) {
            foreach ($measured in @($drill.rto, $drill.rpo)) {
                $measured.basis | Should -BeIn $script:bases
                $measured.verdict | Should -BeIn $script:verdicts
                $measured.source | Should -BeIn $script:sources
                $measured.confidence | Should -BeIn $script:confidences
                $measured.bound | Should -BeIn $script:bounds
                if ($measured.verdict -ceq 'unknown') { $measured.reason | Should -BeIn $script:reasons }
                else { $measured.PSObject.Properties['reason'] | Should -BeNullOrEmpty }
                foreach ($seconds in @($measured.valueSeconds, $measured.targetSeconds)) {
                    if ($null -ne $seconds) {
                        $seconds | Should -BeGreaterOrEqual 0 -Because 'seconds run from 0 to 31,622,400'
                        $seconds | Should -BeLessOrEqual 31622400 -Because 'seconds run from 0 to 31,622,400'
                    }
                }
                if ($measured.verdict -cin @('met', 'missed')) { $measured.valueSeconds | Should -Not -BeNullOrEmpty -Because 'a verdict of met or missed needs a measured value' }
            }
            $drill.rto.basis | Should -BeIn @('rto-app', 'rto-data')
            $drill.rpo.basis | Should -Be 'rpo'
        }
    }

    It 'has modules that use only the closed lists and token ids, each stage and id once in a drill' {
        foreach ($drill in $script:drills) {
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($module in $drill.modules) {
                $module.stage | Should -BeIn $script:stages
                $module.id | Should -Match $script:token
                $module.version | Should -Match '^[0-9]+\.[0-9]+(\.[0-9]+)?$'
                $module.mode | Should -BeIn $script:modes
                $module.required | Should -BeOfType [bool]
                $module.state | Should -BeIn $script:coverageStates
                $module.fraction | Should -BeGreaterOrEqual 0
                $module.fraction | Should -BeLessOrEqual 1
                if ($module.state -cne 'complete' -and $null -ne $module.PSObject.Properties['reason']) { $module.reason | Should -Match $script:token }
                foreach ($severity in $script:severities) { $module.findingCounts.$severity | Should -BeGreaterOrEqual 0 }
                $seen.Add("$($module.stage)/$($module.id)") | Should -BeTrue -Because "the module $($module.stage)/$($module.id) is listed once"
            }
        }
    }

    It 'has a recoverability-inventory entry of stage protect on every drill, with the two canonical posture names and no others' {
        foreach ($drill in $script:drills) {
            $inventory = @($drill.modules | Where-Object { $_.stage -ceq 'protect' -and $_.id -ceq 'recoverability-inventory' })
            $inventory.Count | Should -Be 1
            @($inventory[0].measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @($script:postureNames | Sort-Object)
            foreach ($measurement in $inventory[0].measurements) {
                $measurement.value | Should -BeGreaterOrEqual 0
                $measurement.value | Should -BeLessOrEqual 1000000
            }
            foreach ($module in @($drill.modules | Where-Object { $_ -ne $inventory[0] })) {
                $module.PSObject.Properties['measurements'] | Should -BeNullOrEmpty -Because 'only the inventory entry carries a measurement'
            }
        }
    }

    It 'names only measurement names that the canonical registry lists, and the two posture names' {
        $registry = Get-Content -LiteralPath (Join-Path $script:repoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Raw | ConvertFrom-Json -Depth 10
        $canonical = @($registry.measurements | ForEach-Object { $_.name })
        foreach ($name in $script:postureNames) { $canonical | Should -Contain $name }

        $models = Get-Content -LiteralPath (Join-Path $script:repoRoot 'src' 'control-plane' 'src' 'Forge.ControlPlane' 'Models' 'StageResultsModels.cs') -Raw
        foreach ($name in $script:postureNames) { $models | Should -Match ([regex]::Escape('"' + $name + '"')) }
        foreach ($drill in $script:drills) {
            foreach ($module in $drill.modules) {
                $property = $module.PSObject.Properties['measurements']
                if ($null -eq $property) { continue }
                foreach ($measurement in $property.Value) { $measurement.name | Should -BeIn $script:postureNames }
            }
        }
    }
}

Describe 'Demo samples - protected-items.json' {

    It 'has items with unique token ids, a state of the contract and a cell that has a sample drill' {
        $script:items.Count | Should -BeGreaterThan 0
        @($script:items | ForEach-Object { $_.id } | Sort-Object -Unique).Count | Should -Be $script:items.Count
        $cells = @($script:drills | ForEach-Object { $_.cellId })
        foreach ($item in $script:items) {
            $item.id | Should -Match $script:token
            $item.name | Should -Not -BeNullOrEmpty
            $item.state | Should -BeIn $script:itemStates
            $item.cellId | Should -BeIn $cells
            $item.customerId | Should -BeIn @($script:drills | Where-Object { $_.cellId -ceq $item.cellId } | ForEach-Object { $_.customerId })
        }
    }

    It 'has at least one item that was never proven, and a proven item says when it was last proven' {
        @($script:items | Where-Object { $_.state -ceq 'never-proven' }).Count | Should -BeGreaterThan 0
        foreach ($item in @($script:items | Where-Object { $_.state -ceq 'proven' })) { $item.lastProvenDaysAgo | Should -BeGreaterThan 0 }
        foreach ($item in @($script:items | Where-Object { $_.state -ceq 'never-proven' })) {
            $item.PSObject.Properties['lastProvenDaysAgo'] | Should -BeNullOrEmpty
            $item.PSObject.Properties['lastDrillId'] | Should -BeNullOrEmpty
        }
    }

    It 'agrees with the sample drills: the posture count of each drill is the number of never-proven items of its cell, and protected is the number of items of its cell' {
        foreach ($drill in $script:drills) {
            $inventory = @($drill.modules | Where-Object { $_.id -ceq 'recoverability-inventory' })[0]
            $forCell = @($script:items | Where-Object { $_.cellId -ceq $drill.cellId })
            $protected = @($inventory.measurements | Where-Object { $_.name -ceq 'posture.items.protected' })[0].value
            $never = @($inventory.measurements | Where-Object { $_.name -ceq 'posture.items.neverdrilled' })[0].value
            $never | Should -Be (@($forCell | Where-Object { $_.state -ceq 'never-proven' }).Count) -Because "the sample drill $($drill.operationId) of $($drill.cellId)"
            $protected | Should -Be ($forCell.Count) -Because "the sample drill $($drill.operationId) of $($drill.cellId)"
            $never | Should -BeLessOrEqual $protected
        }
    }
}

Describe 'Demo samples - protection-posture.json' {

    It 'has one posture for each cell of the sample drills, with the shape of the contract and capped lists' {
        @($script:postures | ForEach-Object { $_.cellId } | Sort-Object) | Should -Be @($script:drills | ForEach-Object { $_.cellId } | Sort-Object)
        foreach ($posture in $script:postures) {
            $posture.scope.subscriptionId | Should -Match '^sample'
            if ($null -ne $posture.scope.PSObject.Properties['vaultIds']) {
                foreach ($vaultId in $posture.scope.vaultIds) { $vaultId | Should -BeIn @($posture.vaults | ForEach-Object { $_.id }) -Because 'the scope names only vaults of the posture' }
            }
            $posture.checkedDaysAgo | Should -BeGreaterOrEqual 0
            $posture.baseline.id | Should -Match $script:token
            $posture.baseline.version | Should -Match '^[0-9]+\.[0-9]+\.[0-9]+$'
            @($posture.vaults).Count | Should -BeLessOrEqual 25
            @($posture.findings).Count | Should -BeLessOrEqual 25
            foreach ($vault in $posture.vaults) {
                $vault.id | Should -Match '^sample'
                foreach ($flag in 'immutability', 'resourceGuard', 'softDelete', 'cmk', 'publicAccess', 'privateEndpoint', 'crossRegionRestore', 'crossSubscriptionRestore') {
                    $vault.PSObject.Properties[$flag] | Should -Not -BeNullOrEmpty -Because "the vault has the member $flag, true, false or null"
                    if ($null -ne $vault.$flag) { $vault.$flag | Should -BeOfType [bool] }
                }
            }
            foreach ($finding in $posture.findings) {
                $finding.severity | Should -BeIn $script:severities
                $finding.title | Should -Not -BeNullOrEmpty
            }
            $posture.gate.decision | Should -BeIn $script:gateDecisions
            if ($posture.gate.decision -ceq 'pass') { @($posture.gate.reasons).Count | Should -Be 0 } else { @($posture.gate.reasons).Count | Should -BeGreaterThan 0 }
        }
    }

    It 'repeats the counts of the sample drill of its cell, so the demo shows one story' {
        foreach ($posture in $script:postures) {
            $drill = @($script:drills | Where-Object { $_.cellId -ceq $posture.cellId })[0]
            $inventory = @($drill.modules | Where-Object { $_.id -ceq 'recoverability-inventory' })[0]
            $posture.items.protected | Should -Be (@($inventory.measurements | Where-Object { $_.name -ceq 'posture.items.protected' })[0].value)
            $posture.items.neverDrilled | Should -Be (@($inventory.measurements | Where-Object { $_.name -ceq 'posture.items.neverdrilled' })[0].value)
            $posture.items.total | Should -Be (@($script:items | Where-Object { $_.cellId -ceq $posture.cellId }).Count)
        }
    }
}
