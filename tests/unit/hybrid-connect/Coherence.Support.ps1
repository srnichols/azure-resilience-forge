#Requires -Version 7.4

# Support for the hybrid-connect coherence suite. Dot-source it from a BeforeAll, after tests/hybrid-connect/_common.ps1.
# It defines functions only; every rule of the suite is a function that returns the list of its problems, so that a test can prove that the rule refuses
# made-up bad input and accepts the real files. Nothing here reaches Azure, and no function writes outside the folder that it is given.

Set-StrictMode -Version Latest

function Get-CoherenceRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
}

function Read-CoherenceJson {
    <#
    .SYNOPSIS
        A JSON file as an ordered hashtable tree (arrays stay arrays).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json -AsHashtable -Depth 64
}

function Get-CoherenceStringLeaf {
    <#
    .SYNOPSIS
        Every string of a JSON tree, as { Path, Kind, Text }: the keys (Kind key) and the values (Kind value), depth first.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Node,
        [string]$Pointer = ''
    )

    if ($null -eq $Node) { return }
    if ($Node -is [string]) { [pscustomobject]@{ Path = $Pointer; Kind = 'value'; Text = $Node }; return }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($key in $Node.Keys) {
            [pscustomobject]@{ Path = "$Pointer/$key"; Kind = 'key'; Text = [string]$key }
            Get-CoherenceStringLeaf -Node $Node[$key] -Pointer "$Pointer/$key"
        }
        return
    }
    if ($Node -is [System.Collections.IEnumerable]) {
        $position = 0
        foreach ($item in $Node) { Get-CoherenceStringLeaf -Node $item -Pointer "$Pointer/$position"; $position++ }
    }
}

function Get-CoherenceKeyPath {
    <#
    .SYNOPSIS
        The pointers of every dictionary key with the given name, at any depth of a JSON tree.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][string]$Name,
        [string]$Pointer = ''
    )

    if ($null -eq $Node -or $Node -is [string]) { return }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($key in $Node.Keys) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::Ordinal)) { "$Pointer/$key" }
            Get-CoherenceKeyPath -Node $Node[$key] -Name $Name -Pointer "$Pointer/$key"
        }
        return
    }
    if ($Node -is [System.Collections.IEnumerable]) {
        $position = 0
        foreach ($item in $Node) { Get-CoherenceKeyPath -Node $item -Name $Name -Pointer "$Pointer/$position"; $position++ }
    }
}

function Get-CoherenceDescriptorProblem {
    <#
    .SYNOPSIS
        What is wrong with one descriptor of the group, as a list of short texts (empty when it is right): the rules of the Descriptors family.

    .DESCRIPTION
        The id is the file name and the row's; the stage and class are the pinned ones; the
        group is hybrid-connect; the maturity is not preview; the descriptor is disabled, advisory and not required in each of the five CELL types and holds no boolean
        required of value true; every prerequisite id and every reason is canonical, one of the ten of the Shared Contract or a row of the closed table of extras
        for this module (and every row of that table is used); the implementation names the script of the row and nothing else; and the descriptor has no
        measurement member: no key named measurements or emits, no string that is the name of
        a canonical measurement.

    .PARAMETER Descriptor
        The descriptor as a hashtable tree.

    .PARAMETER Row
        The row of the contract for this module: { id, stage, class, script }.

    .PARAMETER Contract
        The contract file: cellTypes, sharedContractReasons and extraTokens.

    .PARAMETER FileId
        The file name of the descriptor without its extension.

    .PARAMETER CanonicalToken
        The tokens among the ones of the descriptor that the registry lists as unavailable reasons (found by the caller through Test-StageModuleResult).

    .PARAMETER MeasurementName
        The names that Get-CanonicalMeasurementName returns.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Descriptor,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Row,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Contract,
        [Parameter(Mandatory)][string]$FileId,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$CanonicalToken,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$MeasurementName
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    $ordinal = [System.StringComparison]::Ordinal
    $member = { param($Dictionary, [string]$Name) if ($Dictionary -is [System.Collections.IDictionary] -and $Dictionary.Contains($Name)) { $Dictionary[$Name] } else { $null } }

    if (-not [string]::Equals([string]$Descriptor['id'], [string]$Row['id'], $ordinal)) { $problem.Add('the id is not the id of its row') }
    if (-not [string]::Equals($FileId, [string]$Row['id'], $ordinal)) { $problem.Add('the file name is not the id') }
    if (-not [string]::Equals([string]$Descriptor['stage'], [string]$Row['stage'], $ordinal)) { $problem.Add('the stage is not the pinned one') }
    if (-not [string]::Equals([string]$Descriptor['class'], [string]$Row['class'], $ordinal)) { $problem.Add('the class is not the pinned one') }
    if (-not [string]::Equals([string]$Descriptor['group'], 'hybrid-connect', $ordinal)) { $problem.Add('the group is not hybrid-connect') }
    if ([string]::Equals([string]$Descriptor['maturity'], 'preview', $ordinal)) { $problem.Add('the maturity is preview') }

    $byCellType = & $member (& $member $Descriptor 'defaults') 'byCellType'
    $expectedCell = @($Contract['cellTypes'] | ForEach-Object { [string]$_ })
    $actualCell = @(if ($byCellType -is [System.Collections.IDictionary]) { $byCellType.Keys | ForEach-Object { [string]$_ } })
    if (@($expectedCell | Where-Object { $_ -cnotin $actualCell }).Count -gt 0 -or @($actualCell | Where-Object { $_ -cnotin $expectedCell }).Count -gt 0) { $problem.Add('the defaults do not list exactly the five CELL types') }
    foreach ($cell in $expectedCell) {
        $entry = & $member $byCellType $cell
        if ($null -eq $entry) { continue }
        if ((& $member $entry 'enabled') -isnot [bool] -or (& $member $entry 'enabled')) { $problem.Add("the descriptor is not disabled in $cell") }
        if ((& $member $entry 'required') -isnot [bool] -or (& $member $entry 'required')) { $problem.Add("the descriptor is required in $cell") }
        if (-not [string]::Equals([string](& $member $entry 'mode'), 'advisory', $ordinal)) { $problem.Add("the mode is not advisory in $cell") }
    }
    foreach ($path in @(Get-CoherenceKeyPath -Node $Descriptor -Name 'required')) {
        $value = $Descriptor
        foreach ($part in @($path.TrimStart('/') -split '/')) {
            if ($value -is [System.Collections.IDictionary]) { $value = $value[$part] }
            elseif ($value -is [System.Collections.IList]) { $value = $value[[int]$part] }
        }
        if ($value -is [bool] -and $value) { $problem.Add("a required member is true at $path") }
    }

    $implementation = & $member $Descriptor 'implementation'
    if ($implementation -isnot [System.Collections.IDictionary] -or @($implementation.Keys).Count -ne 1 -or -not [string]::Equals([string](& $member $implementation 'script'), [string]$Row['script'], $ordinal)) { $problem.Add('the implementation is not the one script of its row') }

    $token = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Descriptor['prerequisites'])) { if ($entry -is [System.Collections.IDictionary]) { $token.Add([string]$entry['id']) } }
    foreach ($entry in @($Descriptor['reasons'])) { if ($entry -is [string] -and $entry.Length -gt 0) { $token.Add($entry) } }
    $shared = @($Contract['sharedContractReasons'] | ForEach-Object { [string]$_ })
    $extra = @($Contract['extraTokens'] | Where-Object { [string]::Equals([string]$_['module'], [string]$Row['id'], $ordinal) } | ForEach-Object { [string]$_['word'] })
    foreach ($value in @($token | Select-Object -Unique)) {
        if ($value -cnotin $CanonicalToken -and $value -cnotin $shared -and $value -cnotin $extra) { $problem.Add("the token '$value' is neither canonical, nor of the Shared Contract, nor in the table of extras") }
    }
    foreach ($value in $extra) { if ($value -cnotin $token) { $problem.Add("the table of extras names '$value' and the descriptor does not hold it") } }

    foreach ($name in @('measurements', 'emits')) {
        if (@(Get-CoherenceKeyPath -Node $Descriptor -Name $name).Count -gt 0) { $problem.Add("the descriptor has a $name member") }
    }
    foreach ($leaf in @(Get-CoherenceStringLeaf -Node $Descriptor)) {
        if ($leaf.Text -cin $MeasurementName) { $problem.Add("a string at $($leaf.Path) is a canonical measurement name") }
    }
    , [string[]]$problem.ToArray()
}

