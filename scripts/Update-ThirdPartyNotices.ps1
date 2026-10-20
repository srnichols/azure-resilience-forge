#Requires -Version 7.2
<#
.SYNOPSIS
    Regenerates the package tables in the third-party notices files.

.DESCRIPTION
    Lists the components that the control plane and the documentation site are built from, with the license each one is
    used under, and writes the lists between the BEGIN GENERATED and END GENERATED markers of two files. Text outside
    the markers is written by hand and is left alone.

      THIRD-PARTY-NOTICES.md                    The whole repository: the control plane and the website's build.
      src/control-plane/THIRD-PARTY-NOTICES.md  The container image: only the .NET packages, with the full text of
                                                every license they use. The app publishes this file, so the image
                                                carries it at /app/THIRD-PARTY-NOTICES.md.

      .NET  Every package the control plane app restores, taken from the app's obj/project.assets.json (run dotnet
            restore first). The license and copyright come from each package's .nuspec in the NuGet package folder.
            A package that ships a license file instead of a license expression is matched to MIT or Apache-2.0 when
            its text says so; any other text is reproduced in full under License texts. In the image file, License
            texts also holds the standard text of every license the packages use, taken from scripts/license-texts
            (one file per SPDX identifier); the script stops when a package uses a license that has no file there.
      npm   Every package in site/package-lock.json that the site needs to build, not those used only for development,
            with the license the lockfile records.

    Packages that only the tests or the seed tool use aren't listed, because they aren't part of the container image or
    the website. The output doesn't depend on the machine, the date, or the sort order of the current culture, so running
    the script twice changes nothing.

.PARAMETER NoticesPath
    The repository-wide notices file. Defaults to THIRD-PARTY-NOTICES.md at the repository root. Name this or
    -ImageNoticesPath to update only that file; name neither to update both.

.PARAMETER ImageNoticesPath
    The container image's notices file. Defaults to src/control-plane/THIRD-PARTY-NOTICES.md.

.PARAMETER LicenseTextsPath
    The folder with the standard license texts, one SPDX identifier per file (MIT.txt). Defaults to the license-texts
    folder next to this script.

.PARAMETER AssetsPath
    The control plane app's project.assets.json. Defaults to the one under its obj folder.

.PARAMETER LockfilePath
    The documentation site's package-lock.json. Defaults to site/package-lock.json.

.PARAMETER Check
    Doesn't write anything. Throws when a file isn't current, so a pipeline or a pre-release check can fail on it.

.EXAMPLE
    dotnet restore AzureResilienceForge.slnx
    ./scripts/Update-ThirdPartyNotices.ps1

    Brings both notices files up to date with the packages in this working tree.

.EXAMPLE
    ./scripts/Update-ThirdPartyNotices.ps1 -Check

    Fails when either notices file doesn't match the packages in this working tree.
#>
[CmdletBinding(SupportsShouldProcess)]
[OutputType([void])]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$NoticesPath = (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'THIRD-PARTY-NOTICES.md'),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ImageNoticesPath = (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'src', 'control-plane', 'THIRD-PARTY-NOTICES.md'),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$LicenseTextsPath = (Join-Path -Path $PSScriptRoot -ChildPath 'license-texts'),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$AssetsPath = (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'src', 'control-plane', 'src', 'Forge.ControlPlane', 'obj', 'project.assets.json'),

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$LockfilePath = (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'site', 'package-lock.json'),

    [Parameter()]
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-NuspecValue {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [System.Xml.XmlElement]$Metadata,

        [Parameter(Mandatory)]
        [string]$Name
    )

    # local-name() so the answer doesn't depend on the namespace of the nuspec schema version.
    $node = $Metadata.SelectSingleNode("*[local-name()='$Name']")
    if ($node) {
        return $node.InnerText.Trim()
    }
}

function ConvertTo-LicenseId {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Text
    )

    if ($Text -match '(?s)Apache License\s+Version 2\.0') {
        return 'Apache-2.0'
    }

    if ($Text -match '(?s)\bMIT License\b.*Permission is hereby granted, free of charge') {
        return 'MIT'
    }
}

function ConvertTo-CopyrightText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return
    }

    # The tables are published, so they never carry the contact details a package author put in its copyright line.
    $clean = $Text -replace '[\w.+-]+@[\w-]+(\.[\w-]+)+', ''
    $clean = $clean -replace '<\s*>|\(\s*\)', ''
    $clean = ($clean -replace '\s+', ' ').Trim()
    if ($clean.Length -gt 0) {
        return $clean
    }
}

function ConvertTo-TableCell {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Text
    )

    return ($Text -replace '\r?\n', ' ') -replace '\|', '\|'
}

