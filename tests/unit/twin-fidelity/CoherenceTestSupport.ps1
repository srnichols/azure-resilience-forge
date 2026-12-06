#Requires -Version 7.4

# The shared setup of the coherence tests: Coherence.Tests.ps1, Coherence.Data.Tests.ps1 and Coherence.Chain.Tests.ps1. Each of them dot-sources this file from its own
# BeforeDiscovery (for the data of its -ForEach) and from its own BeforeAll (for the functions). Nothing here runs when it is loaded: it holds constants and functions, no import, no file write and no
# environment change, so a second load costs nothing and cannot leak a module.
#
# A rule is a function that returns the problems it finds, one closed word for each (an empty list when there is none), so that a test can run it on the real file and on a made-up copy that breaks it:
# a rule that cannot fail proves nothing. The nine modules are read BY PATH (a test over the real catalog pins today's catalog, and another group adds a deploy module).

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'A rule takes the arguments of the facts that it judges')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Copy-* and New-* here build test data and change no state of the repository')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'A rule is named for what it finds, and a test reads the name as a sentence')]
param()

$script:CoherenceRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..' '..')).Path

# ---- the facts of the group that the rules read (ONE place each) ----

# The nine modules of the stage deploy that this group added, in the order of the chain, with the weight and the maturity that the descriptors give them.
$script:CoherenceModuleFact = [ordered]@{
    'topology-reader'   = @{ Weight = 1; Maturity = 'ga' }
    'twin-builder'      = @{ Weight = 1; Maturity = 'ga' }
    'isolated-reip'     = @{ Weight = 1; Maturity = 'ga' }
    'twin-stack'        = @{ Weight = 1; Maturity = 'ga' }
    'twin-guardrails'   = @{ Weight = 1; Maturity = 'ga' }
    'drift-engine'      = @{ Weight = 1; Maturity = 'ga' }
    'confidential-twin' = @{ Weight = 0; Maturity = 'preview' }
    'template-derive'   = @{ Weight = 0; Maturity = 'ga' }
    'avm-blocks'        = @{ Weight = 0; Maturity = 'preview' }
}
$script:CoherenceModuleId = [string[]]@($script:CoherenceModuleFact.Keys)
# The six modules whose weight is 1 (the chain that a drill cannot do without) and the three whose weight is 0: both lists are read from the table above.
$script:CoherenceChainId = [string[]]@($script:CoherenceModuleId | Where-Object { $script:CoherenceModuleFact[$_].Weight -eq 1 })
$script:CoherenceOffId = [string[]]@($script:CoherenceModuleId | Where-Object { $script:CoherenceModuleFact[$_].Weight -eq 0 })
$script:CoherenceCellType = [string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
# The scopes of identityRoles[] of a stage-module descriptor (the stage-module specification, Descriptor); a test compares this list with the schema.
$script:CoherenceRoleScope = [string[]]@('twin-rg', 'workspace', 'subscription', 'vault', 'source', 'storage', 'key', 'ledger')
# No identity receives Owner or Azure Deployment Stack Owner.
$script:CoherenceForbiddenRole = [string[]]@('Owner', 'Azure Deployment Stack Owner')
$script:CoherenceStatusWord = [string[]]@('in-development', 'available')

# A made-up entrypoint for the controls of the pre-flight reader: two ids in the -Preflight block (one through a row builder that the block calls), one literal outside the block and one in a function that nothing calls.
$script:CoherencePlantedEntrypoint = @'
param([Parameter(Mandatory)]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
function Get-RowText { param($Name) 'unavailable-' + $Name }
function Get-NeverCalled { 'only-in-an-uncalled-function' }
if ($Preflight) {
    $row = { param([bool]$Ok, [string]$Id) [pscustomobject]@{ id = $Id; ok = $Ok } }
    $rows = @()
    $rows += & $row $true 'quota'
    $rows += & $row $false (Get-RowText 'twin-group-conflict')
    return $rows
}
$outside = 'only-outside-the-block'
'@

# The prerequisites that three modules keep as a statement for the person who enables them and that their entrypoints do not return as a check: a NAMED exemption, each with its reason,
# that fails the day the entrypoint returns the id (the exemption is then stale) and the day the descriptor stops listing it. The test of each of the three modules pins the ids as they are
# (ConfidentialTwin.Tests.ps1, TemplateDerive.Tests.ps1 and AvmBlocks.Tests.ps1: not in this repository yet). Not settled: the entrypoints should return their prerequisites, or the descriptors should say that they are documentation.
$script:CoherencePrerequisiteExemption = [ordered]@{
    'confidential-twin' = [ordered]@{
        'restore-disk-encryption-set' = 'a preview restore constraint that the person who enables the module meets; the module checks nothing of it'
        'restore-two-step'            = 'a preview restore constraint: the module restores nothing'
        'backup-series'               = 'a preview backup constraint that the default size pattern honours; the module checks nothing of it'
    }
    'template-derive'   = [ordered]@{
        'export-role' = 'the export permission is the role of the person who exports (an identityRoles entry); the module does not read it and answers export-error when the export is refused'
    }
    'avm-blocks'        = [ordered]@{
        'registry-access' = 'the reachability of the public registry is found when the module runs and reported as registry-unreachable, not as a row of the pre-flight'
    }
}

# ---- paths and readers ----

function Get-CoherencePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string[]]$Part)

    $path = $script:CoherenceRoot
    foreach ($segment in $Part) { $path = Join-Path $path $segment }
    $path
}