function Get-CoherenceGroupFile {
    <#
    .SYNOPSIS
        The public hybrid-connect source, descriptor, fixture and test files as full paths, read from the file system with no process allowlist.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string]$RepoRoot = (Get-CoherenceRepoRoot))

    $file = [System.Collections.Generic.List[string]]::new()
    $source = @(
        'src/scripts/Get-ForgeHostDiscovery.ps1'
        'src/scripts/Install-ForgeConnect.ps1'
        'src/scripts/dr-pipeline/lib/ConnectCommon.psm1'
        'src/scripts/dr-pipeline/lib/ConnectDiscovery.psm1'
        'src/scripts/dr-pipeline/lib/ConnectInstall.psm1'
        'src/scripts/dr-pipeline/lib/ConnectPackage.psm1'
        'src/scripts/dr-pipeline/lib/ConnectRecommend.psm1'
        'src/scripts/dr-pipeline/lib/EgressCostModel.psm1'
        'src/scripts/dr-pipeline/lib/IngestPath.psm1'
        'src/scripts/dr-pipeline/lib/MarsHostRestore.ps1'
        'src/scripts/dr-pipeline/lib/MarsRestore.psm1'
        'src/scripts/dr-pipeline/schema/connect-discovery-report.schema.json'
        'src/scripts/dr-pipeline/schema/connect-install-plan.schema.json'
        'src/scripts/dr-pipeline/schema/connect-package-manifest.schema.json'
        'src/scripts/dr-pipeline/schema/connect-verification-report.schema.json'
        'src/scripts/dr-pipeline/stage-modules/protect/connect-discovery.ps1'
        'src/scripts/dr-pipeline/stage-modules/protect/connect-recommend.ps1'
        'src/scripts/dr-pipeline/stage-modules/protect/egress-cost-model.ps1'
        'src/scripts/dr-pipeline/stage-modules/protect/file-sync-ingest.ps1'
        'src/scripts/dr-pipeline/stage-modules/protect/storage-mover-ingest.ps1'
        'src/scripts/dr-pipeline/stage-modules/restore/cleanup/connect-staging-container.ps1'
        'src/scripts/dr-pipeline/stage-modules/restore/mabs-restore.ps1'
        'src/scripts/dr-pipeline/stage-modules/restore/mars-restore.ps1'
        'src/manifests/catalog/connect/egress-rates.json'
    )
    foreach ($id in @('connect-discovery', 'connect-install', 'connect-recommend', 'egress-cost-model', 'file-sync-ingest', 'mars-restore', 'mabs-restore', 'storage-mover-ingest')) {
        $stage = if ($id -in @('mars-restore', 'mabs-restore')) { 'restore' } else { 'protect' }
        $source += "src/manifests/catalog/stage-modules/$stage/$id.json"
    }
    foreach ($entry in $source) {
        $path = Join-Path $RepoRoot $entry
        if (Test-Path -LiteralPath $path -PathType Leaf) { $file.Add($path) }
    }
    foreach ($root in @('tests/hybrid-connect', 'tests/unit/hybrid-connect')) {
        $folder = Join-Path $RepoRoot $root
        if (Test-Path -LiteralPath $folder -PathType Container) {
            foreach ($item in @(Get-ChildItem -LiteralPath $folder -Recurse -File -Force)) { $file.Add($item.FullName) }
        }
    }
    [string[]]@($file | Sort-Object -Unique)
}

function Get-CoherenceMetadataProblem {
    <#
    .SYNOPSIS
        What a text says that it must not about container metadata: a metadata name that the mapping returns other than a tag name, or a fragment of the name rule.

    .DESCRIPTION
        The names are asked of the shared ConvertTo-ContainerMetadata by the caller; a tag name (it holds a hyphen) is never one of them. The fragment is the pair of classes that spells the
        rule of a metadata name, a letter or an underscore first and then letters, digits or underscores; the class A-Za-z0-9_ alone is not one, because other rules of the group use it
        (a resource group name or a token), and the file scan checks the shorter form separately. The comparison ignores the letter case.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string[]]$MetadataName
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $MetadataName) {
        if ($Text.Contains($name, [System.StringComparison]::OrdinalIgnoreCase)) { $problem.Add('holds a metadata name') }
    }
    $letterFirst = '[A-Za-z' + '_][A-Za-z' + '0-9_]'
    if ($Text.Contains($letterFirst, [System.StringComparison]::OrdinalIgnoreCase)) { $problem.Add('holds a name-rule fragment') }
    [string[]]@($problem | Select-Object -Unique)
}

function Get-CoherenceArcRunCommandProblem {
    <#
    .SYNOPSIS
        Where a text uses the preview Run Command capability of Azure Arc: the resource type of an Arc machine's run commands and the connectedmachine commands.
        The Azure VM Run Command of Microsoft.Compute is the generally available transport and is never a hit.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $problem = [System.Collections.Generic.List[string]]::new()
    $pattern = [ordered]@{
        'the resource type of an Arc machine run command' = 'HybridCompute/machines/[^\s''"]*run-?commands?'
        'az connectedmachine run-command'                  = 'az\s+connectedmachine\s+run-?command'
        'a connectedmachine run command cmdlet'            = '(New|Get|Remove|Update|Invoke)-AzConnectedMachineRunCommand'
        'an Arc run command in the REST path'              = 'Microsoft\.HybridCompute[^\s''"]*runCommands?'
    }
    foreach ($name in $pattern.Keys) {
        if ([regex]::IsMatch($Text, $pattern[$name], [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { $problem.Add($name) }
    }
    [string[]]@($problem)
}

function Get-CoherenceCleanupCallProblem {
    <#
    .SYNOPSIS
        Where a provider calls Invoke-RestoreCleanup other than in the finally block of a try, under a test that the call did not complete: the rule of the Cleanup family (c).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Text)

    $problem = [System.Collections.Generic.List[string]]::new()
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { return [string[]]@('the provider does not parse') }
    $call = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true))
    if ($call.Count -eq 0) { $problem.Add('the provider never calls Invoke-RestoreCleanup') }
    foreach ($entry in $call) {
        $inFinally = $false
        $guarded = $false
        for ($parent = $entry.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $parent.Finally -and $entry.Extent.StartOffset -ge $parent.Finally.Extent.StartOffset -and $entry.Extent.EndOffset -le $parent.Finally.Extent.EndOffset) { $inFinally = $true }
            if ($parent -is [System.Management.Automation.Language.IfStatementAst]) {
                foreach ($clause in $parent.Clauses) {
                    if ($entry.Extent.StartOffset -ge $clause.Item2.Extent.StartOffset -and $entry.Extent.EndOffset -le $clause.Item2.Extent.EndOffset -and $clause.Item1.Extent.Text -match '-not\s+\$completed\b') { $guarded = $true }
                }
            }
        }
        if (-not $inFinally) { $problem.Add('Invoke-RestoreCleanup is called outside the finally block of a try') }
        if (-not $guarded) { $problem.Add('Invoke-RestoreCleanup is called with no test that the call did not complete') }
    }
    [string[]]@($problem | Select-Object -Unique)
}

function Test-CoherenceReasonCanonical {
    <#
    .SYNOPSIS
        Whether a token is one of the unavailable reasons of the canonical registry: a result that carries it gets no registry warning from Test-StageModuleResult.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Token)

    $result = New-StageModuleResult -Stage protect -ModuleId 'coherence-probe' -CoverageState unavailable -Reason $Token
    @((Test-StageModuleResult -Result $result).Warnings).Count -eq 0
}

