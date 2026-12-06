#Requires -Version 7.4

# The scan half of the coherence support: the product files of the group, the syntax-tree scans over them and the rules that read them. Every rule is a function over TEXT, so
# that a test can run it on a planted copy that breaks it (a scan that cannot fail proves nothing); the one list of product files and the NAMED tables of what is allowed (each entry with its reason, and a stale entry
# fails) are data of this file. The scans read command nodes and string-literal nodes of the syntax tree and never the words of a comment or of a help text. Nothing here runs when it is loaded.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'A rule takes the arguments of the facts that it judges')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'A rule is named for what it finds, and a test reads the name as a sentence')]
param()

# ---- the product files of the group: ONE list, by path, never by listing a folder (other groups add files to these folders) ----

$script:CoherenceLibrary = [string[]]@('TopologyReader', 'IsolatedReip', 'TwinBuilder', 'TwinStack', 'DriftEngine', 'TwinGuardrails', 'ConfidentialTwin', 'TemplateDerive', 'AvmBlocks', 'TwinStage')
$script:CoherenceHandler = 'stage-modules/restore/cleanup/twin-stack.ps1'
$script:CoherenceTeardown = 'Invoke-TwinStackTeardown.ps1'
# The folders of the Bicep of the group: a rule over every file that they hold, because a rule of the form "none of these files holds X" must cover the file that another slice adds.
$script:CoherenceBicepFolder = [string[]]@('src/bicep/foundation/twin-builder', 'tests/twin-fidelity/live')

# What is allowed, by name and with its reason. An entry whose function no longer holds the call fails (a stale entry), so that the table is never wider than the code.
$script:CoherenceAzDoor = @(
    [pscustomobject]@{ File = 'lib/TwinStack.psm1'; Function = 'Invoke-TwinStackCli'; Reason = 'the one door of the stack commands (what-if, create, show, delete), pinned by TwinStack.Tests.ps1' }
    [pscustomobject]@{ File = 'lib/TemplateDerive.psm1'; Function = 'Invoke-TemplateExportCli'; Reason = 'the read-only az group export of one group, the module''s own door, pinned by TemplateDerive.Tests.ps1' }
    [pscustomobject]@{ File = 'lib/TemplateDerive.psm1'; Function = 'Invoke-TemplateDecompileCli'; Reason = 'the local az bicep decompile of one file: no network and no sign-in' }
    [pscustomobject]@{ File = 'lib/AvmBlocks.psm1'; Function = 'Invoke-AvmBicepCommand'; Reason = 'the local az bicep build and lint of one file: no network and no sign-in' }
)
$script:CoherenceWebDoor = @(
    [pscustomobject]@{ File = 'lib/AvmBlocks.psm1'; Function = 'Invoke-AvmRegistryProbe'; Command = 'Invoke-WebRequest'; Reason = 'the one HTTPS GET of the tag list of a pinned module of the public registry (preview module, off by default), pinned by AvmBlocks.Tests.ps1' }
)
$script:CoherenceDeleteSite = @(
    [pscustomobject]@{ File = 'lib/TwinStack.psm1'; Function = '(script)'; Reason = 'the table of the wrapper''s commands: the key and the prefix of the stack delete' }
    [pscustomobject]@{ File = 'lib/TwinStack.psm1'; Function = 'Invoke-TwinStackCli'; Reason = 'the closed set of operations of the one door, and the refusal of the bypass flag for any other' }
    [pscustomobject]@{ File = 'lib/TwinStack.psm1'; Function = 'Remove-TwinStack'; Reason = 'the one stack delete, which Test-TwinStackOwner proves first' }
)

# ---- the syntax tree ----

function ConvertTo-CoherenceTree {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $tokens = $null
    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
    $tree
}

function Get-CoherenceEnclosingFunction {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)

    for ($parent = $Node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } }
    '(script)'
}

function Find-CoherenceString {
    # The string literals (plain and expandable) of a tree whose value matches a pattern, as {Line, Function, Text}.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$Pattern)

    $isText = { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
    # The name of a member ([System.IO.File]::Delete) is a string constant of the tree and is not a literal of the code: it is left out.
    $isMemberName = { param($n) $n.Parent -is [System.Management.Automation.Language.MemberExpressionAst] -and [object]::ReferenceEquals($n.Parent.Member, $n) }
    @($Tree.FindAll($isText, $true) | Where-Object { $_.Value -match $Pattern -and -not (& $isMemberName $_) } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Function = (Get-CoherenceEnclosingFunction -Node $_); Text = $_.Value } })
}

