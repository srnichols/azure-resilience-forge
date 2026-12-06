#Requires -Version 7.4

# The data half of the coherence support: the default matrix as data, its generator and its rules, and the plan snapshot of the stage deploy with its
# reader and its rule. Dot-source CoherenceTestSupport.ps1 first (the nine ids, the five CELL types and the paths come from it). Nothing here runs when it is loaded.
#
# The matrix is a PROPOSAL (status proposed, confirmedBy and confirmedOn null) until a maintainer confirms it; a confirmed file needs both. The snapshot is written ONCE from the canonical text of the real
# Get-StagePlan.ps1 run (a test never writes it) and compared on the rows of the nine modules only (a snapshot of the whole stage goes stale when another group adds a deploy module); the
# prose of estimatedCost.notes is left out of the comparison, because it is rewritten with the measured cost when a descriptor becomes available.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'A rule takes the arguments of the facts that it judges')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'New-* here builds test data in memory and changes no state of the repository')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'A rule is named for what it finds, and a test reads the name as a sentence')]
param()

# ---- canonical text ----

function ConvertTo-CoherenceSorted {
    # A copy of a JSON value in which every object has its keys in ordinal order and every list keeps its order: the one form in which two values are compared as text.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) {
        $names = [string[]]@($(if ($Value -is [System.Collections.IDictionary]) { $Value.Keys } else { $Value.PSObject.Properties.Name }) | ForEach-Object { [string]$_ })
        [array]::Sort($names, [System.StringComparer]::Ordinal)
        $sorted = [ordered]@{}
        foreach ($name in $names) {
            $child = $null
            if ($Value -is [System.Collections.IDictionary]) { $child = $Value[$name] } else { $child = $Value.$name }
            $sorted[$name] = ConvertTo-CoherenceSorted -Value $child
        }
        return $sorted
    }
    if ($Value -is [System.Collections.IList]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-CoherenceSorted -Value $item)) }
        return , $items.ToArray()
    }
    $Value
}

function ConvertTo-CoherenceCanonicalText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    ConvertTo-Json -InputObject (ConvertTo-CoherenceSorted -Value $Value) -Depth 30
}

# ---- the default matrix ----

function New-CoherenceMatrix {
    # The matrix that the nine descriptors give: {decision, status, confirmedBy, confirmedOn, modules{id{cell{enabled, mode, required}}}}, proposed and unconfirmed. The generator reads defaults.byCellType of each
    # descriptor and nothing else: the file is the proposal for the defaults until a maintainer changes a default in the descriptors and in the file together, in one commit.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $modules = [ordered]@{}
    foreach ($moduleId in $script:CoherenceModuleId) {
        $descriptor = ConvertFrom-Json -InputObject (Read-CoherenceDescriptorText -Id $moduleId) -Depth 30
        $cells = [ordered]@{}
        foreach ($cellType in $script:CoherenceCellType) {
            $cell = Get-CoherenceMember -Object $descriptor.defaults.byCellType -Name $cellType
            $cells[$cellType] = [ordered]@{ enabled = $cell.enabled; mode = $cell.mode; required = $cell.required }
        }
        $modules[$moduleId] = $cells
    }
    [ordered]@{ decision = 'default-matrix'; status = 'proposed'; confirmedBy = $null; confirmedOn = $null; modules = $modules }
}