function Get-CoherenceReturnedReason {
    <#
    .SYNOPSIS
        The reason tokens that a module's source can hand back as the reason of a result, read from its syntax tree: the constants given to -Reason of New-StageModuleResult,
        New-UnavailableResult and New-MarsStop, and, with -IncludeHashtableKey, the constants of a Reason or reason member of a hashtable literal (a provider's failure object).

    .DESCRIPTION
        A reason of one pre-flight check row (New-ConnectCheck -Reason) is a detail and not a coverage reason, so it is not read; the id of a provider's pre-flight check is a
        prerequisite id, which the descriptor lists as such.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Text,
        [switch]$IncludeHashtableKey
    )

    $found = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { throw [System.FormatException]::new('The source does not parse.') }
    foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        if ($command.GetCommandName() -cnotin @('New-StageModuleResult', 'New-UnavailableResult', 'New-MarsStop')) { continue }
        $element = @($command.CommandElements)
        for ($index = 0; $index -lt $element.Count - 1; $index++) {
            if ($element[$index] -isnot [System.Management.Automation.Language.CommandParameterAst] -or $element[$index].ParameterName -cne 'Reason') { continue }
            $value = $element[$index + 1]
            if ($value -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $value.Value.Length -gt 0) { [void]$found.Add($value.Value) }
        }
    }
    if ($IncludeHashtableKey) {
        foreach ($table in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true))) {
            foreach ($pair in $table.KeyValuePairs) {
                if ($pair.Item1 -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $pair.Item1.Value -cnotin @('Reason', 'reason')) { continue }
                $statement = $pair.Item2
                $expression = $(if ($statement -is [System.Management.Automation.Language.PipelineAst] -and @($statement.PipelineElements).Count -eq 1) { $statement.PipelineElements[0].Expression } else { $null })
                if ($expression -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $expression.Value.Length -gt 0) { [void]$found.Add($expression.Value) }
            }
        }
    }
    , [string[]]@($found)
}

function Get-CoherenceDeletionProblem {
    <#
    .SYNOPSIS
        Every deletion verb in a PowerShell text that is not at a site of the closed table, and every recursive deletion even at a site: the rule of the Cleanup family (d).

    .DESCRIPTION
        A deletion verb is Remove-Item and its aliases, a call of a method named Delete (the static ones of System.IO.File and System.IO.Directory and any instance call), a call of Remove or RemoveRange
        on a variable that holds an X509Store, an HTTP DELETE (the constant DELETE given to -Method of a command) and the az command with a delete word. The site of a verb is the function that holds it.
        A site of the table is { File, Function }; the file is the path relative to the repository root with forward slashes. A recursive deletion (Remove-Item -Recurse, a second argument that is not
        $false of Directory.Delete) is a hit wherever it is.

    .PARAMETER Site
        The closed table: objects with File and Function.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Relative,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Site
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { return [string[]]@("${Relative}: does not parse") }
    $holder = {
        param($Node)
        for ($parent = $Node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } }
        '<script>'
    }
    $hit = [System.Collections.Generic.List[object]]::new()
    foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $name = $command.GetCommandName()
        $element = @($command.CommandElements)
        if ($name -imatch '^(Remove-Item|ri|rm|del|erase|rd|rmdir)$') {
            $recursive = @($element | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -imatch '^r(e(c(u(r(s(e)?)?)?)?)?)?$' }).Count -gt 0
            $hit.Add([pscustomobject]@{ Node = $command; Verb = 'Remove-Item'; Recursive = $recursive })
        }
        if ($name -ieq 'az' -and @($element | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.Value -ieq 'delete' }).Count -gt 0) { $hit.Add([pscustomobject]@{ Node = $command; Verb = 'az delete'; Recursive = $false }) }
        for ($index = 0; $index -lt $element.Count - 1; $index++) {
            if ($element[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and $element[$index].ParameterName -ieq 'Method' -and $element[$index + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $element[$index + 1].Value -ieq 'DELETE') {
                $hit.Add([pscustomobject]@{ Node = $command; Verb = 'HTTP DELETE'; Recursive = $false })
            }
        }
    }
    foreach ($call in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -ceq 'Delete' }, $true))) {
        $recursive = $false
        if (@($call.Arguments).Count -ge 2) { $recursive = -not ($call.Arguments[1].Extent.Text -ieq '$false') }
        $hit.Add([pscustomobject]@{ Node = $call; Verb = 'Delete method'; Recursive = $recursive })
    }
    # A certificate store is a variable that is assigned an X509Store; Remove and RemoveRange on it delete certificates.
    $store = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($assignment in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Right.Extent.Text -match 'X509Store' }, $true))) {
        [void]$store.Add($assignment.Left.VariablePath.UserPath)
    }
    foreach ($call in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -cin @('Remove', 'RemoveRange') -and $node.Expression -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) {
        if ($store.Contains($call.Expression.VariablePath.UserPath)) { $hit.Add([pscustomobject]@{ Node = $call; Verb = 'certificate store Remove'; Recursive = $false }) }
    }
    foreach ($entry in $hit) {
        $function = & $holder $entry.Node
        $allowed = @($Site | Where-Object { $_.File -ceq $Relative -and $_.Function -ceq $function }).Count -gt 0
        if ($entry.Recursive) { $problem.Add("${Relative}: a recursive deletion in $function") }
        elseif (-not $allowed) { $problem.Add("${Relative}: $($entry.Verb) in $function is not a site of the table") }
    }
    [string[]]@($problem | Select-Object -Unique)
}

function Get-CoherenceHandlerProblem {
    <#
    .SYNOPSIS
        What is wrong with the file of a cleanup handler for a kind: the rule of the Cleanup family (a). The file defines functions only, among them exactly Remove-<Kind>Resource
        and Test-<Kind>Provenance (the kind in Pascal case), and sends no DELETE and no Remove-Item of its own: the delete is Invoke-CleanupDelete.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Kind
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { return [string[]]@('the handler does not parse') }
    $pascal = (@($Kind -split '-' | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) }) -join '')
    $function = @($tree.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
    foreach ($expected in @("Remove-${pascal}Resource", "Test-${pascal}Provenance")) {
        if (@($function | Where-Object { $_ -ceq $expected }).Count -ne 1) { $problem.Add("the handler does not define exactly one $expected") }
    }
    $other = @($tree.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
    if ($other.Count -gt 0 -or $null -ne $tree.BeginBlock -or $null -ne $tree.ProcessBlock -or $null -ne $tree.ParamBlock) { $problem.Add('the handler holds a statement that is not a function definition') }
    if ($Text -cmatch 'DELETE') { $problem.Add('the handler holds a DELETE of its own') }
    if (@($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -imatch '^(Remove-Item|ri|rm|del|rd|rmdir)$' }, $true)).Count -gt 0) { $problem.Add('the handler removes an item itself') }
    [string[]]@($problem)
}

function Get-CoherenceCleanupKind {
    <#
    .SYNOPSIS
        The cleanup kinds that a provider creates, read from its syntax tree: the constant that Add-RestoreCleanupRef gets as -Kind, or the constant that the script variable it names holds.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Text)

    $kind = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { throw [System.FormatException]::new('The source does not parse.') }
    $constant = @{}
    foreach ($assignment in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))) {
        $expression = $(if ($assignment.Right -is [System.Management.Automation.Language.CommandExpressionAst]) { $assignment.Right.Expression } else { $null })
        if ($assignment.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $expression -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $constant[$assignment.Left.VariablePath.UserPath] = $expression.Value }
    }
    foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Add-RestoreCleanupRef' }, $true))) {
        $element = @($command.CommandElements)
        for ($index = 0; $index -lt $element.Count - 1; $index++) {
            if ($element[$index] -isnot [System.Management.Automation.Language.CommandParameterAst] -or $element[$index].ParameterName -cne 'Kind') { continue }
            $value = $element[$index + 1]
            if ($value -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$kind.Add($value.Value) }
            elseif ($value -is [System.Management.Automation.Language.VariableExpressionAst] -and $constant.ContainsKey($value.VariablePath.UserPath)) { [void]$kind.Add($constant[$value.VariablePath.UserPath]) }
        }
    }
    , [string[]]@($kind)
}

function Get-CoherencePathValue {
    <#
    .SYNOPSIS
        The value at a dotted path of a tree of dictionaries, or $null when a part of the path is missing (strict mode throws on a missing member, so the chain tests read through here).
        A scalar is read by plain assignment; a list is read with Get-CoherencePathList.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][string]$Path
    )

    $current = $Node
    foreach ($part in ($Path -split '\.')) {
        if ($current -is [System.Collections.IDictionary] -and $current.Contains($part)) { $current = $current[$part] }
        else { return , $null }
    }
    , $current
}

function Get-CoherencePathList {
    <#
    .SYNOPSIS
        The items of the list at a dotted path of a tree of dictionaries (none when the path is missing or holds no list): read it with @().
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][string]$Path
    )

    $value = Get-CoherencePathValue -Node $Node -Path $Path
    if ($value -is [System.Collections.IEnumerable] -and $value -isnot [string] -and $value -isnot [System.Collections.IDictionary]) {
        foreach ($item in $value) { $item }
    }
}