function Find-CoherenceCall {
    # The command nodes of a tree whose name matches a pattern, as {Line, Function, Name, Ast}. A call through & az has the name az.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)

    @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -match $NamePattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Function = (Get-CoherenceEnclosingFunction -Node $_); Name = $_.GetCommandName(); Ast = $_ } })
}

function Get-CoherenceFunctionName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Tree)

    [string[]]@($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
}

# ---- the files ----

function Get-CoherenceProductPath {
    # The product files of the group, as {relative path under src/scripts/dr-pipeline: absolute path}: the nine entrypoints, the ten libraries, the cleanup handler and the teardown script (21).
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $root = Get-CoherencePath -Part @('src', 'scripts', 'dr-pipeline')
    $path = [ordered]@{}
    foreach ($moduleId in $script:CoherenceModuleId) { $path['stage-modules/deploy/' + $moduleId + '.ps1'] = Get-CoherenceEntrypointPath -Id $moduleId }
    foreach ($library in $script:CoherenceLibrary) { $path['lib/' + $library + '.psm1'] = Join-Path $root 'lib' ($library + '.psm1') }
    $path[$script:CoherenceHandler] = Join-Path $root 'stage-modules' 'restore' 'cleanup' 'twin-stack.ps1'
    $path[$script:CoherenceTeardown] = Join-Path $root $script:CoherenceTeardown
    $path
}

function Read-CoherenceSource {
    # The text of each file of a {name: path} table, by name.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Path)

    $text = [ordered]@{}
    foreach ($name in $Path.Keys) { $text[$name] = [System.IO.File]::ReadAllText([string]$Path[$name]) }
    $text
}

function Get-CoherenceBicepSource {
    # The text of every .bicep file of the folders of the group that exist: {relative path: text}.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $text = [ordered]@{}
    foreach ($folder in $script:CoherenceBicepFolder) {
        $path = Get-CoherencePath -Part @($folder -split '/')
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $path -Filter '*.bicep' -File | Sort-Object -Property Name)) { $text[$folder + '/' + $file.Name] = [System.IO.File]::ReadAllText($file.FullName) }
    }
    $text
}

# ---- the rules over the product files: each returns one word for each hit, and no word when the rule holds ----

function Get-CoherenceHelperProblem {
    # No function of the group is a second copy of a shared helper: Invoke-ScanAzGraph, Invoke-ScanAzRest, Invoke-CleanupDelete and Assert-NotSourceCellRg live once, in their own modules, and a function whose name holds
    # AzGraph, AzRest or CleanupDelete is one more.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Source)

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $Source.Keys) {
        foreach ($name in (Get-CoherenceFunctionName -Tree (ConvertTo-CoherenceTree -Text $Source[$file]))) {
            if ($name -match '(?i)AzGraph|AzRest|CleanupDelete' -or $name -match '(?i)\AAssert-NotSourceCellRg\z') { $found.Add("second-helper:${file}:$name") }
        }
    }
    [string[]]$found.ToArray()
}