function Get-DotnetComponent {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$AssetsPath
    )

    if (-not (Test-Path -LiteralPath $AssetsPath -PathType Leaf)) {
        throw "Can't find $AssetsPath. Run 'dotnet restore AzureResilienceForge.slnx' first, so the packages the control plane uses are known."
    }

    $assets = Get-Content -LiteralPath $AssetsPath -Raw | ConvertFrom-Json -AsHashTable
    $packageFolders = @($assets['packageFolders'].Keys)

    foreach ($library in $assets['libraries'].GetEnumerator()) {
        if ($library.Value['type'] -ne 'package') {
            continue
        }

        $name, $version = $library.Key -split '/', 2
        $folder = $packageFolders |
            ForEach-Object { Join-Path $_ $library.Value['path'] } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Container } |
            Select-Object -First 1
        if (-not $folder) {
            throw "$($library.Key) isn't in the NuGet package folders ($($packageFolders -join ', ')). Run 'dotnet restore AzureResilienceForge.slnx' again."
        }

        $nuspecFile = Get-ChildItem -LiteralPath $folder -Filter '*.nuspec' -File | Select-Object -First 1
        if (-not $nuspecFile) {
            throw "$($library.Key) has no .nuspec in $folder."
        }

        $metadata = ([xml](Get-Content -LiteralPath $nuspecFile.FullName -Raw)).package.metadata
        $licenseNode = $metadata.SelectSingleNode("*[local-name()='license']")
        $licenseUrl = Get-NuspecValue -Metadata $metadata -Name 'licenseUrl'

        $license = 'Unknown'
        $text = $null
        if ($licenseNode -and $licenseNode.GetAttribute('type') -eq 'file') {
            $licenseFile = Join-Path $folder $licenseNode.InnerText.Trim()
            if (-not (Test-Path -LiteralPath $licenseFile -PathType Leaf)) {
                throw "$($library.Key) names the license file $($licenseNode.InnerText.Trim()), which isn't in $folder."
            }

            $fileText = (Get-Content -LiteralPath $licenseFile -Raw) -replace '\r\n', "`n"
            $license = ConvertTo-LicenseId -Text $fileText
            if (-not $license) {
                $license = 'Custom (see License texts)'
                $text = $fileText.Trim()
            }
        }
        elseif ($licenseNode) {
            $license = $licenseNode.InnerText.Trim()
        }
        elseif ($licenseUrl -match '^https://licenses\.nuget\.org/(?<id>.+)$') {
            $license = $Matches['id']
        }

        [pscustomobject]@{
            Name      = $name
            Version   = $version
            License   = $license
            Copyright = ConvertTo-CopyrightText -Text (Get-NuspecValue -Metadata $metadata -Name 'copyright')
            Text      = $text
        }
    }
}

function Get-NpmComponent {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$LockfilePath
    )

    if (-not (Test-Path -LiteralPath $LockfilePath -PathType Leaf)) {
        throw "Can't find $LockfilePath."
    }

    $lock = Get-Content -LiteralPath $LockfilePath -Raw | ConvertFrom-Json -AsHashTable
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

    foreach ($entry in $lock['packages'].GetEnumerator()) {
        $info = $entry.Value
        $isDevOnly = $info.ContainsKey('dev') -and $info['dev']
        $isLink = $info.ContainsKey('link') -and $info['link']
        if ($entry.Key -eq '' -or $isDevOnly -or $isLink) {
            continue
        }

        $name = if ($info.ContainsKey('name')) { [string]$info['name'] } else { ($entry.Key -split 'node_modules/')[-1] }
        $version = [string]$info['version']
        if (-not $seen.Add("$name@$version")) {
            continue
        }

        [pscustomobject]@{
            Name    = $name
            Version = $version
            License = if ($info.ContainsKey('license') -and $info['license'] -is [string]) { $info['license'] } else { 'Unknown' }
        }
    }
}

function Get-OrderedComponent {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @()
    )

    # Ordinal, not the current culture's order, so the file comes out the same on every machine.
    $list = [System.Collections.Generic.List[object]]::new($Component)
    $list.Sort([System.Comparison[object]] {
            param($left, $right)
            $byName = [string]::CompareOrdinal($left.Name.ToLowerInvariant(), $right.Name.ToLowerInvariant())
            if ($byName -ne 0) { return $byName }
            return [string]::CompareOrdinal($left.Version, $right.Version)
        })
    return $list.ToArray()
}