function Test-CoherenceStepFactShown {
    <#
    .SYNOPSIS
        Whether a discovery report shows the fact that makes an install step satisfied (a step that a plan file may carry as skip-satisfied). The table is written here, from the words of the report
        from the report vocabulary rather than from the engines: arc-onboard needs arc.state connected; the two gateway steps need an attached gateway (arc.gatewayId); connectivity-validate needs a connected Arc agent,
        at least one endpoint check and every endpoint check pass (before Arc is connected the validation still has to follow the onboarding); mars-install and mars-register need
        backup.mars.installed and backup.mars.registered true; defender-review needs defender.state enabled.
        The report shows no fact for mars-encrypt (the owner's passphrase), mars-policy, mabs-protect and provider-register, so those are never shown.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$StepId,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Report
    )

    switch -CaseSensitive ($StepId) {
        'arc-onboard' { return (Get-CoherencePathValue -Node $Report -Path 'arc.state') -ceq 'connected' }
        { $_ -cin @('arc-gateway-create', 'arc-gateway-attach') } {
            $gateway = Get-CoherencePathValue -Node $Report -Path 'arc.gatewayId'
            return ($gateway -is [string] -and $gateway.Trim().Length -gt 0)
        }
        'connectivity-validate' {
            $check = @(Get-CoherencePathList -Node $Report -Path 'connectivity.checks')
            $endpoint = @($check | Where-Object { $_ -is [System.Collections.IDictionary] -and ([string]$_['id']).StartsWith('endpoint-', [System.StringComparison]::Ordinal) -and $_['id'] -cne 'endpoint-gateway-set' })
            return ((Get-CoherencePathValue -Node $Report -Path 'arc.state') -ceq 'connected' -and $endpoint.Count -gt 0 -and @($endpoint | Where-Object { $_['state'] -cne 'pass' }).Count -eq 0)
        }
        'mars-install' { return (Get-CoherencePathValue -Node $Report -Path 'backup.mars.installed') -eq $true }
        'mars-register' { return (Get-CoherencePathValue -Node $Report -Path 'backup.mars.registered') -eq $true }
        'defender-review' { return (Get-CoherencePathValue -Node $Report -Path 'defender.state') -ceq 'enabled' }
        default { return $false }
    }
}

function Get-CoherenceSkipSatisfiedProblem {
    <#
    .SYNOPSIS
        The steps of a plan file that carry the status skip-satisfied although the report does not show their fact. The builder never writes that status; a run may, and a plan that is edited by hand may.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Plan,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Report
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    foreach ($step in @(Get-CoherencePathList -Node $Plan -Path 'steps')) {
        if ($step -isnot [System.Collections.IDictionary] -or $step['status'] -cne 'skip-satisfied') { continue }
        $id = [string]$step['id']
        if (-not (Test-CoherenceStepFactShown -StepId $id -Report $Report)) { $problem.Add("step $id is skip-satisfied and the report does not show its fact") }
    }
    [string[]]$problem.ToArray()
}

function Get-CoherenceChainStepProblem {
    <#
    .SYNOPSIS
        The problems of an install plan against the recommendation that it was built from and the step contract (the kind and the venue of every step id): every recommended step is in the plan
        exactly once with the kind and the venue of the contract, in the recommended order; the plan holds nothing else but provider-register (the plan's own step, never recommended), and that one stands
        first; an optional item is never a step of the plan. Both documents are dictionaries; the contract maps an id to { kind, runsOn }.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Recommendation,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Plan,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Contract
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    $recommended = @(Get-CoherencePathList -Node $Recommendation -Path 'steps' | Where-Object { $_ -is [System.Collections.IDictionary] })
    $planned = @(Get-CoherencePathList -Node $Plan -Path 'steps' | Where-Object { $_ -is [System.Collections.IDictionary] })
    $plannedId = [string[]]@($planned | ForEach-Object { [string]$_['id'] })
    foreach ($item in $recommended) {
        $id = [string]$item['id']
        if (-not $Contract.Contains($id)) { $problem.Add("recommended step $id has no row in the step contract"); continue }
        $row = $Contract[$id]
        if ($item['kind'] -cne $row['kind'] -or $item['runsOn'] -cne $row['runsOn']) { $problem.Add("recommended step $id differs from the step contract in its kind or its venue") }
        $match = @($planned | Where-Object { $_['id'] -ceq $id })
        if ($match.Count -ne 1) { $problem.Add("recommended step $id is not in the plan exactly once"); continue }
        if ($match[0]['kind'] -cne $row['kind'] -or $match[0]['runsOn'] -cne $row['runsOn']) { $problem.Add("plan step $id differs from the step contract in its kind or its venue") }
    }
    foreach ($id in $plannedId) {
        if ($id -cne 'provider-register' -and -not $Contract.Contains($id)) { $problem.Add("plan step $id has no row in the step contract") }
    }
    $own = @($plannedId | Where-Object { $_ -cne 'provider-register' })
    $want = @($recommended | ForEach-Object { [string]$_['id'] })
    if (($own -join ',') -cne ($want -join ',')) { $problem.Add('the steps of the plan, apart from provider-register, are not the recommended steps in their order') }
    if ([array]::IndexOf($plannedId, 'provider-register') -gt 0) { $problem.Add('provider-register is not the first step of the plan') }
    foreach ($item in @(Get-CoherencePathList -Node $Recommendation -Path 'optional' | Where-Object { $_ -is [System.Collections.IDictionary] })) {
        if ($plannedId -ccontains [string]$item['id']) { $problem.Add("optional item $($item['id']) is a step of the plan") }
    }
    [string[]]$problem.ToArray()
}

function Get-CoherenceRecommenderIngestOutcome {
    <#
    .SYNOPSIS
        What a recommendation (a dictionary) decides for the files of a source, in the two words that the ingest rules also answer: the ingest module (the optional item storage-mover-ingest or file-sync-ingest;
        for the finding file-sync-unsupported, which has no item, the one module that its remediation names) and whether the finding smb1-unsupported is there.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Recommendation)

    $word = @('storage-mover-ingest', 'file-sync-ingest')
    $module = @(Get-CoherencePathList -Node $Recommendation -Path 'optional' | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [string]$_['id'] } | Where-Object { $_ -cin $word })
    $finding = @(Get-CoherencePathList -Node $Recommendation -Path 'findings' | Where-Object { $_ -is [System.Collections.IDictionary] })
    if ($module.Count -eq 0) {
        foreach ($entry in @($finding | Where-Object { $_['id'] -ceq 'file-sync-unsupported' })) {
            $named = @($word | Where-Object { ([string]$entry['remediation']).Contains("(module $_)") })
            if ($named.Count -eq 1) { $module = @($named[0]) }
        }
    }
    [pscustomobject]@{ Module = ($module -join ','); Smb1 = (@($finding | Where-Object { $_['id'] -ceq 'smb1-unsupported' }).Count -gt 0) }
}

function Get-CoherenceIngestPathOutcome {
    <#
    .SYNOPSIS
        What the ingest rules decide for the same source, in the same two words, from the answer of Get-IngestPathRecommendation.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Answer)

    $module = $(if ($null -ne $Answer -and $null -ne $Answer.ingestModule) { [string]$Answer.ingestModule } else { '' })
    $smb1 = $null -ne $Answer -and @(@($Answer.findings) | Where-Object { $null -ne $_ -and $_.id -ceq 'smb1-unsupported' }).Count -gt 0
    [pscustomobject]@{ Module = $module; Smb1 = $smb1 }
}

function Get-CoherenceIngestMappingProblem {
    <#
    .SYNOPSIS
        The disagreements between the two outcomes of one source: the public recommendation mapping and the ingest rules that own the mapping.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Recommended,
        [Parameter(Mandatory)][pscustomobject]$Ingest
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    if ($Recommended.Module -cne $Ingest.Module) { $problem.Add("the recommender names the ingest module '$($Recommended.Module)' and the ingest rules name '$($Ingest.Module)'") }
    if ($Recommended.Smb1 -ne $Ingest.Smb1) { $problem.Add('the two disagree about the finding smb1-unsupported') }
    [string[]]$problem.ToArray()
}