function Get-CoherenceDoorProblem {
    # az, the web and the shell: az as a command or as the literal 'az' only inside a function of -AzDoor of its file; Invoke-RestMethod only inside the one function of -RestDoor of its file (one call, an address that
    # is a literal of that function on the host of the entry and no literal of it on another host: the public price read of the live driver); Invoke-WebRequest, curl, wget, Invoke-Expression, iex, Invoke-Command and
    # Start-Process only inside a function of -WebDoor with that command. An entry of any table that its function no longer uses is a stale entry.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Source,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$AzDoor,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$WebDoor,
        [AllowEmptyCollection()][object[]]$RestDoor = @()
    )

    $found = [System.Collections.Generic.List[string]]::new()
    $azUsed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $webUsed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $restUsed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $Source.Keys) {
        $tree = ConvertTo-CoherenceTree -Text $Source[$file]
        $az = @(Find-CoherenceCall -Tree $tree -NamePattern '^(?i:az|az\.cmd)$') + @(Find-CoherenceString -Tree $tree -Pattern '^(?i:az)$')
        foreach ($hit in $az) {
            if (@($AzDoor | Where-Object { $_.File -ceq $file -and $_.Function -ceq $hit.Function }).Count -gt 0) { $null = $azUsed.Add("${file}:$($hit.Function)") }
            else { $found.Add("az-outside-door:${file}:$($hit.Function):$($hit.Line)") }
        }
        foreach ($hit in @(Find-CoherenceCall -Tree $tree -NamePattern '^(?i:Invoke-RestMethod|irm)$')) {
            $door = @($RestDoor | Where-Object { $_.File -ceq $file -and $_.Function -ceq $hit.Function })
            if ($door.Count -eq 0) { $found.Add("rest-method:${file}:$($hit.Function):$($hit.Line)"); continue }
            if ($restUsed.Contains("${file}:$($hit.Function)")) { $found.Add("rest-second-call:${file}:$($hit.Function):$($hit.Line)") }
            $null = $restUsed.Add("${file}:$($hit.Function)")
            $address = @(Find-CoherenceString -Tree $tree -Pattern '(?i)\bhttps?://' | Where-Object { $_.Function -ceq $hit.Function })
            if ($address.Count -eq 0) { $found.Add("rest-no-address:${file}:$($hit.Function)") }
            foreach ($literal in $address) { if ($literal.Text -notmatch ('(?i)\Ahttps://' + [regex]::Escape([string]$door[0].Host) + '/')) { $found.Add("rest-other-host:${file}:$($hit.Function):$($literal.Line)") } }
        }
        foreach ($hit in @(Find-CoherenceCall -Tree $tree -NamePattern '^(?i:Invoke-WebRequest|iwr|curl|wget|Invoke-Expression|iex|Invoke-Command|Start-Process)$')) {
            if (@($WebDoor | Where-Object { $_.File -ceq $file -and $_.Function -ceq $hit.Function -and $_.Command -ceq $hit.Name }).Count -gt 0) { $null = $webUsed.Add("${file}:$($hit.Function):$($hit.Name)") }
            else { $found.Add("web-outside-door:${file}:$($hit.Function):$($hit.Line)") }
        }
    }
    foreach ($door in $AzDoor) { if (-not $azUsed.Contains("$($door.File):$($door.Function)")) { $found.Add("door-stale:$($door.File):$($door.Function)") } }
    foreach ($door in $WebDoor) { if (-not $webUsed.Contains("$($door.File):$($door.Function):$($door.Command)")) { $found.Add("door-stale:$($door.File):$($door.Function)") } }
    foreach ($door in $RestDoor) { if (-not $restUsed.Contains("$($door.File):$($door.Function)")) { $found.Add("door-stale:$($door.File):$($door.Function)") } }
    # A call through & az is a command node and its name is also a string constant of the tree: one call, one word.
    [string[]]@($found | Select-Object -Unique)
}

function Get-CoherenceDeleteProblem {
    # No DELETE call site but the stack delete that the wrapper sends: no Invoke-ScanAzRest call that passes a verb (a -Method parameter) or a splatted table, no Remove-Az cmdlet, no phrase that deletes a group or
    # changes the account, and the word delete as a string literal only inside a function of -DeleteSite of its file (the verb of the stack delete, an argument table). A stale entry fails.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Source, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$DeleteSite)

    $found = [System.Collections.Generic.List[string]]::new()
    $used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $Source.Keys) {
        $tree = ConvertTo-CoherenceTree -Text $Source[$file]
        foreach ($call in @(Find-CoherenceCall -Tree $tree -NamePattern '^Invoke-ScanAzRest$')) {
            $verb = @($call.Ast.CommandElements | Where-Object { ($_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -match '^M') -or ($_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted) })
            if ($verb.Count -gt 0) { $found.Add("verb-parameter:${file}:$($call.Function):$($call.Line)") }
        }
        foreach ($hit in @(Find-CoherenceCall -Tree $tree -NamePattern '^(?i:Remove-Az\w*)$')) { $found.Add("remove-az:${file}:$($hit.Function):$($hit.Line)") }
        foreach ($hit in @(Find-CoherenceString -Tree $tree -Pattern '(?i)group\s+delete|resource\s+delete|account\s+set|\brest\b.*\bdelete\b')) { $found.Add("delete-phrase:${file}:$($hit.Function):$($hit.Line)") }
        foreach ($hit in @(Find-CoherenceString -Tree $tree -Pattern '^(?i:delete)$')) {
            if (@($DeleteSite | Where-Object { $_.File -ceq $file -and $_.Function -ceq $hit.Function }).Count -gt 0) { $null = $used.Add("${file}:$($hit.Function)") }
            else { $found.Add("delete-literal:${file}:$($hit.Function):$($hit.Line)") }
        }
    }
    foreach ($site in $DeleteSite) { if (-not $used.Contains("$($site.File):$($site.Function)")) { $found.Add("site-stale:$($site.File):$($site.Function)") } }
    [string[]]$found.ToArray()
}

