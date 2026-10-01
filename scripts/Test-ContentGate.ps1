#Requires -Version 7.2
<#
.SYNOPSIS
    Scans repository content for material that must never be committed.

.DESCRIPTION
    Checks every text file that git tracks, plus new files that git does not ignore,
    against:

      1. Generic rules in .content-gate/patterns.txt, which are safe to commit.
      2. Private literals from the CONTENT_GATE_DENYLIST environment variable (one
         literal per line) and the git-ignored .content-gate/local-denylist.txt file.
         Matches against private literals are fully redacted in the output.
      3. Blocked document formats (.docx, .pptx, .xlsx, .pdf), whose contents cannot
         be inspected with text rules.

    Matches listed in .content-gate/allowlist.txt are ignored. Other matches are
    partially masked so the output does not re-expose what it found. Findings are
    written to the pipeline as objects. The script never modifies files.

.PARAMETER Path
    Root folder to scan. Defaults to the repository root.

.PARAMETER AllFiles
    Scan every file under Path instead of asking git for the file list. Use this for
    folders that are not git working trees.

.PARAMETER ConfigPath
    Folder that contains patterns.txt, allowlist.txt, and the optional
    local-denylist.txt. Defaults to the .content-gate folder under Path. Use it to
    scan source outside the repository, for example before importing it.

.EXAMPLE
    ./scripts/Test-ContentGate.ps1

    Returns nothing when the repository is clean.

.EXAMPLE
    ./scripts/Test-ContentGate.ps1 -Path ../other-source -AllFiles -ConfigPath ./.content-gate

    Scans a folder outside the repository with this repository's rules.

.EXAMPLE
    $findings = @(./scripts/Test-ContentGate.ps1)
    if ($findings.Count -gt 0) { $findings | Format-Table -AutoSize; exit 1 }
#>
[CmdletBinding()]
[OutputType([pscustomobject])]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$Path = (Join-Path -Path $PSScriptRoot -ChildPath '..'),

    [Parameter()]
    [switch]$AllFiles,

    [Parameter()]
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$configFolderName = '.content-gate'
$denyListEnvironmentVariable = 'CONTENT_GATE_DENYLIST'
$redactedValue = '[redacted]'
$regexOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
    [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$blockedExtensions = @('.docx', '.pptx', '.xlsx', '.pdf')
$binaryExtensions = @(
    '.png', '.jpg', '.jpeg', '.gif', '.ico', '.bmp', '.webp',
    '.woff', '.woff2', '.ttf', '.otf', '.eot',
    '.zip', '.gz', '.7z', '.dll', '.exe', '.pdb', '.nupkg', '.snk'
)
$excludedFolders = @('.git', $configFolderName, 'node_modules', 'bin', 'obj')
$maskVisibleCharacters = 3

function Get-ConfigLine {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        return
    }

    Get-Content -LiteralPath $FilePath |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and -not $_.StartsWith('#') }
}

function Get-PatternRule {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "Content gate pattern file not found: $FilePath"
    }

    foreach ($line in Get-ConfigLine -FilePath $FilePath) {
        $separatorIndex = $line.IndexOf('|')
        if ($separatorIndex -lt 1) {
            throw "Invalid line in ${FilePath}: '$line'. Expected 'RuleName|regular expression'."
        }

        [pscustomobject]@{
            Name   = $line.Substring(0, $separatorIndex).Trim()
            Regex  = [regex]::new($line.Substring($separatorIndex + 1), $regexOptions)
            Redact = $false
        }
    }
}

function Get-DenyListRule {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$LocalFilePath
    )

    $literals = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $fromEnvironment = [System.Environment]::GetEnvironmentVariable($denyListEnvironmentVariable)
    if ($fromEnvironment) {
        foreach ($entry in $fromEnvironment -split '\r?\n') {
            $trimmed = $entry.Trim()
            if ($trimmed -and -not $trimmed.StartsWith('#')) {
                $null = $literals.Add($trimmed)
            }
        }
    }

    foreach ($entry in Get-ConfigLine -FilePath $LocalFilePath) {
        $null = $literals.Add($entry)
    }

    foreach ($literal in $literals) {
        # Word boundaries keep short literals (names, aliases) from matching inside other words.
        $pattern = [regex]::Escape($literal)
        if ($literal -match '^\w') { $pattern = '\b' + $pattern }
        if ($literal -match '\w$') { $pattern = $pattern + '\b' }

        [pscustomobject]@{
            Name   = 'PrivateDenyList'
            Regex  = [regex]::new($pattern, $regexOptions)
            Redact = $true
        }
    }
}