function Format-Summary {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Dotnet = @(),

        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Npm = @()
    )

    $count = @{}
    foreach ($component in $Dotnet) {
        if (-not $count.ContainsKey($component.License)) {
            $count[$component.License] = [pscustomobject]@{ Name = $component.License; Dotnet = 0; Npm = 0 }
        }
        $count[$component.License].Dotnet++
    }
    foreach ($component in $Npm) {
        if (-not $count.ContainsKey($component.License)) {
            $count[$component.License] = [pscustomobject]@{ Name = $component.License; Dotnet = 0; Npm = 0 }
        }
        $count[$component.License].Npm++
    }

    $rows = [System.Collections.Generic.List[object]]::new([object[]]@($count.Values))
    $rows.Sort([System.Comparison[object]] {
            param($left, $right)
            $byTotal = ($right.Dotnet + $right.Npm).CompareTo($left.Dotnet + $left.Npm)
            if ($byTotal -ne 0) { return $byTotal }
            return [string]::CompareOrdinal($left.Name, $right.Name)
        })

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('| License | .NET packages | npm packages |')
    $lines.Add('| --- | ---: | ---: |')
    foreach ($row in $rows) {
        $lines.Add("| $(ConvertTo-TableCell -Text $row.Name) | $($row.Dotnet) | $($row.Npm) |")
    }

    return $lines -join "`n"
}

function Format-DotnetTable {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @()
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('| Package | Version | License | Copyright |')
    $lines.Add('| --- | --- | --- | --- |')
    foreach ($item in $Component) {
        $copyright = if ($item.Copyright) { ConvertTo-TableCell -Text $item.Copyright } else { '-' }
        $lines.Add("| [``$($item.Name)``](https://www.nuget.org/packages/$($item.Name)/$($item.Version)) | $($item.Version) | $(ConvertTo-TableCell -Text $item.License) | $copyright |")
    }

    return $lines -join "`n"
}

function Format-NpmTable {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @()
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('| Package | Version | License |')
    $lines.Add('| --- | --- | --- |')
    foreach ($item in $Component) {
        $lines.Add("| [``$($item.Name)``](https://www.npmjs.com/package/$($item.Name)/v/$($item.Version)) | $($item.Version) | $(ConvertTo-TableCell -Text $item.License) |")
    }

    return $lines -join "`n"
}

function Get-LicenseIdentifier {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @()
    )

    # An SPDX expression such as "MIT OR Apache-2.0" names each license on offer; only the identifiers matter here. A
    # package that declares nothing, or whose own text is reproduced in full, has no standard text to add.
    $identifier = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Component) {
        if ($item.License -eq 'Unknown' -or $item.License.StartsWith('Custom ', [System.StringComparison]::Ordinal)) {
            continue
        }

        foreach ($token in ($item.License -split '\s+(?:AND|OR|WITH)\s+|[()]')) {
            $id = $token.Trim()
            if ($id) {
                $null = $identifier.Add($id)
            }
        }
    }

    return [string[]]@($identifier)
}

function Format-DotnetSummary {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @()
    )

    $count = @{}
    foreach ($item in $Component) {
        if ($count.ContainsKey($item.License)) {
            $count[$item.License]++
        }
        else {
            $count[$item.License] = 1
        }
    }

    $rows = [System.Collections.Generic.List[object]]::new([object[]]@($count.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name = $_.Key; Count = $_.Value } }))
    $rows.Sort([System.Comparison[object]] {
            param($left, $right)
            $byCount = $right.Count.CompareTo($left.Count)
            if ($byCount -ne 0) { return $byCount }
            return [string]::CompareOrdinal($left.Name, $right.Name)
        })

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('| License | Packages |')
    $lines.Add('| --- | ---: |')
    foreach ($row in $rows) {
        $lines.Add("| $(ConvertTo-TableCell -Text $row.Name) | $($row.Count) |")
    }

    return $lines -join "`n"
}

function Format-CodeFence {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    # A fence longer than any run of backticks in the text, so the text can't end the block early.
    $longestRun = ([regex]::Matches($Text, '`+') | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
    $fence = '`' * [Math]::Max(3, 1 + [int]$longestRun)
    return "$fence" + "text`n$Text`n$fence"
}

function Format-LicenseText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @(),

        [Parameter()]
        [string]$LicenseTextsPath
    )

    $sections = [System.Collections.Generic.List[string]]::new()

    # The standard licenses first, each once, so one text serves every package that uses it.
    if ($LicenseTextsPath) {
        foreach ($id in Get-LicenseIdentifier -Component $Component) {
            $file = Join-Path -Path $LicenseTextsPath -ChildPath "$id.txt"
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
                throw "A package uses the license '$id', but $LicenseTextsPath has no text for it. Add the standard text of the license there as $id.txt."
            }

            # Leading blank lines and trailing whitespace go; the indentation of the first line stays, as in the license.
            $text = ([System.IO.File]::ReadAllText($file) -replace '\r\n', "`n" -replace '^(?:[ \t]*\n)+', '').TrimEnd()
            $sections.Add("### $id`n`nThe packages in the table above that name this license use these terms.`n`n$(Format-CodeFence -Text $text)")
        }
    }

    foreach ($item in @($Component | Where-Object { $_.Text })) {
        $sections.Add("### $($item.Name) $($item.Version)`n`n$(Format-CodeFence -Text $item.Text)")
    }

    if ($sections.Count -eq 0) {
        return 'No package listed here needs its license text reproduced.'
    }

    return $sections -join "`n`n"
}