function Get-CoherenceTagLiteralProblem {
    # No string literal forge-role or forge-lab in a PowerShell file (a tag key of the registry comes only from Get-ForgeRunTag), and none anywhere in the text of a Bicep file, a comment included.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([System.Collections.IDictionary]$Source = @{}, [System.Collections.IDictionary]$BicepSource = @{})

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $Source.Keys) {
        foreach ($hit in @(Find-CoherenceString -Tree (ConvertTo-CoherenceTree -Text $Source[$file]) -Pattern 'forge-(role|lab)')) { $found.Add("tag-literal:${file}:$($hit.Function):$($hit.Line)") }
    }
    foreach ($file in $BicepSource.Keys) {
        if ($BicepSource[$file] -match 'forge-(role|lab)') { $found.Add("tag-literal:$file") }
    }
    [string[]]$found.ToArray()
}

function Get-CoherenceAllowlistProblem {
    # The group allowlist names exactly one path under stage-modules/restore/cleanup/, the handler of twin-stack: a rule over the list, because other groups add handlers to that folder.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Allowlist)

    $cleanup = [string[]]@($Allowlist | Where-Object { $_ -like 'src/scripts/dr-pipeline/stage-modules/restore/cleanup/*' })
    if ($cleanup.Count -ne 1) { return [string[]]@('cleanup-paths:' + $cleanup.Count) }
    if ($cleanup[0] -cne 'src/scripts/dr-pipeline/stage-modules/restore/cleanup/twin-stack.ps1') { return [string[]]@('cleanup-path-not-twin-stack') }
    [string[]]@()
}

# ---- the back-off of the two readers ----

function Get-CoherenceBackoff {
    # The two assignments of a module that set its retry policy: {RetryAttempts, RetryDelaySeconds} as the text of what is assigned, or $null for one that is not there.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Text)

    $tree = ConvertTo-CoherenceTree -Text $Text
    $value = [ordered]@{}
    foreach ($name in @('RetryAttempts', 'RetryDelaySeconds')) {
        $assign = $tree.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.Left.VariablePath.UserPath -ceq ('script:' + $name) }, $true)
        $value[$name] = $(if ($null -ne $assign) { $assign.Right.Extent.Text } else { $null })
    }
    $value
}

function Get-CoherenceBackoffProblem {
    # The two policies must exist and be the same: one word for each member that is missing or differs.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Left, [Parameter(Mandatory)][System.Collections.IDictionary]$Right)

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @('RetryAttempts', 'RetryDelaySeconds')) {
        if ($null -eq $Left[$name] -or $null -eq $Right[$name]) { $found.Add('backoff-missing:' + $name) }
        elseif ($Left[$name] -cne $Right[$name]) { $found.Add('backoff-differs:' + $name) }
    }
    [string[]]$found.ToArray()
}

# ---- the offline guard and the mocks, read from the calls ----

function Get-CoherenceHarnessProblem {
    # A harness calls Enter-OfflineEnvironment before its first Pester run and Exit-OfflineEnvironment inside a finally block, read from command nodes and never from words (the harnesses name both commands in their own
    # help and in the patterns of their own scans).
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $tree = ConvertTo-CoherenceTree -Text $Text
    $found = [System.Collections.Generic.List[string]]::new()
    $enter = @(Find-CoherenceCall -Tree $tree -NamePattern '^Enter-OfflineEnvironment$')
    $pester = @(Find-CoherenceCall -Tree $tree -NamePattern '^Invoke-Pester$')
    if ($enter.Count -eq 0) { $found.Add('enter-missing') }
    elseif ($pester.Count -gt 0 -and ($pester | ForEach-Object { $_.Ast.Extent.StartOffset } | Measure-Object -Minimum).Minimum -lt ($enter | ForEach-Object { $_.Ast.Extent.StartOffset } | Measure-Object -Minimum).Minimum) { $found.Add('enter-after-pester') }
    $inFinally = $false
    foreach ($try in @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] }, $true))) {
        if ($null -ne $try.Finally -and @(Find-CoherenceCall -Tree $try.Finally -NamePattern '^Exit-OfflineEnvironment$').Count -gt 0) { $inFinally = $true }
    }
    if (@(Find-CoherenceCall -Tree $tree -NamePattern '^Exit-OfflineEnvironment$').Count -eq 0) { $found.Add('exit-missing') }
    elseif (-not $inFinally) { $found.Add('exit-not-in-finally') }
    [string[]]$found.ToArray()
}

function Get-CoherenceMockAssertionProblem {
    # No Pester or support file asserts on a mock with Assert-MockCalled or Assert-VerifiableMock (a log that the mocks append to is read instead).
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Source)

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $Source.Keys) {
        foreach ($hit in @(Find-CoherenceCall -Tree (ConvertTo-CoherenceTree -Text $Source[$file]) -NamePattern '^(Assert-MockCalled|Assert-VerifiableMock)$')) { $found.Add("mock-assertion:${file}:$($hit.Line)") }
    }
    [string[]]$found.ToArray()
}
