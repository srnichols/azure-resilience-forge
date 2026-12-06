#Requires -Version 7.4
#Requires -Modules Pester

# The data half of the coherence of the nine modules of the stage deploy. The default matrix is a committed PROPOSAL (status proposed, every cell
# off, none required) that the nine descriptors must equal cell by cell, and the plan snapshot is the rows of the nine modules for each of the five CELL types as Get-StagePlan.ps1 prints them. Each rule is a function of
# CoherenceDataSupport.ps1 that this file also runs on a made-up copy that breaks it. Both fixtures are written once, by hand, from the canonical text that the support prints: no test writes them.
# No test here reaches Azure or the network.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceDataSupport.ps1')
    $script:CellCase = foreach ($cellType in $script:CoherenceCellType) { @{ Cell = $cellType } }
    $script:ModuleCase = foreach ($moduleId in $script:CoherenceModuleId) { @{ Module = $moduleId } }
    $first = $script:CoherenceCellType[0]
    $script:MatrixDefect = @(
        @{ Defect = 'an extra member'; Word = 'members'; Mutate = { param($m) Add-Member -InputObject $m -NotePropertyName 'extra' -NotePropertyValue 1 } }
        @{ Defect = 'another decision'; Word = 'decision'; Mutate = { param($m) $m.decision = 'other-matrix' } }
        @{ Defect = 'a status that is neither proposed nor confirmed'; Word = 'status'; Mutate = { param($m) $m.status = 'draft' } }
        @{ Defect = 'a confirmed file without confirmedBy'; Word = 'confirmed-by'; Mutate = { param($m) $m.status = 'confirmed'; $m.confirmedBy = $null; $m.confirmedOn = '2026-11-20' } }
        @{ Defect = 'a confirmed file whose date is not yyyy-MM-dd'; Word = 'confirmed-on'; Mutate = { param($m) $m.status = 'confirmed'; $m.confirmedBy = 'owner'; $m.confirmedOn = '20.11.2026' } }
        @{ Defect = 'a proposed file that names who confirmed it'; Word = 'proposed-has-confirmed-by'; Mutate = { param($m) $m.status = 'proposed'; $m.confirmedBy = 'owner'; $m.confirmedOn = $null } }
        @{ Defect = 'a proposed file that holds a date'; Word = 'proposed-has-confirmed-on'; Mutate = { param($m) $m.status = 'proposed'; $m.confirmedBy = $null; $m.confirmedOn = '2026-11-20' } }
        @{ Defect = 'a module that is missing'; Word = 'module-set'; Mutate = { param($m) $m.modules.PSObject.Properties.Remove('avm-blocks') } }
        @{ Defect = 'a CELL type that is missing'; Word = 'cell-set:twin-stack'; Mutate = { param($m) $m.modules.'twin-stack'.PSObject.Properties.Remove('analytics') } }
        @{ Defect = 'a cell with another member'; Word = "cell-shape:twin-stack:$first"; Mutate = { param($m) Add-Member -InputObject $m.modules.'twin-stack'.($script:CoherenceCellType[0]) -NotePropertyName 'extra' -NotePropertyValue 1 } }
        @{ Defect = 'an enabled flag that is a text'; Word = "cell-enabled-type:twin-stack:$first"; Mutate = { param($m) $m.modules.'twin-stack'.($script:CoherenceCellType[0]).enabled = 'false' } }
        @{ Defect = 'a cell in mode gate'; Word = "cell-mode:twin-stack:$first"; Mutate = { param($m) $m.modules.'twin-stack'.($script:CoherenceCellType[0]).mode = 'gate' } }
        @{ Defect = 'a required cell'; Word = "cell-required:twin-stack:$first"; Mutate = { param($m) $m.modules.'twin-stack'.($script:CoherenceCellType[0]).required = $true } }
        @{ Defect = 'a preview module that is on'; Word = "off-module-on:confidential-twin:$first"; Mutate = { param($m) $m.modules.'confidential-twin'.($script:CoherenceCellType[0]).enabled = $true } }
        @{ Defect = 'a best-effort module that is on'; Word = "off-module-on:template-derive:$first"; Mutate = { param($m) $m.modules.'template-derive'.($script:CoherenceCellType[0]).enabled = $true } }
        @{ Defect = 'a cell that is on while the file is proposed'; Word = "proposed-cell-on:twin-stack:$first"; Mutate = { param($m) $m.status = 'proposed'; $m.confirmedBy = $null; $m.confirmedOn = $null; $m.modules.'twin-stack'.($script:CoherenceCellType[0]).enabled = $true } }
    )
    $script:SnapshotDefect = @(
        @{ Defect = 'a row that differs'; Word = "snapshot-row-differs:${first}:topology-reader"; Mutate = { param($s) Add-Member -InputObject $s.plans.($script:CoherenceCellType[0]).rows[0] -NotePropertyName 'extra' -NotePropertyValue 1 } }
        @{ Defect = 'a row that is missing'; Word = "snapshot-rows:$first"; Mutate = { param($s) $s.plans.($script:CoherenceCellType[0]).rows = @($s.plans.($script:CoherenceCellType[0]).rows | Select-Object -SkipLast 1) } }
        @{ Defect = 'two rows in the other order'; Word = "snapshot-rows:$first"; Mutate = { param($s) $r = @($s.plans.($script:CoherenceCellType[0]).rows); $s.plans.($script:CoherenceCellType[0]).rows = @($r[1], $r[0]) + @($r | Select-Object -Skip 2) } }
        @{ Defect = 'a CELL type that is missing'; Word = "snapshot-cell-missing:$first"; Mutate = { param($s) $s.plans.PSObject.Properties.Remove($script:CoherenceCellType[0]) } }
        @{ Defect = 'other stages around the rows'; Word = "snapshot-member-differs:${first}:stages"; Mutate = { param($s) $s.plans.($script:CoherenceCellType[0]).stages = @('protect') } }
        @{ Defect = 'another schema version'; Word = "snapshot-member-differs:${first}:schemaVersion"; Mutate = { param($s) $s.plans.($script:CoherenceCellType[0]).schemaVersion = 99 } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'CoherenceTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'CoherenceDataSupport.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:CoherenceRoot 'tests' 'twin-fidelity' '_common.ps1')
    Import-Module (Join-Path $script:CoherenceRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageProfile.psm1')
    $script:MatrixPath = Get-CoherencePath -Part @('tests', 'twin-fidelity', 'fixtures', 'coherence', 'default-matrix.json')
    $script:SnapshotPath = Get-CoherencePath -Part @('tests', 'twin-fidelity', 'fixtures', 'coherence', 'stage-plan-deploy.json')
    $script:MatrixText = [System.IO.File]::ReadAllText($script:MatrixPath)
    # The same file as a maintainer leaves it (confirmed, with who and when), so that no made-up matrix leans on the state that the committed file happens to be in.
    $script:ConfirmedMatrixText = & { $m = ConvertFrom-Json -InputObject $script:MatrixText -Depth 30; $m.status = 'confirmed'; $m.confirmedBy = 'owner'; $m.confirmedOn = '2026-11-20'; ConvertTo-Json -InputObject $m -Depth 30 }
    $script:SnapshotText = [System.IO.File]::ReadAllText($script:SnapshotPath)
    $script:DescriptorText = @{}
    foreach ($moduleId in $script:CoherenceModuleId) { $script:DescriptorText[$moduleId] = Read-CoherenceDescriptorText -Id $moduleId }
    # The problems of a rule as one text, so that a failure shows what was found and a test never pipes an empty list into Should.
    function Join-Problem { param([AllowNull()][AllowEmptyCollection()][object[]]$Problem) (@($Problem) -join ',') }
    function Copy-MatrixText {
        param([Parameter(Mandatory)][scriptblock]$Mutate, [string]$From = $script:MatrixText)
        $copy = ConvertFrom-Json -InputObject $From -Depth 30
        & $Mutate $copy
        ConvertTo-Json -InputObject $copy -Depth 30
    }
    function Copy-SnapshotObject {
        param([Parameter(Mandatory)][scriptblock]$Mutate)
        $copy = ConvertFrom-Json -InputObject $script:SnapshotText -Depth 30
        & $Mutate $copy
        $copy
    }
    # A scan for the commands that write a file: a command node, never a word of a comment or of a string (the files name the commands in their own help).
    function Get-WriteCall {
        param([Parameter(Mandatory)][string]$Text)
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $command = @('Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Copy-Item', 'Move-Item', 'Export-Csv', 'Export-Clixml')
        $hit = [System.Collections.Generic.List[string]]::new()
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            if ($command -contains $node.GetCommandName()) { $hit.Add($node.GetCommandName()) }
        }
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
            if ($node.Member.Extent.Text -cmatch '\A(WriteAll|AppendAll|Create|Delete|Move|Copy|Open)') { $hit.Add([string]$node.Member.Extent.Text) }
        }
        [string[]]$hit.ToArray()
    }
    $script:RealSnapshot = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (Get-CoherenceSnapshot) -Depth 30) -Depth 30
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:CoherenceRoot
}