function ConvertTo-CoherenceMatrixText {
    # The text of a matrix, one line for each cell. It is the text that a maintainer reads.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Matrix)

    $json = { param($value) ConvertTo-Json -InputObject $value -Compress }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "decision": ' + (& $json $Matrix['decision']) + ',')
    $lines.Add('  "status": ' + (& $json $Matrix['status']) + ',')
    $lines.Add('  "confirmedBy": ' + (& $json $Matrix['confirmedBy']) + ',')
    $lines.Add('  "confirmedOn": ' + (& $json $Matrix['confirmedOn']) + ',')
    $lines.Add('  "modules": {')
    $moduleNames = @($Matrix['modules'].Keys)
    for ($m = 0; $m -lt $moduleNames.Count; $m++) {
        $cells = $Matrix['modules'][$moduleNames[$m]]
        $lines.Add('    "' + $moduleNames[$m] + '": {')
        $cellNames = @($cells.Keys)
        for ($c = 0; $c -lt $cellNames.Count; $c++) {
            $cell = $cells[$cellNames[$c]]
            $lines.Add('      "' + $cellNames[$c] + '": { "enabled": ' + (& $json $cell['enabled']) + ', "mode": ' + (& $json $cell['mode']) + ', "required": ' + (& $json $cell['required']) + ' }' + $(if ($c -lt $cellNames.Count - 1) { ',' } else { '' }))
        }
        $lines.Add('    }' + $(if ($m -lt $moduleNames.Count - 1) { ',' } else { '' }))
    }
    $lines.Add('  }')
    $lines.Add('}')
    ($lines -join "`n") + "`n"
}

function Get-CoherenceMatrixTextProblem {
    # The matrix file against the generator: the same text as the one that the nine descriptors give, apart from status, confirmedBy and confirmedOn, which a maintainer sets (a confirmed file is the
    # same text with those three members). One word: matrix-text-differs (a default, a mode, a member or the layout differs), or not-json and not-an-object for a text that is no matrix.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $held = $null
    try { $held = ConvertFrom-Json -InputObject $Text -Depth 30 -ErrorAction Stop } catch { return [string[]]@('not-json') }
    if ($held -isnot [System.Management.Automation.PSCustomObject]) { return [string[]]@('not-an-object') }
    $generated = New-CoherenceMatrix
    foreach ($member in @('status', 'confirmedBy', 'confirmedOn')) { $generated[$member] = Get-CoherenceMember -Object $held -Name $member }
    if ($Text.Replace("`r`n", "`n") -cne (ConvertTo-CoherenceMatrixText -Matrix $generated)) { return [string[]]@('matrix-text-differs') }
    [string[]]@()
}