function Get-CoherenceFunctionText {
    <#
    .SYNOPSIS
        The text of one top-level function of a script, read from its syntax tree, so that a test can dot-source it without running the script.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )

    $wanted = $Name
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { throw [System.FormatException]::new('The script does not parse.') }
    $found = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $wanted }, $false))
    if ($found.Count -ne 1) { throw [System.InvalidOperationException]::new("The script defines $($found.Count) top-level functions of the wanted name.") }
    $found[0].Extent.Text
}

function Get-CoherenceSourceKindLiteral {
    <#
    .SYNOPSIS
        The words that a source file gives as the kind of a source: every string constant that a hashtable literal holds under the key kind. Discovery builds sources[] from such literals only, so this is
        the list of the kinds that it can write.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Text)

    $word = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { throw [System.FormatException]::new('The source does not parse.') }
    foreach ($table in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true))) {
        foreach ($pair in $table.KeyValuePairs) {
            if ($pair.Item1 -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $pair.Item1.Value -cne 'kind') { continue }
            $value = $pair.Item2
            if ($value -is [System.Management.Automation.Language.PipelineAst] -and $value.PipelineElements.Count -eq 1 -and $value.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                $expression = $value.PipelineElements[0].Expression
                if ($expression -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$word.Add($expression.Value) }
            }
        }
    }
    , [string[]]@($word)
}

function Get-CoherenceCanaryProblem {
    <#
    .SYNOPSIS
        What is missing from the test file of a subject for the canary rule (family Canary): the file plants a canary that is built at run time, with a call of New-ConnectCanary or a literal that starts with
        CANARY- (never a secret-shaped literal, which gitleaks would read). Answers the list of problems; empty when the file plants one.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $problem = [System.Collections.Generic.List[string]]::new()
    $parseError = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseError)
    if (@($parseError).Count -gt 0) { return [string[]]@('the test file does not parse') }
    $build = @($tree.FindAll({
                param($node)
                ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'New-ConnectCanary') -or
                ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -clike 'CANARY-*') -or
                ($node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and $node.Value -clike 'CANARY-*')
            }, $true))
    if ($build.Count -eq 0) { $problem.Add('plants no canary built at run time: no call of New-ConnectCanary and no literal that starts with CANARY-') }
    [string[]]$problem.ToArray()
}

function Get-CoherenceIngestLagProblem {
    <#
    .SYNOPSIS
        The problems of one ingest result: the lag of an ingest path is a measurement and never a finding. The result holds exactly one measurement named ingest.lag,
        with the unit of its registry row (the caller reads the row and passes the unit), the source platform and a number that is not negative, and no finding holds the lag figure: neither the measured
        value as a whole number nor the word lag with a number beside it. Answers the list of problems; empty when the result keeps the rule.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$Unit
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    $list = $(if ($null -ne $Result.PSObject.Properties['measurements']) { @($Result.measurements) } else { @() })
    $lag = @($list | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['name'] -and $_.name -ceq 'ingest.lag' })
    if ($lag.Count -ne 1) { $problem.Add("the result holds $($lag.Count) measurements named ingest.lag, not one") }
    $figure = $null
    if ($lag.Count -eq 1) {
        $measured = $lag[0]
        $measuredUnit = $(if ($null -ne $measured.PSObject.Properties['unit']) { [string]$measured.unit } else { '' })
        $source = $(if ($null -ne $measured.PSObject.Properties['source']) { [string]$measured.source } else { '' })
        $value = $(if ($null -ne $measured.PSObject.Properties['value']) { $measured.value } else { $null })
        if ($measuredUnit -cne $Unit) { $problem.Add("the unit of ingest.lag is '$measuredUnit', not '$Unit'") }
        if ($source -cne 'platform') { $problem.Add("the source of ingest.lag is '$source', not platform") }
        if (($value -isnot [int] -and $value -isnot [long] -and $value -isnot [double]) -or $value -lt 0) { $problem.Add('the value of ingest.lag is not a number that is zero or more') }
        else { $figure = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}', $value) }
    }
    $finding = $(if ($null -ne $Result.PSObject.Properties['findings']) { @($Result.findings) } else { @() })
    foreach ($entry in @($finding | Where-Object { $null -ne $_ })) {
        $name = $(if ($null -ne $entry.PSObject.Properties['id']) { [string]$entry.id } else { '(no id)' })
        foreach ($member in $entry.PSObject.Properties) {
            $text = $(if ($member.Value -is [string]) { $member.Value } else { ConvertTo-Json -InputObject $member.Value -Depth 8 -Compress })
            if ($null -ne $figure -and [regex]::IsMatch($text, '(?<![0-9])' + [regex]::Escape($figure) + '(?![0-9])')) { $problem.Add("the finding '$name' holds the lag figure in $($member.Name)") }
            if ([regex]::IsMatch($text, '(?i)\blag\b[^\r\n]{0,40}[0-9]|[0-9][^\r\n]{0,40}\blag\b')) { $problem.Add("the finding '$name' has a number beside the word lag in $($member.Name)") }
        }
    }
    [string[]]$problem.ToArray()
}

function Get-CoherenceIngestTree {
    <#
    .SYNOPSIS
        A tree of the synthetic ingest fixtures (the Storage Mover tree or the Azure File Sync tree) as an ordered hashtable tree.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('storage-mover', 'file-sync')][string]$Name)

    Read-CoherenceJson -Path (Join-Path (Get-CoherenceRepoRoot) 'tests' 'hybrid-connect' 'fixtures' 'ingest' 'synthetic' "$Name.json")
}

function Add-CoherenceIngestTree {
    <#
    .SYNOPSIS
        Adds to a mock of the kit (New-ConnectMock) the list routes that an ingest reader calls, from a tree of the synthetic fixtures: one route for each address, answered exactly with its api-version.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [Parameter(Mandatory)][ValidateSet('storage-mover', 'file-sync')][string]$Module,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Tree,
        [string]$Subscription = '00000000-0000-0000-0000-000000000000'
    )

    $recorder = $Mock
    $stamp = { param($Value) if ($Value -is [datetime]) { $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) } else { $Value } }
    $route = { param([string]$Path, [string]$Api, $Body) Add-ConnectMockRoute -Mock $recorder -PathPattern ([regex]::Escape("${Path}?$Api") + '\z') -Body $Body }
    if ($Module -ceq 'storage-mover') {
        $api = 'api-version=2024-07-01'
        $base = "/subscriptions/$Subscription/resourceGroups/rg-source/providers/Microsoft.StorageMover"
        & $route "/subscriptions/$Subscription/providers/Microsoft.StorageMover/storageMovers" $api @{ value = @($Tree.movers | ForEach-Object { @{ id = "$base/storageMovers/$($_.name)"; name = $_.name } }) }
        foreach ($mover in $Tree.movers) {
            $moverId = "$base/storageMovers/$($mover.name)"
            & $route $moverId $api @{ id = $moverId; name = $mover.name }
            & $route "$moverId/agents" $api @{ value = @($mover.agents | ForEach-Object { @{ id = "$moverId/agents/$($_.name)"; name = $_.name; properties = @{ agentStatus = $_.agentStatus } } }) }
            & $route "$moverId/projects" $api @{ value = @($mover.projects | ForEach-Object { @{ id = "$moverId/projects/$($_.name)"; name = $_.name } }) }
            foreach ($project in $mover.projects) {
                $projectId = "$moverId/projects/$($project.name)"
                & $route "$projectId/jobDefinitions" $api @{ value = @($project.jobDefinitions | ForEach-Object { @{ id = "$projectId/jobDefinitions/$($_.name)"; name = $_.name } }) }
                foreach ($definition in $project.jobDefinitions) {
                    $definitionId = "$projectId/jobDefinitions/$($definition.name)"
                    $runs = @($definition.runs | ForEach-Object {
                            @{ id = "$definitionId/jobRuns/$($_.name)"; name = $_.name; properties = @{ status = $_.status; executionStartTime = (& $stamp $_.start); executionEndTime = (& $stamp $_.end); lastStatusUpdate = (& $stamp $_.end) } }
                        })
                    & $route "$definitionId/jobRuns" $api @{ value = $runs }
                }
            }
        }
        return
    }
    $api = 'api-version=2022-09-01'
    $base = "/subscriptions/$Subscription/resourceGroups/rg-source/providers/Microsoft.StorageSync"
    & $route "/subscriptions/$Subscription/providers/Microsoft.StorageSync/storageSyncServices" $api @{ value = @($Tree.services | ForEach-Object { @{ id = "$base/storageSyncServices/$($_.name)"; name = $_.name } }) }
    foreach ($service in $Tree.services) {
        $serviceId = "$base/storageSyncServices/$($service.name)"
        & $route $serviceId $api @{ id = $serviceId; name = $service.name }
        & $route "$serviceId/registeredServers" $api @{ value = @($service.registeredServers | ForEach-Object { @{ id = "$serviceId/registeredServers/$($_.name)"; name = $_.name; properties = @{ lastHeartBeat = (& $stamp $_.lastHeartBeat) } } }) }
        & $route "$serviceId/syncGroups" $api @{ value = @($service.syncGroups | ForEach-Object { @{ id = "$serviceId/syncGroups/$($_.name)"; name = $_.name } }) }
        foreach ($group in $service.syncGroups) {
            $groupId = "$serviceId/syncGroups/$($group.name)"
            $endpoints = @($group.serverEndpoints | ForEach-Object {
                    $status = @{ uploadStatus = @{ lastSyncSuccessTimestamp = (& $stamp $_.uploadSuccess) }; downloadStatus = @{ lastSyncSuccessTimestamp = (& $stamp $_.downloadSuccess) } }
                    if ($null -ne $_.combinedHealth) { $status['combinedHealth'] = $_.combinedHealth }
                    @{ id = "$groupId/serverEndpoints/$($_.name)"; name = $_.name; properties = @{ syncStatus = $status } }
                })
            & $route "$groupId/serverEndpoints" $api @{ value = $endpoints }
        }
    }
}