function Get-TextWithGeneratedBlock {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Text,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Content
    )

    $begin = "<!-- BEGIN GENERATED: $Name -->"
    $end = "<!-- END GENERATED: $Name -->"
    $pattern = '(?s)' + [regex]::Escape($begin) + '.*?' + [regex]::Escape($end)
    if (-not [regex]::IsMatch($Text, $pattern)) {
        throw "The notices file has no '$begin' and '$end' markers. Add them where the generated '$Name' part belongs."
    }

    $replacement = "$begin`n$Content`n$end"
    return [regex]::Replace($Text, $pattern, [System.Text.RegularExpressions.MatchEvaluator] { $replacement })
}

function Resolve-FullPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    # Against the PowerShell location, not the process directory, and without the ".." of the default paths.
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

$updateRoot = $PSBoundParameters.ContainsKey('NoticesPath') -or -not $PSBoundParameters.ContainsKey('ImageNoticesPath')
$updateImage = $PSBoundParameters.ContainsKey('ImageNoticesPath') -or -not $PSBoundParameters.ContainsKey('NoticesPath')

$dotnet = Get-OrderedComponent -Component @(Get-DotnetComponent -AssetsPath $AssetsPath)

# Each file to bring up to date, with the generated parts it holds.
$target = [System.Collections.Generic.List[object]]::new()
if ($updateRoot) {
    $npm = Get-OrderedComponent -Component @(Get-NpmComponent -LockfilePath $LockfilePath)
    $target.Add([pscustomobject]@{
            Path  = Resolve-FullPath -Path $NoticesPath
            Count = "$($dotnet.Count) .NET and $($npm.Count) npm packages"
            Block = [ordered]@{
                'summary'       = Format-Summary -Dotnet $dotnet -Npm $npm
                'dotnet'        = Format-DotnetTable -Component $dotnet
                'npm'           = Format-NpmTable -Component $npm
                'license-texts' = Format-LicenseText -Component $dotnet
            }
        })
}

if ($updateImage) {
    foreach ($unknown in @($dotnet | Where-Object { $_.License -eq 'Unknown' })) {
        Write-Warning "$($unknown.Name) $($unknown.Version) declares no license, so the image notices can only list it as Unknown. Check its license by hand."
    }

    $target.Add([pscustomobject]@{
            Path  = Resolve-FullPath -Path $ImageNoticesPath
            Count = "$($dotnet.Count) .NET packages"
            Block = [ordered]@{
                'summary'       = Format-DotnetSummary -Component $dotnet
                'dotnet'        = Format-DotnetTable -Component $dotnet
                'license-texts' = Format-LicenseText -Component $dotnet -LicenseTextsPath $LicenseTextsPath
            }
        })
}

$stale = [System.Collections.Generic.List[string]]::new()
foreach ($file in $target) {
    if (-not (Test-Path -LiteralPath $file.Path -PathType Leaf)) {
        throw "Can't find $($file.Path). It holds the hand-written notices and the markers the generated parts go between."
    }

    $current = ([System.IO.File]::ReadAllText($file.Path)) -replace '\r\n', "`n"
    $updated = $current
    foreach ($name in $file.Block.Keys) {
        $updated = Get-TextWithGeneratedBlock -Text $updated -Name $name -Content $file.Block[$name]
    }

    if ($Check) {
        if ($updated -cne $current) {
            $stale.Add($file.Path)
        }

        continue
    }

    if ($updated -ceq $current) {
        Write-Information "$($file.Path) is already up to date ($($file.Count))." -InformationAction Continue
        continue
    }

    if ($PSCmdlet.ShouldProcess($file.Path, 'Update the generated parts')) {
        [System.IO.File]::WriteAllText($file.Path, $updated, [System.Text.UTF8Encoding]::new($false))
        Write-Information "Updated $($file.Path) ($($file.Count))." -InformationAction Continue
    }
}

if ($Check) {
    if ($stale.Count -gt 0) {
        throw "$($stale -join ' and ') $(if ($stale.Count -eq 1) { 'is' } else { 'are' }) out of date. Run ./scripts/Update-ThirdPartyNotices.ps1 and commit the result."
    }

    Write-Information "$($target.Path -join ' and ') $(if ($target.Count -eq 1) { 'is' } else { 'are' }) up to date." -InformationAction Continue
}