function Get-CoherenceMatrixProblem {
    # What is wrong with the text of the matrix file, one closed word for each broken rule: the closed members, the decision, the status with the rules of confirmed and proposed, the nine modules, the five CELL types,
    # the shape of a cell, no preview or best-effort module on, no module required, and (while the status is proposed) every cell off.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $found = [System.Collections.Generic.List[string]]::new()
    $matrix = $null
    try { $matrix = ConvertFrom-Json -InputObject $Text -Depth 30 -ErrorAction Stop } catch { return [string[]]@('not-json') }
    if ($matrix -isnot [System.Management.Automation.PSCustomObject]) { return [string[]]@('not-an-object') }
    $join = { param([string[]]$Name) $sorted = [string[]]@($Name); [array]::Sort($sorted, [System.StringComparer]::Ordinal); $sorted -join ',' }
    $names = [string[]]@($matrix.PSObject.Properties.Name)
    if ((& $join $names) -cne 'confirmedBy,confirmedOn,decision,modules,status') { $found.Add('members') }
    if ($names -ccontains 'decision' -and $matrix.decision -cne 'default-matrix') { $found.Add('decision') }
    $status = Get-CoherenceMember -Object $matrix -Name 'status'
    $by = Get-CoherenceMember -Object $matrix -Name 'confirmedBy'
    $on = Get-CoherenceMember -Object $matrix -Name 'confirmedOn'
    if ($status -isnot [string] -or @('proposed', 'confirmed') -cnotcontains $status) { $found.Add('status') }
    elseif ($status -ceq 'confirmed') {
        if ($by -isnot [string] -or [string]::IsNullOrWhiteSpace($by)) { $found.Add('confirmed-by') }
        if ($on -isnot [string] -or $on -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z') { $found.Add('confirmed-on') }
    }
    else {
        if ($null -ne $by) { $found.Add('proposed-has-confirmed-by') }
        if ($null -ne $on) { $found.Add('proposed-has-confirmed-on') }
    }
    $modules = Get-CoherenceMember -Object $matrix -Name 'modules'
    if ($modules -isnot [System.Management.Automation.PSCustomObject]) { $found.Add('modules'); return [string[]]$found.ToArray() }
    if ((& $join @($modules.PSObject.Properties.Name)) -cne (& $join $script:CoherenceModuleId)) { $found.Add('module-set') }
    foreach ($module in @($modules.PSObject.Properties)) {
        if ($module.Value -isnot [System.Management.Automation.PSCustomObject]) { $found.Add('module-shape:' + $module.Name); continue }
        if ((& $join @($module.Value.PSObject.Properties.Name)) -cne (& $join $script:CoherenceCellType)) { $found.Add('cell-set:' + $module.Name) }
        foreach ($cell in @($module.Value.PSObject.Properties)) {
            $where = $module.Name + ':' + $cell.Name
            if ($cell.Value -isnot [System.Management.Automation.PSCustomObject] -or (& $join @($cell.Value.PSObject.Properties.Name)) -cne 'enabled,mode,required') { $found.Add('cell-shape:' + $where); continue }
            if ($cell.Value.enabled -isnot [bool]) { $found.Add('cell-enabled-type:' + $where) }
            if ($cell.Value.mode -cne 'advisory') { $found.Add('cell-mode:' + $where) }
            if ($cell.Value.required -isnot [bool] -or $cell.Value.required) { $found.Add('cell-required:' + $where) }
            if ($script:CoherenceOffId -ccontains $module.Name -and $cell.Value.enabled -is [bool] -and $cell.Value.enabled) { $found.Add('off-module-on:' + $where) }
            if ($status -ceq 'proposed' -and $cell.Value.enabled -is [bool] -and $cell.Value.enabled) { $found.Add('proposed-cell-on:' + $where) }
        }
    }
    [string[]]$found.ToArray()
}

function Get-CoherenceDescriptorMatrixProblem {
    # What differs between the defaults of the nine descriptors and the matrix, cell by cell: one word for each member of a cell that differs (cell-differs:<id>:<cell>:<member>).
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$MatrixText, [Parameter(Mandatory)][hashtable]$DescriptorText)

    $found = [System.Collections.Generic.List[string]]::new()
    $matrix = ConvertFrom-Json -InputObject $MatrixText -Depth 30
    foreach ($moduleId in $script:CoherenceModuleId) {
        $descriptor = ConvertFrom-Json -InputObject $DescriptorText[$moduleId] -Depth 30
        $byCellType = Get-CoherenceMember -Object (Get-CoherenceMember -Object $descriptor -Name 'defaults') -Name 'byCellType'
        foreach ($cellType in $script:CoherenceCellType) {
            $fromDescriptor = Get-CoherenceMember -Object $byCellType -Name $cellType
            $fromMatrix = Get-CoherenceMember -Object (Get-CoherenceMember -Object (Get-CoherenceMember -Object $matrix -Name 'modules') -Name $moduleId) -Name $cellType
            if ($null -eq $fromDescriptor -or $null -eq $fromMatrix) { $found.Add("cell-differs:${moduleId}:${cellType}:missing"); continue }
            foreach ($member in @('enabled', 'mode', 'required')) {
                $left = Get-CoherenceMember -Object $fromDescriptor -Name $member
                $right = Get-CoherenceMember -Object $fromMatrix -Name $member
                if ($null -eq $left -or $null -eq $right -or $left.GetType() -ne $right.GetType() -or $left -cne $right) { $found.Add("cell-differs:${moduleId}:${cellType}:$member") }
            }
        }
    }
    [string[]]$found.ToArray()
}

# ---- the plan snapshot of the stage deploy ----