function Get-CoherenceDescriptorPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)

    Get-CoherencePath -Part @('src', 'manifests', 'catalog', 'stage-modules', 'deploy', ($Id + '.json'))
}

function Get-CoherenceEntrypointPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)

    Get-CoherencePath -Part @('src', 'scripts', 'dr-pipeline', 'stage-modules', 'deploy', ($Id + '.ps1'))
}

function Get-CoherenceSchemaPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Get-CoherencePath -Part @('src', 'manifests', 'schema', 'stage-module-descriptor.schema.json')
}

function Read-CoherenceDescriptorText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)

    [System.IO.File]::ReadAllText((Get-CoherenceDescriptorPath -Id $Id))
}

function Get-CoherenceMember {
    # A member of an object, or nothing: a member that is not there never throws under strict mode, and an object that is no object has none.
    [CmdletBinding()]
    param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $Object) { return }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return }
    $property.Value
}

function Copy-CoherenceDescriptorText {
    # The text of a descriptor after a mutation: a deep copy read back from JSON and written again, so that a made-up copy never touches the file.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][scriptblock]$Mutate)

    $copy = ConvertFrom-Json -InputObject (Read-CoherenceDescriptorText -Id $Id) -Depth 30
    & $Mutate $copy
    ConvertTo-Json -InputObject $copy -Depth 30
}

function Get-CoherenceKnownRole {
    # The names of the built-in roles that a descriptor may name: the five of tests/twin-fidelity/fixtures/known-roles.json, written by hand from the list of Azure built-in roles. This list is the one source of a role fact.
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $known = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-CoherencePath -Part @('tests', 'twin-fidelity', 'fixtures', 'known-roles.json')))) -Depth 30
    [string[]]@($known.roles | ForEach-Object { [string]$_.name })
}

# ---- rule: a descriptor ----

