# Support of the evidence bundle tests: the surface of a command as text, the definitions of pinned names under a folder and the rules that the help of
# ConvertTo-CanonicalJson must state. Dot-source it; it defines functions only, sets no mode and changes no variable of its caller.

function Get-EvidenceSurfaceText {
    <#
    .SYNOPSIS
        The surface of a command as one text, for a comparison that fails on a change of a name, a parameter, a type, a mandatory flag, a position, a pipeline flag, a parameter set or SupportsShouldProcess.

    .DESCRIPTION
        Reads the command that PowerShell resolves (reflection), so what it returns is what a caller sees. The common parameters are left out. Sets and parameters are in ordinal order, so the text does not depend
        on the order of declaration.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.CommandInfo]$Command)

    $common = @([System.Management.Automation.Cmdlet]::CommonParameters) + @([System.Management.Automation.Cmdlet]::OptionalCommonParameters)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('name=' + $Command.Name)
    $lines.Add('shouldProcess=' + $Command.Parameters.ContainsKey('WhatIf'))
    $setName = [string[]]@($Command.ParameterSets | ForEach-Object { $_.Name })
    [System.Array]::Sort($setName, [System.StringComparer]::Ordinal)
    foreach ($name in $setName) {
        $set = @($Command.ParameterSets | Where-Object { [string]::Equals($_.Name, $name, [System.StringComparison]::Ordinal) })[0]
        $lines.Add('set=' + $set.Name + ' default=' + $set.IsDefault)
        $parameter = @($set.Parameters | Where-Object { $_.Name -cnotin $common })
        $parameterName = [string[]]@($parameter | ForEach-Object { $_.Name })
        [System.Array]::Sort($parameterName, [System.StringComparer]::Ordinal)
        foreach ($item in $parameterName) {
            $entry = @($parameter | Where-Object { [string]::Equals($_.Name, $item, [System.StringComparison]::Ordinal) })[0]
            $position = if ($entry.Position -lt 0) { '-' } else { [string]$entry.Position }
            $lines.Add(('  {0}:{1}:mandatory={2}:position={3}:pipeline={4}' -f $entry.Name, $entry.ParameterType.FullName, $entry.IsMandatory, $position, ($entry.ValueFromPipeline -or $entry.ValueFromPipelineByPropertyName)))
        }
    }
    $lines -join "`n"
}

function Get-PinnedNameDefinition {
    <#
    .SYNOPSIS
        The definitions of the given function names in the .psm1 and .ps1 files directly under a folder, found by syntax tree (PowerShell function names ignore letter case, and so does the match).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string[]]$Name
    )

    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -File | Where-Object { $_.Extension -in @('.psm1', '.ps1') } | Sort-Object -Property Name)) {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        foreach ($definition in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
            $bare = [regex]::Replace($definition.Name, '\A(?:global|script|local|private):', '', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($bare -in $Name) { $found.Add([pscustomobject]@{ File = $file.Name; Name = $bare; Line = $definition.Extent.StartLineNumber }) }
        }
    }
    $found.ToArray()
}

function Get-CanonicalHelpRule {
    <#
    .SYNOPSIS
        The rules that the help of ConvertTo-CanonicalJson states: an id and the patterns that must all match the text of the help.
    #>
    [CmdletBinding()]
    param()

    @(
        [pscustomobject]@{ Id = 'object-model'; Pattern = @('1\. Object model', 'CanonicalJsonUnsupportedType', '\[datetime\]', '\[byte\[\]\]', 'script block', 'IDictionary', 'pscustomobject') }
        [pscustomobject]@{ Id = 'key-order'; Pattern = @('2\. Key order', 'ordinally', 'UTF-16 code unit', 'at every depth', 'not a string') }
        [pscustomobject]@{ Id = 'arrays'; Pattern = @('3\. Arrays keep their order', 'never sorted') }
        [pscustomobject]@{ Id = 'strings'; Pattern = @('4\. Strings', 'lowercase', 'four hex digits', 'never as \\n', 'U\+007F', 'astral character', 'lone surrogate') }
        [pscustomobject]@{ Id = 'numbers'; Pattern = @('5\. Numbers', "ToString\('R'", 'InvariantCulture', 'negative zero', 'plain digits', '2\^53', 'NaN and an infinity') }
        [pscustomobject]@{ Id = 'values'; Pattern = @('6\. \$true is true', '\$null is null', 'empty object is \{\}', 'empty array is \[\]', 'Nothing is dropped') }
        [pscustomobject]@{ Id = 'whitespace'; Pattern = @('7\. No insignificant whitespace') }
        [pscustomobject]@{ Id = 'bytes'; Pattern = @('8\. The bytes', 'UTF-8 without a byte order mark', 'without a trailing newline') }
        [pscustomobject]@{ Id = 'depth'; Pattern = @('9\. Depth', '64 levels', 'circular reference') }
    )
}