function Get-CandidateFile {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter()]
        [switch]$All
    )

    if (-not $All -and (Get-Command -Name 'git' -ErrorAction SilentlyContinue)) {
        $isWorkTree = & git -C $Root rev-parse --is-inside-work-tree 2>$null
        if ($LASTEXITCODE -eq 0 -and $isWorkTree -eq 'true') {
            $listing = & git -C $Root ls-files --cached --others --exclude-standard -z
            if ($LASTEXITCODE -ne 0) {
                throw "git ls-files failed for $Root"
            }

            return ($listing -join '') -split "`0" |
                Where-Object { $_ } |
                ForEach-Object { $_ -replace '\\', '/' }
        }
    }

    Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
        ForEach-Object { [System.IO.Path]::GetRelativePath($Root, $_.FullName) -replace '\\', '/' }
}

function Test-ExcludedPath {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$RelativePath
    )

    $folders = $RelativePath -split '/' | Select-Object -SkipLast 1
    foreach ($folder in $folders) {
        if ($excludedFolders -contains $folder) {
            return $true
        }
    }
    return $false
}

function Format-MaskedValue {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Value
    )

    if ($Value.Length -le ($maskVisibleCharacters * 2) + 2) {
        return '***'
    }
    return $Value.Substring(0, $maskVisibleCharacters) + '***' + $Value.Substring($Value.Length - $maskVisibleCharacters)
}

function Test-AllowedValue {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Value,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [regex[]]$AllowList
    )

    foreach ($allowed in $AllowList) {
        if ($allowed.IsMatch($Value)) {
            return $true
        }
    }
    return $false
}

$root = (Resolve-Path -LiteralPath $Path).Path
$configFolder = if ($ConfigPath) {
    (Resolve-Path -LiteralPath $ConfigPath).Path
}
else {
    Join-Path -Path $root -ChildPath $configFolderName
}

$rules = @(
    Get-PatternRule -FilePath (Join-Path -Path $configFolder -ChildPath 'patterns.txt')
    Get-DenyListRule -LocalFilePath (Join-Path -Path $configFolder -ChildPath 'local-denylist.txt')
)
[regex[]]$allowList = @(
    Get-ConfigLine -FilePath (Join-Path -Path $configFolder -ChildPath 'allowlist.txt') |
        ForEach-Object { [regex]::new($_, $regexOptions) }
)

$scannedFileCount = 0
$findingCount = 0

foreach ($relativePath in Get-CandidateFile -Root $root -All:$AllFiles) {
    if (Test-ExcludedPath -RelativePath $relativePath) {
        continue
    }

    $fullPath = Join-Path -Path $root -ChildPath $relativePath
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        continue
    }

    $extension = [System.IO.Path]::GetExtension($relativePath).ToLowerInvariant()
    if ($blockedExtensions -contains $extension) {
        $findingCount++
        [pscustomobject]@{ File = $relativePath; Line = 0; Rule = 'UnscannableDocument'; Match = $extension }
        continue
    }
    if ($binaryExtensions -contains $extension) {
        continue
    }

    $content = [System.IO.File]::ReadAllText($fullPath)
    if ($content.Contains([char]0)) {
        continue
    }
    $scannedFileCount++

    $lines = $content -split '\r?\n'
    for ($lineIndex = 0; $lineIndex -lt $lines.Length; $lineIndex++) {
        foreach ($rule in $rules) {
            foreach ($hit in $rule.Regex.Matches($lines[$lineIndex])) {
                if (Test-AllowedValue -Value $hit.Value -AllowList $allowList) {
                    continue
                }

                $findingCount++
                [pscustomobject]@{
                    File  = $relativePath
                    Line  = $lineIndex + 1
                    Rule  = $rule.Name
                    Match = if ($rule.Redact) { $redactedValue } else { Format-MaskedValue -Value $hit.Value }
                }
            }
        }
    }
}

Write-Verbose -Message ('Content gate scanned {0} file(s) with {1} rule(s): {2} finding(s).' -f $scannedFileCount, $rules.Count, $findingCount)