function Get-CoherencePlan {
    # What Get-StagePlan.ps1 -Stage deploy -CellType <cell> -Format Json prints for one CELL type, read back: the object of the plan. It runs in this process (the script imports its modules without -Force) and reads the real catalog.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CellType)

    $planScript = Get-CoherencePath -Part @('src', 'scripts', 'dr-pipeline', 'Get-StagePlan.ps1')
    $text = (@(& $planScript -Stage deploy -CellType $CellType -Format Json) | ForEach-Object { [string]$_ }) -join "`n"
    ConvertFrom-Json -InputObject $text -Depth 30
}

function ConvertTo-CoherenceSnapshotPlan {
    # The part of a plan that the snapshot holds: the rows of the nine modules in the order of the chain, each without the prose of estimatedCost.notes, and the members of the plan around them.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($moduleId in $script:CoherenceModuleId) {
        foreach ($row in @($Plan.rows | Where-Object { $_.id -ceq $moduleId })) {
            $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $row -Depth 30) -Depth 30
            if ($null -ne $copy.PSObject.Properties['estimatedCost'] -and $null -ne $copy.estimatedCost.PSObject.Properties['notes']) { $copy.estimatedCost.PSObject.Properties.Remove('notes') }
            $rows.Add($copy)
        }
    }
    [ordered]@{ schemaVersion = $Plan.schemaVersion; cellType = $Plan.cellType; stages = @($Plan.stages); rows = $rows.ToArray() }
}

function Get-CoherenceSnapshot {
    # The snapshot of the real plans: the five CELL types, each as ConvertTo-CoherenceSnapshotPlan makes it. This is what the committed file holds, and the text that was printed once to write it.
    [CmdletBinding()]
    param()

    $plans = [ordered]@{}
    foreach ($cellType in $script:CoherenceCellType) { $plans[$cellType] = ConvertTo-CoherenceSnapshotPlan -Plan (Get-CoherencePlan -CellType $cellType) }
    [ordered]@{ schemaVersion = 1; stage = 'deploy'; plans = $plans }
}

function Get-CoherenceSnapshotProblem {
    # The real snapshot against the committed one: for each CELL type the committed plan holds exactly the nine rows of the modules, in the order of the chain, and each row is the real row (compared as canonical
    # text). One word for each difference.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Real, [AllowNull()][pscustomobject]$Committed)

    $found = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Committed -or $null -eq (Get-CoherenceMember -Object $Committed -Name 'plans')) { return [string[]]@('snapshot-missing') }
    foreach ($cellType in $script:CoherenceCellType) {
        $realCell = Get-CoherenceMember -Object $Real.plans -Name $cellType
        $held = Get-CoherenceMember -Object $Committed.plans -Name $cellType
        if ($null -eq $held) { $found.Add('snapshot-cell-missing:' + $cellType); continue }
        $heldRows = @(Get-CoherenceMember -Object $held -Name 'rows')
        if ((@($heldRows | ForEach-Object { [string]$_.id }) -join ',') -cne ($script:CoherenceModuleId -join ',')) { $found.Add('snapshot-rows:' + $cellType); continue }
        foreach ($row in @($realCell.rows)) {
            $match = @($heldRows | Where-Object { $_.id -ceq $row.id })
            if ($match.Count -ne 1 -or (ConvertTo-CoherenceCanonicalText -Value $match[0]) -cne (ConvertTo-CoherenceCanonicalText -Value $row)) { $found.Add('snapshot-row-differs:' + $cellType + ':' + $row.id) }
        }
        foreach ($member in @('schemaVersion', 'cellType', 'stages')) {
            if ((ConvertTo-CoherenceCanonicalText -Value (Get-CoherenceMember -Object $held -Name $member)) -cne (ConvertTo-CoherenceCanonicalText -Value (Get-CoherenceMember -Object $realCell -Name $member))) { $found.Add("snapshot-member-differs:${cellType}:$member") }
        }
    }
    [string[]]$found.ToArray()
}