function Get-CanonicalHelpMissing {
    <#
    .SYNOPSIS
        The ids of the rules that a help text does not state (an empty list when it states them all).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$HelpText)

    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($rule in @(Get-CanonicalHelpRule)) {
        foreach ($pattern in $rule.Pattern) {
            if (-not [regex]::IsMatch($HelpText, $pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $missing.Add($rule.Id); break }
        }
    }
    $missing.ToArray()
}

function Get-ArtifactPathCase {
    <#
    .SYNOPSIS
        The artifact paths that the bundle accepts and refuses, each with its verdict and, for a refusal, the reason word of EvidencePathRefused.

    .DESCRIPTION
        One table for two judges: the pattern of evidence-bundle.schema.json (Valid) and the path rule of New-EvidenceBundle (Valid and Reason). The reasons, in the order of the checks: empty, drive, backslash,
        absolute, traversal, segment, character, reserved-name, extension, not-allowed and pattern (the schema pattern is the last word).
    #>
    [CmdletBinding()]
    param()

    @(
        @{ Label = 'report.html'; Path = 'report.html'; Valid = $true; Reason = '' }
        @{ Label = 'cloudevents.ndjson'; Path = 'cloudevents.ndjson'; Valid = $true; Reason = '' }
        @{ Label = 'a stage result'; Path = 'results/stage-2-restore.json'; Valid = $true; Reason = '' }
        @{ Label = 'an OSCAL file'; Path = 'oscal/assessment-results.json'; Valid = $true; Reason = '' }
        @{ Label = 'a name that starts with a device name (console)'; Path = 'results/console.json'; Valid = $true; Reason = '' }
        @{ Label = 'a name with dots inside'; Path = 'results/a.b-c_d.json'; Valid = $true; Reason = '' }
        @{ Label = 'a name of 128 characters before the extension'; Path = ('results/a' + ('b' * 127) + '.json'); Valid = $true; Reason = '' }
        @{ Label = 'bundle.json itself'; Path = 'bundle.json'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'a file of the seal folder'; Path = 'seal/signature.json'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'the OTLP file (it is never bundled)'; Path = 'otel/spans.json'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'a file two folders deep'; Path = 'results/a/b.json'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'a report with another case'; Path = 'Report.html'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'a report in the results folder'; Path = 'results/report.html'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'a dot dot segment'; Path = 'results/../report.html'; Valid = $false; Reason = 'traversal' }
        @{ Label = 'a leading dot dot segment'; Path = '../a.json'; Valid = $false; Reason = 'traversal' }
        @{ Label = 'only a dot dot segment'; Path = '..'; Valid = $false; Reason = 'traversal' }
        @{ Label = 'a name that contains two dots'; Path = 'results/a..b.json'; Valid = $false; Reason = 'pattern' }
        @{ Label = 'a name that is only an extension'; Path = 'results/.json'; Valid = $false; Reason = 'not-allowed' }
        @{ Label = 'a hidden name'; Path = 'results/.hidden.json'; Valid = $false; Reason = 'pattern' }
        @{ Label = 'a name that starts with an underscore'; Path = 'results/_a.json'; Valid = $false; Reason = 'pattern' }
        @{ Label = 'a name of 129 characters before the extension'; Path = ('results/a' + ('b' * 128) + '.json'); Valid = $false; Reason = 'pattern' }
        @{ Label = 'a current folder segment'; Path = './report.html'; Valid = $false; Reason = 'segment' }
        @{ Label = 'an empty segment'; Path = 'results//a.json'; Valid = $false; Reason = 'segment' }
        @{ Label = 'a trailing slash'; Path = 'results/'; Valid = $false; Reason = 'segment' }
        @{ Label = 'an absolute path'; Path = '/report.html'; Valid = $false; Reason = 'absolute' }
        @{ Label = 'a UNC path'; Path = '//server/share/report.html'; Valid = $false; Reason = 'absolute' }
        @{ Label = 'a drive letter'; Path = 'C:/report.html'; Valid = $false; Reason = 'drive' }
        @{ Label = 'a drive letter and a back slash'; Path = 'C:\report.html'; Valid = $false; Reason = 'drive' }
        @{ Label = 'a back slash'; Path = 'results\stage-2.json'; Valid = $false; Reason = 'backslash' }
        @{ Label = 'a rooted back slash path'; Path = '\results\a.json'; Valid = $false; Reason = 'backslash' }
        @{ Label = 'another extension'; Path = 'results/stage-2.exe'; Valid = $false; Reason = 'extension' }
        @{ Label = 'an upper case extension'; Path = 'results/stage-2.JSON'; Valid = $false; Reason = 'extension' }
        @{ Label = 'no extension'; Path = 'results/stage-2'; Valid = $false; Reason = 'extension' }
        @{ Label = 'a double extension that ends in another one'; Path = 'results/a.json.exe'; Valid = $false; Reason = 'extension' }
        @{ Label = 'a trailing space'; Path = 'report.html '; Valid = $false; Reason = 'character' }
        @{ Label = 'a trailing line feed'; Path = "report.html`n"; Valid = $false; Reason = 'character' }
        @{ Label = 'an alternate data stream'; Path = 'results/a.json:stream'; Valid = $false; Reason = 'character' }
        @{ Label = 'a name with a space'; Path = 'results/stage 2.json'; Valid = $false; Reason = 'character' }
        @{ Label = 'a name with a non-ASCII letter'; Path = ('results/st' + [char]0xE9 + '.json'); Valid = $false; Reason = 'character' }
        @{ Label = 'a wildcard'; Path = 'results/*.json'; Valid = $false; Reason = 'character' }
        @{ Label = 'a device name: con'; Path = 'results/con.json'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'a device name: NUL in upper case'; Path = 'results/NUL.json'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'a device name: Prn'; Path = 'results/Prn.json'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'a device name: aux'; Path = 'oscal/aux.json'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'a device name: com1'; Path = 'results/com1.json'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'a device name: LPT9'; Path = 'results/LPT9.json'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'a device name with an extension that is not allowed'; Path = 'results/con.txt'; Valid = $false; Reason = 'reserved-name' }
        @{ Label = 'an empty path'; Path = ''; Valid = $false; Reason = 'empty' }
        @{ Label = 'a path of spaces'; Path = '   '; Valid = $false; Reason = 'empty' }
    )
}