function New-CoherenceIngestContext {
    <#
    .SYNOPSIS
        A protect context for the ingest readers, from the real New-StageContext (the twin network id is a placeholder that the context accepts).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [string]$Subscription = '00000000-0000-0000-0000-000000000000'
    )

    $base = "/subscriptions/$Subscription/resourceGroups/rg-twin/providers"
    $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-ingest" } } }
    New-StageContext -Stage protect -RunId 'ingest-001' -SubscriptionId $Subscription -Region 'westus3' -SourceCellRg 'rg-source' -TwinRg 'rg-twin' -CellType validation-twin -ArtifactsDir $ArtifactsDir `
        -Stage1Result $stage1 -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5))
}

function Get-CoherenceIngestResult {
    <#
    .SYNOPSIS
        The result of one ingest reader (Get-StorageMoverIngestResult or Get-FileSyncIngestResult of IngestPath.psm1) over a tree of the synthetic fixtures, with the az of the kit under the real wrapper: { Result, Mock }.
        Call it from a Pester block that has imported ScanEngine.Common, IngestPath and StageOrchestrator, because it registers the mock of az there.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('storage-mover', 'file-sync')][string]$Module,
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [hashtable]$Option = @{},
        [datetime]$Now = [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc),
        [System.Collections.IDictionary]$Tree = $null
    )

    $mock = New-ConnectMock
    $source = $(if ($null -ne $Tree) { $Tree } else { Get-CoherenceIngestTree -Name $Module })
    Add-CoherenceIngestTree -Mock $mock -Module $Module -Tree $source
    $context = New-CoherenceIngestContext -ArtifactsDir $ArtifactsDir
    $result = $(if ($Module -ceq 'storage-mover') { Get-StorageMoverIngestResult -Context $context -Option $Option -Now $Now } else { Get-FileSyncIngestResult -Context $context -Option $Option -Now $Now })
    [pscustomobject]@{ Result = $result; Mock = $mock }
}

function Get-CoherenceWorldProblem {
    <#
    .SYNOPSIS
        The problems of one restore-provider world: every cleanupRefs[] entry is the Azure resource id of a resource in the twin group of the
        twin subscription (none names a host path or carries a #forge-staging suffix); a call that sent a command to the restore host, or adopted the result of one, carries exactly one info finding host-staging with the host,
        the path, the run id and the removal command, and a call that did neither carries none; every DELETE that the world sent went to the staging container of the run in the twin group: a folder on a host is reported
        and never deleted. Answers the list of problems; empty when the world keeps the rules. The title of the finding is the one that mars-restore writes (Staging folder <path> for run <run id>).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$TwinGroup,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][bool]$HostCalled,
        [AllowEmptyCollection()][string[]]$DeleteUrl = @()
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    $twinScope = '^/subscriptions/' + [regex]::Escape($SubscriptionId) + '/resourceGroups/' + [regex]::Escape($TwinGroup) + '/providers/[A-Za-z0-9.]+/[A-Za-z0-9/._-]+\z'
    $ref = $(if ($null -ne $Result.PSObject.Properties['cleanupRefs']) { @($Result.cleanupRefs) } else { @() })
    $number = 0
    foreach ($entry in @($ref | Where-Object { $null -ne $_ })) {
        $number++
        $id = $(if ($null -ne $entry.PSObject.Properties['resourceId']) { [string]$entry.resourceId } else { '' })
        if ($id.Length -eq 0) { $problem.Add("cleanup ref $number has no resource id"); continue }
        if ($id.Contains('\') -or $id.Contains('#') -or $id -match '^[A-Za-z]:' -or $id -match '(?i)forge-staging') { $problem.Add("cleanup ref $number names a host path or a staging suffix"); continue }
        if (-not [regex]::IsMatch($id, $twinScope, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { $problem.Add("cleanup ref $number is not an Azure resource id of the twin scope") }
    }
    $finding = $(if ($null -ne $Result.PSObject.Properties['findings']) { @($Result.findings) } else { @() })
    $staging = @($finding | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['id'] -and $_.id -ceq 'host-staging' })
    if ($HostCalled) {
        if ($staging.Count -ne 1) { $problem.Add("the world made a host call and carries $($staging.Count) host-staging findings, not one") }
        else {
            $note = $staging[0]
            $text = { param([string]$Name) if ($null -ne $note.PSObject.Properties[$Name]) { [string]$note.PSObject.Properties[$Name].Value } else { '' } }
            $title = & $text 'title'
            $removal = & $text 'remediation'
            if ((& $text 'severity') -cne 'info') { $problem.Add('the host-staging finding is not info') }
            if ((& $text 'resourceRef').Length -eq 0) { $problem.Add('the host-staging finding names no host') }
            $parts = [regex]::Match($title, '^Staging folder (?<path>.+) for run (?<run>.+)\z')
            if (-not $parts.Success) { $problem.Add('the title of the host-staging finding names no path and no run id') }
            elseif ($parts.Groups['run'].Value -cne $RunId) { $problem.Add('the host-staging finding names another run id') }
            if ($removal -cnotmatch ('MarsHostRestore\.ps1 -Mode Cleanup -RunId ' + [regex]::Escape($RunId)) -and $removal -cnotmatch 'already removed') { $problem.Add('the host-staging finding gives no removal command') }
        }
    }
    elseif ($staging.Count -gt 0) { $problem.Add('the world made no host call and carries a host-staging finding') }
    $container = '(?i)^(https://management\.azure\.com)?/subscriptions/' + [regex]::Escape($SubscriptionId) + '/resourceGroups/' + [regex]::Escape($TwinGroup) + '/providers/Microsoft\.Storage/storageAccounts/[A-Za-z0-9]+/blobServices/default/containers/restore-' + [regex]::Escape($RunId) + '\?api-version=[0-9-]+\z'
    foreach ($url in $DeleteUrl) {
        if (-not [regex]::IsMatch($url, $container)) { $problem.Add('a DELETE went to something that is not the staging container of the run in the twin group') }
    }
    [string[]]$problem.ToArray()
}

function New-CoherenceWorldFact {
    <#
    .SYNOPSIS
        The made-up identities of a world of mars-restore: a subscription, the twin, source and host groups, a source vault with one backup item, a target account, a restore host (a virtual machine), a passphrase secret, and the
        staging container and folder of a run. Nothing here is real.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([string]$RunId = 'dr-20261110-0a1b2c3d')

    $sub = '11111111-1111-1111-1111-111111111111'
    $twin = 'rg-forge-conn-twin'
    $source = 'rg-cell-source'
    $hostGroup = 'rg-restore-host'
    $vault = "/subscriptions/$sub/resourceGroups/$source/providers/Microsoft.RecoveryServices/vaults/rsv-source"
    $account = "/subscriptions/$sub/resourceGroups/$twin/providers/Microsoft.Storage/storageAccounts/sttwin01"
    [pscustomobject]@{
        Sub           = $sub
        Run           = $RunId
        TwinRg        = $twin
        SourceRg      = $source
        Principal     = '33333333-3333-3333-3333-333333333333'
        VaultId       = $vault
        AccountId     = $account
        HostId        = "/subscriptions/$sub/resourceGroups/$hostGroup/providers/Microsoft.Compute/virtualMachines/vm-mars-01"
        SecretUri     = 'https://kv-forge-test.vault.azure.net/secrets/mars-passphrase'
        KeyVaultId    = "/subscriptions/$sub/resourceGroups/rg-keys/providers/Microsoft.KeyVault/vaults/kv-forge-test"
        ItemId        = "$vault/backupFabrics/Azure/protectionContainers/mab-vm-mars-01/protectedItems/files-01"
        ContainerName = "restore-$RunId"
        ContainerId   = "$account/blobServices/default/containers/restore-$RunId"
        StagingPath   = "C:\ProgramData\ForgeConnect\restore-staging\$RunId"
    }
}

function New-CoherenceHostJson {
    <#
    .SYNOPSIS
        What MarsHostRestore.ps1 prints as its one JSON line, for a world: a completed restore (or an ok check) of the made-up host, with members of the case replaced by Override.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Fact,
        [ValidateSet('Check', 'Restore')][string]$Mode = 'Restore',
        [hashtable]$Override = @{}
    )

    $answer = [ordered]@{
        mode = $Mode; state = 'completed'; reason = ''; recoveryPointTime = '2026-11-08T01:00:00Z'
        jobStartedAt = '2026-11-10T18:01:00Z'; jobCompletedAt = '2026-11-10T18:06:00Z'; uploadCompletedAt = '2026-11-10T18:07:30Z'
        fileCount = 12; bytes = 3456; stagingPath = $Fact.StagingPath; stagingRemoved = $true; stagingRemaining = 0
    }
    if ($Mode -ceq 'Check') {
        $answer['state'] = 'ok'; $answer['windows'] = $true; $answer['serverCore'] = $false; $answer['agentPresent'] = $true; $answer['agentVersion'] = '2.0.9262.0'; $answer['credentialSource'] = 'none'
    }
    foreach ($name in $Override.Keys) { $answer[$name] = $Override[$name] }
    ConvertTo-Json -InputObject $answer -Compress
}

function Get-CoherenceWorldRoute {
    <#
    .SYNOPSIS
        The routes of one healthy world of mars-restore, for the kit's fake az: the reads of the source vault, the backup items and the recovery points, the host virtual machine, the secret versions, the role definitions and Resource Graph,
        and the two Run Command answers (the check and the restore). The staging container is not here: New-CoherenceWorldMock holds it, because it has a state.
        With Canary (form A of the Canary family) every answer holds the canary as two extra members (canaryNote and password) and the line of noise in front of the JSON of the host holds it too; HostMember puts it
        into the members of the JSON that the host prints as well, which a provider has to refuse.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Fact,
        [string]$RestoreJson = '',
        [string]$Canary = '',
        [switch]$HostMember
    )

    $item = $Fact.ItemId
    $noise = $(if ($Canary.Length -gt 0) { "a line of noise $Canary" } else { 'a line of noise' })
    $answer = { param([string]$Json) @{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; level = 'Info'; message = "$noise`n$Json" }) } }
    $extra = $(if ($Canary.Length -gt 0 -and $HostMember) { @{ canaryNote = $Canary; password = $Canary } } else { @{} })
    $restore = $(if ($RestoreJson.Length -gt 0) { $RestoreJson } else { New-CoherenceHostJson -Fact $Fact -Override $extra })
    $points = @(
        @{ id = "$item/recoveryPoints/20261106"; properties = @{ recoveryPointTime = '2026-11-06T01:00:00Z' } }
        @{ id = "$item/recoveryPoints/20261108"; properties = @{ recoveryPointTime = '2026-11-08T01:00:00Z' } }
        @{ id = "$item/recoveryPoints/20261107"; properties = @{ recoveryPointTime = '2026-11-07T01:00:00Z' } }
    )
    $route = [hashtable[]]@(
        @{ Method = 'GET'; PathPattern = 'vaults/rsv-source\?api-version'; Body = @{ location = 'westus'; properties = @{ publicNetworkAccess = 'Enabled'; privateEndpointConnections = @() } } }
        @{ Method = 'GET'; PathPattern = 'Microsoft\.Resources/tags/default'; Body = @{ properties = @{ tags = @{} } } }
        @{ Method = 'GET'; PathPattern = 'Microsoft\.Authorization/permissions'; Body = @{ value = @(@{ actions = @('*'); notActions = @() }) } }
        @{ Method = 'GET'; PathPattern = '/backupProtectionContainers'; Body = @{ value = @(@{ properties = @{ friendlyName = 'vm-mars-01.contoso.com' } }) } }
        @{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $item; properties = @{ friendlyName = 'vm-mars-01.contoso.com' } }) } }
        @{ Method = 'GET'; PathPattern = '/recoveryPoints'; Body = @{ value = $points } }
        @{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mars-01\?api-version'; Body = @{ properties = @{ storageProfile = @{ osDisk = @{ osType = 'Windows' } }; instanceView = @{ statuses = @(@{ code = 'PowerState/running' }) } } } }
        @{ Method = 'GET'; PathPattern = 'kv-forge-test\.vault\.azure\.net/secrets/mars-passphrase/versions'; Body = @{ value = @(@{ id = 'v1'; attributes = @{ enabled = $true; exp = ([DateTimeOffset]::UtcNow.AddDays(30).ToUnixTimeSeconds()) } }) } }
        @{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; BodyPattern = 'microsoft\.keyvault/vaults'; Body = @{ data = @(@{ id = $Fact.KeyVaultId }); resultTruncated = 'false' } }
        @{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; BodyPattern = 'microsoft\.recoveryservices/vaults'; Body = @{ data = @(@{ id = $Fact.VaultId }); resultTruncated = 'false' } }
        @{ Method = 'GET'; PathPattern = 'roleDefinitions\?api-version.*Storage Blob Data Contributor'; Body = @{ value = @(@{ id = "/subscriptions/$($Fact.Sub)/providers/Microsoft.Authorization/roleDefinitions/aaaaaaaa-0000-0000-0000-000000000001" }) } }
        @{ Method = 'GET'; PathPattern = 'roleDefinitions\?api-version.*Key Vault Secrets User'; Body = @{ value = @(@{ id = "/subscriptions/$($Fact.Sub)/providers/Microsoft.Authorization/roleDefinitions/aaaaaaaa-0000-0000-0000-000000000002" }) } }
        @{ Method = 'POST'; PathPattern = 'virtualMachines/vm-mars-01/runCommand'; BodyPattern = '-Mode Check'; Body = (& $answer (New-CoherenceHostJson -Fact $Fact -Mode Check -Override $extra)) }
        @{ Method = 'POST'; PathPattern = 'virtualMachines/vm-mars-01/runCommand'; BodyPattern = '-Mode Restore'; Body = (& $answer $restore) }
    )
    if ($Canary.Length -gt 0) { foreach ($entry in $route) { if ($entry.ContainsKey('Body')) { Add-CoherenceCanaryMember -Node $entry['Body'] -Canary $Canary } } }
    $route
}

