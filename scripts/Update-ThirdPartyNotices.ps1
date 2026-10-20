#Requires -Version 7.2
<#
.SYNOPSIS
    Regenerates the package tables in THIRD-PARTY-NOTICES.md.

.DESCRIPTION
    Lists the components that the control plane and the documentation site are built from, with the license each one is
    used under, and writes the lists between the BEGIN GENERATED and END GENERATED markers of THIRD-PARTY-NOTICES.md.
    Text outside the markers is written by hand and is left alone.

      .NET  Every package the control plane app restores, taken from the app's obj/project.assets.json (run dotnet
            restore first). The license and copyright come from each package's .nuspec in the NuGet package folder.
            A package that ships a license file instead of a license expression is matched to MIT or Apache-2.0 when
            its text says so; any other text is reproduced in full under License texts.
      npm   Every package in site/package-lock.json that the site needs to build, not those used only for development,
            with the license the lockfile records.

    Packages that only the tests or the seed tool use aren't listed, because they aren't part of the container image or
    the website. The output doesn't depend on the machine, the date, or the sort order of the current culture, so running
    the script twice changes nothing.

.PARAMETER NoticesPath
    The notices file to update. Defaults to THIRD-PARTY-NOTICES.md at the repository root.

.PARAMETER AssetsPath
    The control plane app's project.assets.json. Defaults to the one under its obj folder.

.PARAMETER LockfilePath
    The documentation site's package-lock.json. Defaults to site/package-lock.json.

.PARAMETER Check
    Doesn't write anything. Throws when the file isn't current, so a pipeline or a pre-release check can fail on it.

.EXAMPLE
    dotnet restore AzureResilienceForge.slnx
    ./scripts/Update-ThirdPartyNotices.ps1

    Brings THIRD-PARTY-NOTICES.md up to date with the packages in this working tree.

.EXAMPLE
    ./scripts/Update-ThirdPartyNotices.ps1 -Check

    Fails when THIRD-PARTY-NOTICES.md doesn't match the packages in this working tree.
#>
[CmdletBinding(SupportsShouldProcess)]
[OutputType([void])]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$NoticesPath = (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'THIRD-PARTY-NOTICES.md'),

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

function Format-LicenseText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [object[]]$Component = @()
    )

    $custom = @($Component | Where-Object { $_.Text })
    if ($custom.Count -eq 0) {
        return 'No package listed here needs its license text reproduced.'
    }

    $sections = foreach ($item in $custom) {
        # A fence longer than any run of backticks in the text, so the text can't end the block early.
        $longestRun = ([regex]::Matches($item.Text, '`+') | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
        $fence = '`' * [Math]::Max(3, 1 + [int]$longestRun)
        "### $($item.Name) $($item.Version)`n`n$fence" + "text`n$($item.Text)`n$fence"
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

$dotnet = Get-OrderedComponent -Component @(Get-DotnetComponent -AssetsPath $AssetsPath)
$npm = Get-OrderedComponent -Component @(Get-NpmComponent -LockfilePath $LockfilePath)

if (-not (Test-Path -LiteralPath $NoticesPath -PathType Leaf)) {
    throw "Can't find $NoticesPath. It holds the hand-written notices and the markers the generated parts go between."
}

$current = ([System.IO.File]::ReadAllText($NoticesPath)) -replace '\r\n', "`n"
$updated = $current
$updated = Get-TextWithGeneratedBlock -Text $updated -Name 'summary' -Content (Format-Summary -Dotnet $dotnet -Npm $npm)
$updated = Get-TextWithGeneratedBlock -Text $updated -Name 'dotnet' -Content (Format-DotnetTable -Component $dotnet)
$updated = Get-TextWithGeneratedBlock -Text $updated -Name 'npm' -Content (Format-NpmTable -Component $npm)
$updated = Get-TextWithGeneratedBlock -Text $updated -Name 'license-texts' -Content (Format-LicenseText -Component $dotnet)

$fileName = Split-Path -Leaf $NoticesPath
if ($Check) {
    if ($updated -cne $current) {
        throw "$fileName is out of date. Run ./scripts/Update-ThirdPartyNotices.ps1 and commit the result."
    }

    Write-Information "$fileName is up to date." -InformationAction Continue
    return
}

if ($updated -ceq $current) {
    Write-Information "$fileName is already up to date ($($dotnet.Count) .NET and $($npm.Count) npm packages)." -InformationAction Continue
    return
}

if ($PSCmdlet.ShouldProcess($NoticesPath, 'Update the generated parts')) {
    [System.IO.File]::WriteAllText($NoticesPath, $updated, [System.Text.UTF8Encoding]::new($false))
    Write-Information "Updated $fileName ($($dotnet.Count) .NET and $($npm.Count) npm packages)." -InformationAction Continue
}