Describe 'the default matrix' {
    It 'the committed file has the closed members and breaks no rule of the table (a proposal until a maintainer confirms it)' {
        Join-Problem (Get-CoherenceMatrixProblem -Text $script:MatrixText) | Should -BeExactly ''
    }
    It 'has the nine modules of the group, each with the five CELL types and the three members of a cell' {
        $matrix = ConvertFrom-Json -InputObject $script:MatrixText -Depth 30
        (Join-Problem @($matrix.modules.PSObject.Properties.Name)) | Should -BeExactly (Join-Problem $script:CoherenceModuleId)
        foreach ($module in @($matrix.modules.PSObject.Properties)) {
            (Join-Problem @($module.Value.PSObject.Properties.Name)) | Should -BeExactly (Join-Problem $script:CoherenceCellType) -Because $module.Name
        }
    }
    It 'equals the defaults of the nine descriptors cell by cell' {
        Join-Problem (Get-CoherenceDescriptorMatrixProblem -MatrixText $script:MatrixText -DescriptorText $script:DescriptorText) | Should -BeExactly ''
    }
    It 'is the matrix that the generator builds from the descriptors, as the same text but for the status and the confirmation that a maintainer sets, so that a default is changed in the descriptors and in the file together' {
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $script:MatrixText) | Should -BeExactly ''
        $held = ConvertFrom-Json -InputObject $script:MatrixText -Depth 30
        $generated = New-CoherenceMatrix
        foreach ($member in @('status', 'confirmedBy', 'confirmedOn')) { $generated[$member] = $held.$member }
        (ConvertTo-CoherenceCanonicalText -Value $held) | Should -BeExactly (ConvertTo-CoherenceCanonicalText -Value $generated)
    }
    It 'compares the text with the generator apart from the maintainer''s members only: a confirmed copy is the same text, a copy with a default, a mode, a member or a cell changed is not, and a text that is no matrix is named' {
        $confirmed = ConvertTo-CoherenceMatrixText -Matrix (& { $m = New-CoherenceMatrix; $m['status'] = 'confirmed'; $m['confirmedBy'] = 'owner'; $m['confirmedOn'] = '2026-11-20'; $m })
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $confirmed) | Should -BeExactly ''
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $confirmed.Replace("`n", "`r`n")) | Should -BeExactly ''
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $confirmed.Replace('"enabled": false', '"enabled": true')) | Should -BeExactly 'matrix-text-differs'
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $confirmed.Replace('"mode": "advisory"', '"mode": "gate"')) | Should -BeExactly 'matrix-text-differs'
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $confirmed.Replace('"decision": "default-matrix"', '"decision": "other-matrix"')) | Should -BeExactly 'matrix-text-differs'
        Join-Problem (Get-CoherenceMatrixTextProblem -Text $confirmed.Replace('"confirmedBy": "owner"', '"confirmedBy": "owner", "extra": 1')) | Should -BeExactly 'matrix-text-differs'
        Join-Problem (Get-CoherenceMatrixTextProblem -Text '{ not json') | Should -BeExactly 'not-json'
        Join-Problem (Get-CoherenceMatrixTextProblem -Text '[1]') | Should -BeExactly 'not-an-object'
    }
    It 'switches nothing on for <Cell> while the file is a proposal (the three preview or best-effort modules never), requires no module and keeps every mode advisory in either state' -ForEach $script:CellCase {
        $matrix = ConvertFrom-Json -InputObject $script:MatrixText -Depth 30
        foreach ($module in @($matrix.modules.PSObject.Properties)) {
            $entry = $module.Value.$Cell
            if ($matrix.status -ceq 'proposed' -or $script:CoherenceOffId -ccontains $module.Name) { $entry.enabled | Should -BeFalse -Because $module.Name }
            $entry.required | Should -BeFalse -Because $module.Name
            $entry.mode | Should -BeExactly 'advisory' -Because $module.Name
        }
    }
    It 'refuses a made-up matrix with <Defect>: the rule names <Word>, from the proposal and from the file as a maintainer leaves it' -ForEach $script:MatrixDefect {
        foreach ($from in @($script:MatrixText, $script:ConfirmedMatrixText)) {
            $made = @(Get-CoherenceMatrixProblem -Text (Copy-MatrixText -From $from -Mutate $Mutate))
            ($made -ccontains $Word) | Should -BeTrue -Because (Join-Problem $made)
        }
        $real = @(Get-CoherenceMatrixProblem -Text $script:MatrixText)
        ($real -ccontains $Word) | Should -BeFalse
    }
    It 'refuses a text that is not JSON, and a JSON text that is not an object (an array, a scalar included)' {
        Join-Problem (Get-CoherenceMatrixProblem -Text '{ not json') | Should -BeExactly 'not-json'
        Join-Problem (Get-CoherenceMatrixProblem -Text '[1]') | Should -BeExactly 'not-an-object'
        Join-Problem (Get-CoherenceMatrixProblem -Text '7') | Should -BeExactly 'not-an-object'
        Join-Problem (Get-CoherenceMatrixProblem -Text '"text"') | Should -BeExactly 'not-an-object'
    }
    It 'accepts a confirmed matrix that names who confirmed it and when, so that confirming the matrix later needs no change of the rule' {
        $text = Copy-MatrixText -Mutate { param($m) $m.status = 'confirmed'; $m.confirmedBy = 'owner'; $m.confirmedOn = '2026-11-20'; $m.modules.'twin-stack'.($script:CoherenceCellType[0]).enabled = $true }
        Join-Problem (Get-CoherenceMatrixProblem -Text $text) | Should -BeExactly ''
    }
    It 'refuses a descriptor whose default is not the matrix: <Module> with its first cell switched over' -ForEach $script:ModuleCase {
        $text = Copy-CoherenceDescriptorText -Id $Module -Mutate { param($d) $cell = $d.defaults.byCellType.($script:CoherenceCellType[0]); $cell.enabled = -not $cell.enabled }
        $made = @{} + $script:DescriptorText
        $made[$Module] = $text
        $problem = @(Get-CoherenceDescriptorMatrixProblem -MatrixText $script:MatrixText -DescriptorText $made)
        (Join-Problem $problem) | Should -BeExactly ('cell-differs:{0}:{1}:enabled' -f $Module, $script:CoherenceCellType[0])
    }
    It 'refuses a descriptor whose mode and whose required flag differ from the matrix' {
        $text = Copy-CoherenceDescriptorText -Id 'drift-engine' -Mutate { param($d) $d.defaults.byCellType.($script:CoherenceCellType[1]).mode = 'gate'; $d.defaults.byCellType.($script:CoherenceCellType[1]).required = $true }
        $made = @{} + $script:DescriptorText
        $made['drift-engine'] = $text
        $problem = @(Get-CoherenceDescriptorMatrixProblem -MatrixText $script:MatrixText -DescriptorText $made)
        ($problem -ccontains ('cell-differs:drift-engine:{0}:mode' -f $script:CoherenceCellType[1])) | Should -BeTrue -Because (Join-Problem $problem)
        ($problem -ccontains ('cell-differs:drift-engine:{0}:required' -f $script:CoherenceCellType[1])) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'reads the preview rule from the descriptors too: the preview and best-effort modules are off and no module is required in any CELL type' {
        foreach ($moduleId in $script:CoherenceModuleId) {
            $byCellType = (ConvertFrom-Json -InputObject $script:DescriptorText[$moduleId] -Depth 30).defaults.byCellType
            foreach ($cellType in $script:CoherenceCellType) {
                $cell = $byCellType.$cellType
                $cell.required | Should -BeFalse -Because "$moduleId $cellType"
                if ($script:CoherenceOffId -ccontains $moduleId) { $cell.enabled | Should -BeFalse -Because "$moduleId $cellType" }
            }
        }
    }
}