function New-CoherenceWorldMock {
    <#
    .SYNOPSIS
        The fake az of a world: the kit's New-ConnectMock over the given routes, plus ONE staging container that has a state, so that the real cleanup executor and the real handler can read it, prove it and delete it.
        The container is absent at the start, or present with Metadata when that is given. A PUT of the container makes it present with the metadata of the body, a DELETE removes it, and a read answers what the state is.
        Returns { State, Container }: State is the recorder of the kit (read it with Get-ConnectMockCall), Container counts the PUT and DELETE calls of the container. Call it from a Pester block that has imported ScanEngine.Common.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable[]]$Route,
        [Parameter(Mandatory)][string]$ContainerPattern,
        [AllowNull()][System.Collections.IDictionary]$Metadata = $null
    )

    $state = New-ConnectMock -Route $Route
    $container = [pscustomobject]@{ Exists = ($null -ne $Metadata); Metadata = $Metadata; Put = 0; Delete = 0; Read = $null }
    Add-ConnectMockRoute -Mock $state -Method PUT -PathPattern "$ContainerPattern\?api-version" -Body @{ properties = @{} }
    Add-ConnectMockRoute -Mock $state -Method DELETE -PathPattern "$ContainerPattern\?api-version" -Json ''
    # A closure sees no function by name: the kit's two functions that it needs are carried in as variables, as New-ConnectMock carries its handler.
    $addRoute = ${function:Add-ConnectMockRoute}
    $refresh = {
        if ($null -ne $container.Read) { [void]$state.Routes.Remove($container.Read) }
        if ($container.Exists) { & $addRoute -Mock $state -PathPattern "$ContainerPattern\?api-version" -Body @{ properties = @{ metadata = $container.Metadata } } }
        else { & $addRoute -Mock $state -PathPattern "$ContainerPattern\?api-version" -Status 404 -Code 'ContainerNotFound' }
        $container.Read = $state.Routes[$state.Routes.Count - 1]
    }.GetNewClosure()
    & $refresh
    $handler = ${function:Invoke-ConnectMockAz}
    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $text = @($args | ForEach-Object { "$_" })
            $method = 'GET'
            $url = ''
            for ($index = 0; $index -lt $text.Count - 1; $index++) {
                if ($text[$index] -ceq '--method') { $method = $text[$index + 1].ToUpperInvariant() }
                if ($text[$index] -ceq '--url') { $url = $text[$index + 1] }
            }
            $answer = & $handler $state $text
            if ($url -match $ContainerPattern) {
                if ($method -ceq 'PUT') {
                    $container.Put++
                    $container.Exists = $true
                    $sent = $state.Calls[$state.Calls.Count - 1].Body
                    $container.Metadata = $(if ($null -ne $sent) { ($sent | ConvertFrom-Json -AsHashtable).properties.metadata } else { $null })
                    & $refresh
                }
                elseif ($method -ceq 'DELETE') {
                    $container.Delete++
                    $container.Exists = $false
                    & $refresh
                }
            }
            $answer
        }.GetNewClosure())
    [pscustomobject]@{ State = $state; Container = $container }
}