function Get-CoherenceDescriptorProblem {
    # What is wrong with the text of one descriptor under the rules of the coherence tests: the schema, the id, the stage, the class, the group, the tier, native, the weight, the maturity, the status, the script and
    # the roles. One closed word for each broken rule.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string[]]$KnownRole
    )

    $found = [System.Collections.Generic.List[string]]::new()
    $descriptor = $null
    try { $descriptor = ConvertFrom-Json -InputObject $Text -Depth 30 -ErrorAction Stop }
    catch { return [string[]]@('not-json') }
    if ($descriptor -isnot [System.Management.Automation.PSCustomObject]) { return [string[]]@('not-an-object') }
    if (-not (Test-Json -Json $Text -SchemaFile (Get-CoherenceSchemaPath) -ErrorAction SilentlyContinue)) { $found.Add('schema') }
    $fact = $script:CoherenceModuleFact[$Id]
    if ((Get-CoherenceMember -Object $descriptor -Name 'id') -isnot [string] -or -not [string]::Equals([string]$descriptor.id, $Id, [System.StringComparison]::Ordinal)) { $found.Add('id') }
    foreach ($pair in @(@('stage', 'deploy'), @('class', 'twin-builder'), @('group', 'twin-fidelity'), @('tier', 'P2'))) {
        $value = Get-CoherenceMember -Object $descriptor -Name $pair[0]
        if ($value -isnot [string] -or -not [string]::Equals($value, $pair[1], [System.StringComparison]::Ordinal)) { $found.Add($pair[0]) }
    }
    $native = Get-CoherenceMember -Object $descriptor -Name 'native'
    if ($native -isnot [bool] -or -not $native) { $found.Add('native') }
    $weight = Get-CoherenceMember -Object $descriptor -Name 'weight'
    if ($weight -isnot [ValueType] -or $weight -is [bool] -or [double]$weight -ne [double]$fact.Weight) { $found.Add('weight') }
    $maturity = Get-CoherenceMember -Object $descriptor -Name 'maturity'
    if ($maturity -isnot [string] -or -not [string]::Equals($maturity, [string]$fact.Maturity, [System.StringComparison]::Ordinal)) { $found.Add('maturity') }
    $status = Get-CoherenceMember -Object $descriptor -Name 'status'
    if ($status -isnot [string] -or $script:CoherenceStatusWord -cnotcontains $status) { $found.Add('status') }
    $entry = Get-CoherenceMember -Object (Get-CoherenceMember -Object $descriptor -Name 'implementation') -Name 'script'
    if ($entry -isnot [string] -or -not [string]::Equals($entry, ($Id + '.ps1'), [System.StringComparison]::Ordinal)) { $found.Add('script') }
    foreach ($role in @(Get-CoherenceMember -Object $descriptor -Name 'identityRoles')) {
        if ($role -isnot [System.Management.Automation.PSCustomObject]) { $found.Add('role-shape'); continue }
        $scope = Get-CoherenceMember -Object $role -Name 'scope'
        if ($scope -isnot [string] -or $script:CoherenceRoleScope -cnotcontains $scope) { $found.Add('role-scope') }
        $kind = Get-CoherenceMember -Object $role -Name 'kind'
        $name = Get-CoherenceMember -Object $role -Name 'name'
        if ($kind -ceq 'builtin') { if ($name -isnot [string] -or $KnownRole -cnotcontains $name) { $found.Add('role-unknown-builtin') } }
        elseif ($kind -ceq 'custom') { if (@(Get-CoherenceMember -Object $role -Name 'actions').Count -eq 0) { $found.Add('role-custom-actions') } }
        else { $found.Add('role-kind') }
        if ($name -is [string] -and $script:CoherenceForbiddenRole -contains $name) { $found.Add('role-forbidden') }
    }
    [string[]]@($found | Select-Object -Unique)
}

# ---- rule: the prerequisites ----

function Get-CoherenceStageRowProblem {
    # The rows that Resolve-StageProfile gave for the stage deploy and one CELL type, judged for the nine modules only (the resolver reads the whole catalog, and another group adds deploy modules): each id once, and each
    # row disabled, advisory, not required, from the default of its descriptor, of class twin-builder and with the weight of the table.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    $found = [System.Collections.Generic.List[string]]::new()
    $mine = @($Row | Where-Object { $script:CoherenceModuleId -ccontains $_.id })
    foreach ($moduleId in $script:CoherenceModuleId) {
        $own = @($mine | Where-Object { $_.id -ceq $moduleId })
        if ($own.Count -eq 0) { $found.Add('missing:' + $moduleId); continue }
        if ($own.Count -gt 1) { $found.Add('duplicate:' + $moduleId); continue }
        $row = $own[0]
        if ($row.enabled -isnot [bool] -or $row.enabled) { $found.Add('enabled:' + $moduleId) }
        if ($row.required -isnot [bool] -or $row.required) { $found.Add('required:' + $moduleId) }
        if ($row.mode -cne 'advisory') { $found.Add('mode:' + $moduleId) }
        if ($row.source -cne 'default') { $found.Add('source:' + $moduleId) }
        if ($row.class -cne 'twin-builder') { $found.Add('class:' + $moduleId) }
        if ($row.stage -cne 'deploy') { $found.Add('stage:' + $moduleId) }
        if ($row.weight -isnot [ValueType] -or [double]$row.weight -ne [double]$script:CoherenceModuleFact[$moduleId].Weight) { $found.Add('weight:' + $moduleId) }
    }
    [string[]]$found.ToArray()
}