function Initialize-EvidenceRunSample {
    <#
    .SYNOPSIS
        Reads tests/evidence/fixtures/bundle/run.sample.json, writes the three work files that its Artifacts name under a directory and returns the Run with every SourcePath made absolute.

    .DESCRIPTION
        The Run is what Read-EvidenceJson gives (ordered dictionaries, arrays, long and double): edit it in place. The work files are small and fixed (UTF-8 without a byte order mark), so two calls give the same
        bytes. EvidenceCommon must be loaded by the caller.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It prepares a test directory.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$SamplePath
    )

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $content = @{
        'work/report.html'                     = '<!doctype html><html><head><meta charset="utf-8"><title>Synthetic report</title></head><body><p>Sample report for the tests of the bundle writer.</p></body></html>'
        'work/oscal/assessment-results.json'   = '{"assessment-results":{"metadata":{"title":"Synthetic assessment results","version":"1.0"},"uuid":"00000000-0000-4000-8000-000000000001"}}'
        'work/cloudevents.ndjson'              = ('{"id":"1","source":"/synthetic","specversion":"1.0","type":"synthetic.started"}' + "`n" + '{"id":"2","source":"/synthetic","specversion":"1.0","type":"synthetic.completed"}' + "`n")
    }
    foreach ($relative in @($content.Keys)) {
        $target = Join-Path $Directory ($relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
        [System.IO.File]::WriteAllBytes($target, $utf8.GetBytes($content[$relative]))
    }
    $run = Read-EvidenceJson -Path $SamplePath
    foreach ($artifact in $run['Artifacts']) {
        $artifact['SourcePath'] = Join-Path $Directory ([string]$artifact['SourcePath']).Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)
    }
    $run
}

function Get-EvidenceTreeSnapshot {
    <#
    .SYNOPSIS
        Every file under a directory as relative path, size and SHA-256, one line each in ordinal order; an empty text for a directory that does not exist or holds no file.

    .DESCRIPTION
        Two snapshots that are equal prove that nothing was written, changed or removed in between. EvidenceCommon must be loaded by the caller.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Directory)

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return '' }
    $root = (Resolve-Path -LiteralPath $Directory).Path
    $line = [System.Collections.Generic.List[string]]::new()
    foreach ($file in @(Get-ChildItem -LiteralPath $root -File -Recurse -Force)) {
        $relative = $file.FullName.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')
        $line.Add(('{0} {1} {2}' -f $relative, $file.Length, (Get-EvidenceHash -Path $file.FullName)))
    }
    $sorted = $line.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    $sorted -join "`n"
}

function Remove-ModuleLoadedSince {
    <#
    .SYNOPSIS
        Removes the modules of this repository that were loaded after a record of module names was taken, and leaves every module that was loaded before it as it was.

    .DESCRIPTION
        A test file records the names of Get-Module -All before it loads anything and calls this in AfterAll. Remove-Module also removes, transitively, the modules that the removed module imported, unless they
        were imported at the top level, so a lib that was loaded before and that only a module imported (ScanJson) would go with a module of this file: the modules of the record are made read-only while the others
        are removed (Remove-Module without -Force skips a read-only module) and each gets its access mode back.

    .PARAMETER Before
        The names of the modules that were loaded before the file loaded anything: @(Get-Module -All | ForEach-Object { $_.Name }).

    .PARAMETER RepoRoot
        The root of the repository: only modules whose file is below it are looked at.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Before,
        [Parameter(Mandatory)][string]$RepoRoot
    )

    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { $_.Name -notin $Before })
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $_.Name -in $Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try {
        foreach ($module in $since) { Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue }
    }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
}