function Add-CoherenceCanaryMember {
    <#
    .SYNOPSIS
        Puts a canary into every object of a tree of mocked answers: each dictionary gets the two extra members canaryNote and password, whatever else it holds. A subject has no reason to read either member
        of an answer of a service, so a copy of one into a result, a finding, a stream or a file is a leak. The tree is changed in place and nothing is returned.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Node,
        [Parameter(Mandatory)][string]$Canary
    )

    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($key in @($Node.Keys)) { Add-CoherenceCanaryMember -Node $Node[$key] -Canary $Canary }
        $Node['canaryNote'] = $Canary
        $Node['password'] = $Canary
    }
    elseif ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string]) {
        foreach ($item in $Node) { Add-CoherenceCanaryMember -Node $item -Canary $Canary }
    }
}

function Add-CoherenceCanaryRoute {
    <#
    .SYNOPSIS
        Puts a canary into the body of every route of a mock of the kit (New-ConnectMock) that answers with a body (a failure route and a route that answers with text hold none).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [Parameter(Mandatory)][string]$Canary
    )

    foreach ($route in $Mock.Routes) {
        if ($route.Kind -ceq 'body' -and $null -ne $route.Body) { Add-CoherenceCanaryMember -Node $route.Body -Canary $Canary }
    }
}

function Invoke-CoherenceObserved {
    <#
    .SYNOPSIS
        Runs a script block with every stream on and keeps what came out of it in four places: the objects that it returned, the text of the errors that it raised (what Out-String shows of each, the message of
        each and the message of a throw), the text of every other stream (warning, verbose, debug, information and host output), and the paths of the files under the given folders. Answers { Output, Error, Stream, File }.
        The verbose, debug and information preferences are set in the global scope for the run and put back afterwards, because a function of a module reads its preference there and never in the scope of the caller.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][scriptblock]$Script,
        [string[]]$Folder = @()
    )

    $preference = 'VerbosePreference', 'DebugPreference', 'InformationPreference'
    $before = @{}
    foreach ($name in $preference) { $before[$name] = Get-Variable -Scope Global -Name $name -ValueOnly }
    $returned = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()
    $stream = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($name in $preference) { Set-Variable -Scope Global -Name $name -Value 'Continue' }
        try {
            & $Script *>&1 | ForEach-Object {
                $item = $_
                if ($item -is [System.Management.Automation.ErrorRecord]) { $failed.Add(($item | Out-String)); $failed.Add([string]$item.Exception.Message) }
                elseif ($item -is [System.Management.Automation.WarningRecord] -or $item -is [System.Management.Automation.VerboseRecord] -or $item -is [System.Management.Automation.DebugRecord]) { $stream.Add([string]$item.Message) }
                elseif ($item -is [System.Management.Automation.InformationRecord]) { $stream.Add([string]$item.MessageData) }
                else { $returned.Add($item) }
            }
        }
        catch {
            $failed.Add(($_ | Out-String))
            $failed.Add([string]$_.Exception.Message)
        }
    }
    finally {
        foreach ($name in $preference) { Set-Variable -Scope Global -Name $name -Value $before[$name] }
    }
    $file = @(foreach ($path in $Folder) { if (Test-Path -LiteralPath $path -PathType Container) { Get-ChildItem -LiteralPath $path -Recurse -File | ForEach-Object { $_.FullName } } })
    [pscustomobject]@{ Output = $returned.ToArray(); Error = $failed.ToArray(); Stream = $stream.ToArray(); File = $file }
}

function Get-CoherenceCanaryLeak {
    <#
    .SYNOPSIS
        Where a canary shows up in what a subject produced (an observation of Invoke-CoherenceObserved): in a returned object (result, finding, evidence pointer: searched as its JSON), in an error, in a stream, in the name
        of a file or in the content of one. A canary is found by the runs of 14 or more hex digits that New-ConnectCanary builds into it (a jwt holds three, so a leak of one part of it counts). Answers one line for each
        place and run that holds one; empty when the subject kept the rule.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string[]]$Canary,
        [Parameter(Mandatory)][pscustomobject]$Observation
    )

    $key = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($text in $Canary) {
        $run = [regex]::Matches($text, '[0-9a-f]{14,}')
        if ($run.Count -eq 0) { [void]$key.Add($text) }
        foreach ($entry in $run) { [void]$key.Add($entry.Value) }
    }
    $place = [ordered]@{
        'a returned object' = @($Observation.Output | ForEach-Object { if ($_ -is [string]) { $_ } else { ConvertTo-Json -InputObject $_ -Depth 20 -Compress } })
        'an error'          = @($Observation.Error)
        'a stream'          = @($Observation.Stream)
        'a file name'       = @($Observation.File)
        'a file'            = @($Observation.File | ForEach-Object { if (Test-Path -LiteralPath $_ -PathType Leaf) { [System.IO.File]::ReadAllText($_) } })
    }
    $leak = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $place.Keys) {
        foreach ($run in $key) {
            if (@($place[$name] | Where-Object { $null -ne $_ -and ([string]$_).Contains($run) }).Count -gt 0) { $leak.Add("the canary $run reached $name") }
        }
    }
    [string[]]$leak.ToArray()
}

function Expand-CoherenceToken {
    <#
    .SYNOPSIS
        A copy of the data of a test row (dictionaries, lists and text) in which every key of the map is replaced by its value wherever it occurs in a text. The rows of the canary tests are data only: a script block in
        a row would read variables that only the It assigns, which the discovery rule of tests/unit/meta refuses, so a row names the canary as the text {canary} and this function puts it in.
        A list comes back as one list, also when it holds one item (the unary comma), so call it without @().
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][hashtable]$Map
    )

    if ($Value -is [string]) {
        $text = $Value
        foreach ($key in $Map.Keys) { $text = $text.Replace([string]$key, [string]$Map[$key]) }
        return $text
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = @{}
        foreach ($key in $Value.Keys) { $copy[$key] = Expand-CoherenceToken -Value $Value[$key] -Map $Map }
        return $copy
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $list.Add((Expand-CoherenceToken -Value $item -Map $Map)) }
        return , $list.ToArray()
    }
    $Value
}