function Get-CoherencePreflightLiteral {
    # The string literals that the -Preflight block of an entrypoint can return, read from the syntax tree: every string constant of the block `if ($Preflight) { ... }` and of the functions of the same file that
    # the block calls (the row builders), so that a prerequisite id that the pre-flight can return is found and one that no row of it holds is not.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Text)

    $tokens = $null; $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
    $isPreflight = { param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -ceq '$Preflight' }
    $scopes = [System.Collections.Generic.List[object]]::new()
    foreach ($block in @($tree.FindAll($isPreflight, $true))) { $scopes.Add($block) }
    $function = @{}
    foreach ($definition in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) { $function[$definition.Name] = $definition }
    $seen = @{}
    for ($index = 0; $index -lt $scopes.Count; $index++) {
        foreach ($call in @($scopes[$index].FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $name = $call.GetCommandName()
            if ($name -and $function.ContainsKey($name) -and -not $seen.ContainsKey($name)) { $seen[$name] = $true; $scopes.Add($function[$name]) }
        }
    }
    $literal = foreach ($scope in $scopes) { $scope.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value } }
    [string[]]@($literal | Where-Object { $_.Length -gt 0 } | Sort-Object -Unique -CaseSensitive)
}

function Get-CoherencePrerequisiteProblem {
    # The prerequisite ids of a descriptor against the ids that its pre-flight can return, with the named exemptions: a prerequisite that the pre-flight cannot return and no exemption names (not-returned:<id>),
    # an exemption for an id that the descriptor no longer lists (stale-exemption:<id>) and one for an id that the pre-flight now returns (exemption-not-needed:<id>).
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Prerequisite,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Literal,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Exemption
    )

    $found = [System.Collections.Generic.List[string]]::new()
    $exempt = $(if ($Exemption.Contains($Id)) { $Exemption[$Id] } else { [ordered]@{} })
    foreach ($prerequisiteId in $Prerequisite) {
        $returned = $Literal -ccontains $prerequisiteId
        $named = $exempt.Contains($prerequisiteId)
        if (-not $returned -and -not $named) { $found.Add('not-returned:' + $prerequisiteId) }
        if ($returned -and $named) { $found.Add('exemption-not-needed:' + $prerequisiteId) }
    }
    foreach ($exemptId in @($exempt.Keys)) { if ($Prerequisite -cnotcontains $exemptId) { $found.Add('stale-exemption:' + $exemptId) } }
    [string[]]$found.ToArray()
}

function Get-CoherenceExemptionTableProblem {
    # The exemption table itself: it names only modules that the plan keeps off (the chain returns every prerequisite it lists), and every entry has a reason.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Exemption, [Parameter(Mandatory)][string[]]$OffId)

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($moduleId in @($Exemption.Keys)) {
        if ($OffId -cnotcontains $moduleId) { $found.Add('exempt-module-not-off:' + $moduleId) }
        foreach ($prerequisiteId in @($Exemption[$moduleId].Keys)) {
            $reason = $Exemption[$moduleId][$prerequisiteId]
            if ($reason -isnot [string] -or [string]::IsNullOrWhiteSpace($reason)) { $found.Add('exemption-without-reason:' + $moduleId + ':' + $prerequisiteId) }
        }
    }
    [string[]]$found.ToArray()
}

function Get-CoherenceReasonOverlapProblem {
    # No id is both a prerequisite and a reason (the convention of the azure-backup-restore group, the data-service-restore group, the hybrid-connect group and the twin-fidelity group descriptors: the schema describes reasons[] as the tokens beyond the prerequisite ids).
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $descriptor = ConvertFrom-Json -InputObject $Text -Depth 30
    $prerequisite = [string[]]@(@(Get-CoherenceMember -Object $descriptor -Name 'prerequisites') | ForEach-Object { [string](Get-CoherenceMember -Object $_ -Name 'id') })
    [string[]]@(@(Get-CoherenceMember -Object $descriptor -Name 'reasons') | Where-Object { $prerequisite -ccontains [string]$_ } | ForEach-Object { 'prerequisite-also-reason:' + $_ })
}