Describe 'the plan snapshot of the stage deploy' {
    It 'the committed file holds the nine rows of the modules, in the order of the chain, for each of the five CELL types' {
        $snapshot = ConvertFrom-Json -InputObject $script:SnapshotText -Depth 30
        $snapshot.stage | Should -BeExactly 'deploy'
        (Join-Problem @($snapshot.plans.PSObject.Properties.Name)) | Should -BeExactly (Join-Problem $script:CoherenceCellType)
        foreach ($cellType in $script:CoherenceCellType) {
            (Join-Problem @($snapshot.plans.$cellType.rows | ForEach-Object { $_.id })) | Should -BeExactly (Join-Problem $script:CoherenceModuleId) -Because $cellType
        }
    }
    It 'holds no prose of estimatedCost.notes, which is rewritten with the measured cost when a descriptor becomes available' {
        $script:SnapshotText | Should -Not -Match '"notes"'
    }
    It 'equals the rows of the nine modules of the real plan of <Cell>, member by member' -ForEach $script:CellCase {
        $committed = ConvertFrom-Json -InputObject $script:SnapshotText -Depth 30
        $problem = @(Get-CoherenceSnapshotProblem -Real $script:RealSnapshot -Committed $committed | Where-Object { $_ -like "*:${Cell}*" -or $_ -like "*:${Cell}:*" })
        Join-Problem $problem | Should -BeExactly ''
    }
    It 'finds no difference at all between the real plans and the committed snapshot' {
        Join-Problem (Get-CoherenceSnapshotProblem -Real $script:RealSnapshot -Committed (ConvertFrom-Json -InputObject $script:SnapshotText -Depth 30)) | Should -BeExactly ''
    }
    It 'refuses a made-up snapshot with <Defect>: the rule names <Word>' -ForEach $script:SnapshotDefect {
        $made = Copy-SnapshotObject -Mutate $Mutate
        $problem = @(Get-CoherenceSnapshotProblem -Real $script:RealSnapshot -Committed $made)
        ($problem -ccontains $Word) | Should -BeTrue -Because (Join-Problem $problem)
    }
    It 'refuses a snapshot that is not there' {
        Join-Problem (Get-CoherenceSnapshotProblem -Real $script:RealSnapshot -Committed $null) | Should -BeExactly 'snapshot-missing'
    }
    It 'leaves the prose of estimatedCost.notes out of the comparison: a real plan whose notes differ still equals the snapshot' {
        $first = $script:CoherenceCellType[0]
        $plan = Get-CoherencePlan -CellType $first
        foreach ($row in @($plan.rows)) {
            if ($null -ne $row.PSObject.Properties['estimatedCost'] -and $null -ne $row.estimatedCost.PSObject.Properties['notes']) { $row.estimatedCost.notes = 'measured: USD 1.00 for the run' }
        }
        $changed = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:RealSnapshot -Depth 30) -Depth 30
        $changed.plans.$first = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (ConvertTo-CoherenceSnapshotPlan -Plan $plan) -Depth 30) -Depth 30
        Join-Problem (Get-CoherenceSnapshotProblem -Real $changed -Committed (ConvertFrom-Json -InputObject $script:SnapshotText -Depth 30)) | Should -BeExactly ''
    }
    It 'sees a real row that changed: the same real plan with an enabled row is refused for that row alone' {
        $first = $script:CoherenceCellType[0]
        $plan = Get-CoherencePlan -CellType $first
        foreach ($row in @($plan.rows | Where-Object { $_.id -ceq 'twin-stack' })) { Add-Member -InputObject $row -NotePropertyName 'enabled' -NotePropertyValue $true -Force }
        $changed = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:RealSnapshot -Depth 30) -Depth 30
        $changed.plans.$first = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (ConvertTo-CoherenceSnapshotPlan -Plan $plan) -Depth 30) -Depth 30
        Join-Problem (Get-CoherenceSnapshotProblem -Real $changed -Committed (ConvertFrom-Json -InputObject $script:SnapshotText -Depth 30)) | Should -BeExactly ('snapshot-row-differs:{0}:twin-stack' -f $first)
    }
}

Describe 'the fixtures are written by hand, once' {
    It 'finds the commands that write a file in a planted text, by the command node and not by the word' {
        $planted = "Set-Content -LiteralPath x -Value 1`n[System.IO.File]::WriteAllText('x', 'y')`n# Out-File in a comment`n'New-Item in a string'"
        Join-Problem (Get-WriteCall -Text $planted) | Should -BeExactly 'Set-Content,WriteAllText'
    }
    It 'no file that reads the two fixtures writes a file' {
        foreach ($name in @('Coherence.Data.Tests.ps1', 'CoherenceDataSupport.ps1')) {
            $hit = @(Get-WriteCall -Text ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot $name))))
            Join-Problem $hit | Should -BeExactly '' -Because $name
        }
    }
}
