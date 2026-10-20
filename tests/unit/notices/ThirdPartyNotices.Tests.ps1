#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

Describe 'Update-ThirdPartyNotices' {
    BeforeAll {
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', '..')).Path
        $script:Generator = Join-Path -Path $script:RepoRoot -ChildPath 'scripts' -AdditionalChildPath 'Update-ThirdPartyNotices.ps1'
        $script:Tick = '`'

        function Add-FixtureFile {
            param(
                [Parameter(Mandatory)]
                [string]$Root,

                [Parameter(Mandatory)]
                [string]$RelativePath,

                [Parameter(Mandatory)]
                [string]$Content
            )

            $path = Join-Path -Path $Root -ChildPath $RelativePath
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
            Set-Content -LiteralPath $path -Value $Content -Encoding utf8
        }

        function Get-NuspecText {
            param(
                [Parameter(Mandatory)]
                [string]$Id,

                [string]$LicenseXml = '',
                [string]$LicenseUrl = '',
                [string]$Copyright = ''
            )

            $urlXml = if ($LicenseUrl) { "<licenseUrl>$LicenseUrl</licenseUrl>" } else { '' }
            $copyrightXml = if ($Copyright) { "<copyright>$Copyright</copyright>" } else { '' }
            return @"
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd">
  <metadata>
    <id>$Id</id>
    <version>1.0.0</version>
    $LicenseXml
    $urlXml
    $copyrightXml
  </metadata>
</package>
"@
        }

        function Initialize-NoticesFixture {
            $root = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('notices-' + [guid]::NewGuid().ToString('N'))
            $packages = Join-Path -Path $root -ChildPath 'packages'

            # A copy of the NuGet package folder with six packages, each declaring its license differently.
            $files = [ordered]@{
                'packages/alpha.lib/1.2.3/alpha.lib.nuspec'          = Get-NuspecText -Id 'Alpha.Lib' `
                    -LicenseXml '<license type="expression">MIT</license>' `
                    -Copyright 'Copyright (c) Alpha | Team &lt;team@example.com&gt; 2026'
                'packages/beta.tool/2.0.0/beta.tool.nuspec'          = Get-NuspecText -Id 'Beta.Tool' -LicenseXml '<license type="file">LICENSE.txt</license>'
                'packages/beta.tool/2.0.0/LICENSE.txt'               = "`n                                 Apache License`n                           Version 2.0, January 2004`n"
                'packages/gamma.sdk/3.1.0/gamma.sdk.nuspec'          = Get-NuspecText -Id 'Gamma.Sdk' -LicenseXml '<license type="file">LICENSE</license>'
                'packages/gamma.sdk/3.1.0/LICENSE'                   = "Gamma SDK`n`nMIT License`n`nPermission is hereby granted, free of charge, to any person obtaining a copy of this software.`n"
                'packages/delta.custom/4.0.0/delta.custom.nuspec'    = Get-NuspecText -Id 'Delta.Custom' -LicenseXml '<license type="file">LICENSE</license>'
                'packages/delta.custom/4.0.0/LICENSE'                = "Delta Source License 1.0`n`nYou may use the software. A run of $($script:Tick * 4) in the text must not end the block.`n"
                'packages/epsilon.old/1.0.0/epsilon.old.nuspec'      = Get-NuspecText -Id 'Epsilon.Old' -LicenseUrl 'https://licenses.nuget.org/BSD-3-Clause'
                'packages/zeta.silent/0.1.0/zeta.silent.nuspec'      = Get-NuspecText -Id 'Zeta.Silent'
            }

            $libraries = [ordered]@{
                'Alpha.Lib/1.2.3'     = @{ type = 'package'; path = 'alpha.lib/1.2.3' }
                'Beta.Tool/2.0.0'     = @{ type = 'package'; path = 'beta.tool/2.0.0' }
                'Gamma.Sdk/3.1.0'     = @{ type = 'package'; path = 'gamma.sdk/3.1.0' }
                'Delta.Custom/4.0.0'  = @{ type = 'package'; path = 'delta.custom/4.0.0' }
                'Epsilon.Old/1.0.0'   = @{ type = 'package'; path = 'epsilon.old/1.0.0' }
                'Zeta.Silent/0.1.0'   = @{ type = 'package'; path = 'zeta.silent/0.1.0' }
                'Fixture.Project/1.0' = @{ type = 'project'; path = '../project.csproj' }
            }
            $assets = @{ version = 3; libraries = $libraries; packageFolders = @{ ($packages + [System.IO.Path]::DirectorySeparatorChar) = @{} } }
            $files['project.assets.json'] = $assets | ConvertTo-Json -Depth 6

            $npmPackages = [ordered]@{
                ''                                    = @{ name = 'fixture-site' }
                'node_modules/zulu'                   = @{ version = '1.0.0'; license = 'MIT' }
                'node_modules/1st'                    = @{ version = '1.0.0'; license = 'MIT' }
                'node_modules/@scope/yankee'          = @{ version = '2.0.0'; license = 'Apache-2.0'; optional = $true }
                'node_modules/xray'                   = @{ version = '1.0.0'; license = 'MIT'; dev = $true }
                'node_modules/kilo'                   = @{ version = '1.0.0'; license = 'ISC' }
                'node_modules/zulu/node_modules/kilo' = @{ version = '1.0.0'; license = 'ISC' }
                'node_modules/lima'                   = @{ version = '2.0.0'; license = 'MIT' }
                'node_modules/zulu/node_modules/lima' = @{ version = '1.0.0'; license = 'MIT' }
                'node_modules/ab'                     = @{ version = '1.0.0'; license = 'MIT' }
                'node_modules/a-c'                    = @{ version = '1.0.0'; license = 'MIT' }
                'node_modules/nolicense'              = @{ version = '1.0.0' }
                'node_modules/linked'                 = @{ resolved = '../linked'; link = $true }
            }
            $files['package-lock.json'] = @{ lockfileVersion = 3; packages = $npmPackages } | ConvertTo-Json -Depth 6

            $files['THIRD-PARTY-NOTICES.md'] = @'
# Third-party notices

Hand-written introduction that must survive.

## Summary

<!-- BEGIN GENERATED: summary -->
stale summary
<!-- END GENERATED: summary -->

## .NET packages

<!-- BEGIN GENERATED: dotnet -->
<!-- END GENERATED: dotnet -->

## npm packages

<!-- BEGIN GENERATED: npm -->
stale npm table
<!-- END GENERATED: npm -->

## License texts

<!-- BEGIN GENERATED: license-texts -->
<!-- END GENERATED: license-texts -->

Hand-written closing that must survive.
'@

            $files['image/THIRD-PARTY-NOTICES.md'] = @'
# Image notices

Image hand-written introduction that must survive.

## Summary

<!-- BEGIN GENERATED: summary -->
stale image summary
<!-- END GENERATED: summary -->

## .NET packages

<!-- BEGIN GENERATED: dotnet -->
<!-- END GENERATED: dotnet -->

## License texts

<!-- BEGIN GENERATED: license-texts -->
<!-- END GENERATED: license-texts -->

Image hand-written closing that must survive.
'@
            $files['license-texts/MIT.txt'] = 'MIT standard text (fixture)'
            $files['license-texts/Apache-2.0.txt'] = 'Apache standard text (fixture)'
            $files['license-texts/BSD-3-Clause.txt'] = 'BSD standard text (fixture)'

            foreach ($relativePath in $files.Keys) {
                Add-FixtureFile -Root $root -RelativePath $relativePath -Content $files[$relativePath]
            }

            # The same files laid out like the repository, with a copy of the script, so that the script's default paths
            # resolve inside the fixture and no run can reach the real files.
            $layout = [ordered]@{
                'project.assets.json'          = 'src/control-plane/src/Forge.ControlPlane/obj/project.assets.json'
                'package-lock.json'            = 'site/package-lock.json'
                'image/THIRD-PARTY-NOTICES.md' = 'src/control-plane/THIRD-PARTY-NOTICES.md'
            }
            foreach ($from in $layout.Keys) {
                $to = Join-Path -Path $root -ChildPath $layout[$from]
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $to) -Force
                Copy-Item -LiteralPath (Join-Path -Path $root -ChildPath $from) -Destination $to
            }

            $scripts = Join-Path -Path $root -ChildPath 'scripts'
            $null = New-Item -ItemType Directory -Path $scripts -Force
            Copy-Item -LiteralPath $script:Generator -Destination $scripts
            Copy-Item -LiteralPath (Join-Path -Path $root -ChildPath 'license-texts') -Destination (Join-Path -Path $scripts -ChildPath 'license-texts') -Recurse

            return $root
        }

        function Invoke-Generator {
            param(
                [Parameter(Mandatory)]
                [string]$Root,

                [switch]$Check,
                [switch]$WhatIfRun
            )

            $arguments = @{
                NoticesPath  = Join-Path -Path $Root -ChildPath 'THIRD-PARTY-NOTICES.md'
                AssetsPath   = Join-Path -Path $Root -ChildPath 'project.assets.json'
                LockfilePath = Join-Path -Path $Root -ChildPath 'package-lock.json'
            }
            if ($Check) { $arguments['Check'] = $true }
            if ($WhatIfRun) { $arguments['WhatIf'] = $true }

            & (Join-Path -Path $Root -ChildPath 'scripts' -AdditionalChildPath 'Update-ThirdPartyNotices.ps1') @arguments 6>$null
        }

        function Invoke-ImageGenerator {
            param(
                [Parameter(Mandatory)]
                [string]$Root,

                [switch]$Both,
                [switch]$Check
            )

            $arguments = @{
                ImageNoticesPath = Join-Path -Path $Root -ChildPath 'image' -AdditionalChildPath 'THIRD-PARTY-NOTICES.md'
                LicenseTextsPath = Join-Path -Path $Root -ChildPath 'license-texts'
                AssetsPath       = Join-Path -Path $Root -ChildPath 'project.assets.json'
                LockfilePath     = Join-Path -Path $Root -ChildPath 'package-lock.json'
            }
            if ($Both) { $arguments['NoticesPath'] = Join-Path -Path $Root -ChildPath 'THIRD-PARTY-NOTICES.md' }
            if ($Check) { $arguments['Check'] = $true }

            & (Join-Path -Path $Root -ChildPath 'scripts' -AdditionalChildPath 'Update-ThirdPartyNotices.ps1') @arguments -WarningAction SilentlyContinue 6>$null
        }

        # Runs the copy of the script in the fixture with only the arguments given, so its default paths apply.
        function Invoke-RepositoryGenerator {
            param(
                [Parameter(Mandatory)]
                [string]$Root,

                [hashtable]$Argument = @{}
            )

            & (Join-Path -Path $Root -ChildPath 'scripts' -AdditionalChildPath 'Update-ThirdPartyNotices.ps1') @Argument -WarningAction SilentlyContinue 6>$null
        }

        function Get-RepositoryFileText {
            param(
                [Parameter(Mandatory)]
                [string]$Root,

                [Parameter(Mandatory)]
                [string]$RelativePath
            )

            return [System.IO.File]::ReadAllText((Join-Path -Path $Root -ChildPath $RelativePath))
        }

        function Get-ImageNoticeText {
            param(
                [Parameter(Mandatory)]
                [string]$Root
            )

            return [System.IO.File]::ReadAllText((Join-Path -Path $Root -ChildPath 'image' -AdditionalChildPath 'THIRD-PARTY-NOTICES.md'))
        }

        # Adds a package that offers two licenses in one SPDX expression.
        function Add-DualLicensePackage {
            param(
                [Parameter(Mandatory)]
                [string]$Root
            )

            Add-FixtureFile -Root $Root -RelativePath 'packages/eta.dual/1.0.0/eta.dual.nuspec' `
                -Content (Get-NuspecText -Id 'Eta.Dual' -LicenseXml '<license type="expression">MIT OR Apache-2.0</license>')
            $assetsFile = Join-Path -Path $Root -ChildPath 'project.assets.json'
            $assets = Get-Content -LiteralPath $assetsFile -Raw | ConvertFrom-Json -AsHashTable
            $assets['libraries']['Eta.Dual/1.0.0'] = @{ type = 'package'; path = 'eta.dual/1.0.0' }
            $assets | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $assetsFile -Encoding utf8
        }

        function Get-NoticeFileText {
            param(
                [Parameter(Mandatory)]
                [string]$Root
            )

            return [System.IO.File]::ReadAllText((Join-Path -Path $Root -ChildPath 'THIRD-PARTY-NOTICES.md'))
        }

        function Get-GeneratedLine {
            param(
                [Parameter(Mandatory)]
                [string]$Text,

                [Parameter(Mandatory)]
                [string]$Name
            )

            $match = [regex]::Match($Text, "(?s)<!-- BEGIN GENERATED: $Name -->\n(.*?)\n<!-- END GENERATED: $Name -->")
            return @($match.Groups[1].Value -split "`n")
        }

        # The package names and versions of a generated table, in the order the table lists them.
        function Get-TableEntry {
            param(
                [Parameter(Mandatory)]
                [string]$Text,

                [Parameter(Mandatory)]
                [string]$Name
            )

            return @(Get-GeneratedLine -Text $Text -Name $Name |
                    Where-Object { $_ -match '^\| \[`' } |
                    ForEach-Object { $parts = $_ -split '\|'; "$(($parts[1] -split '`')[1]) $($parts[2].Trim())" })
        }
    }

    BeforeEach {
        $script:Root = Initialize-NoticesFixture
    }

    AfterEach {
        if ($script:Root -and (Test-Path -LiteralPath $script:Root)) {
            Remove-Item -LiteralPath $script:Root -Recurse -Force
        }
    }

    Context '.NET packages' {
        It 'lists each package of the closure with its version, license and copyright, and skips projects' {
            Invoke-Generator -Root $script:Root

            $text = Get-NoticeFileText -Root $script:Root
            $tick = $script:Tick
            $expected = "| [${tick}Alpha.Lib${tick}](https://www.nuget.org/packages/Alpha.Lib/1.2.3) | 1.2.3 | MIT | Copyright (c) Alpha \| Team 2026 |"
            $text | Should -Match ([regex]::Escape($expected))
            Get-TableEntry -Text $text -Name 'dotnet' | Should -Be @('Alpha.Lib 1.2.3', 'Beta.Tool 2.0.0', 'Delta.Custom 4.0.0', 'Epsilon.Old 1.0.0', 'Gamma.Sdk 3.1.0', 'Zeta.Silent 0.1.0')
        }

        It 'removes email addresses from copyright text and escapes the pipes that would break a table' {
            Invoke-Generator -Root $script:Root

            $text = Get-NoticeFileText -Root $script:Root
            $text | Should -Not -Match 'example\.com'
            $text | Should -Match ([regex]::Escape('Copyright (c) Alpha \| Team 2026'))
        }

        It 'reads MIT and Apache-2.0 from license files, a BSD license from a license URL, and says when nothing is declared' {
            Invoke-Generator -Root $script:Root

            $rows = Get-GeneratedLine -Text (Get-NoticeFileText -Root $script:Root) -Name 'dotnet'
            $rows | Where-Object { $_ -like '*Beta.Tool*' } | Should -BeLike '*| 2.0.0 | Apache-2.0 |*'
            $rows | Where-Object { $_ -like '*Gamma.Sdk*' } | Should -BeLike '*| 3.1.0 | MIT |*'
            $rows | Where-Object { $_ -like '*Epsilon.Old*' } | Should -BeLike '*| 1.0.0 | BSD-3-Clause |*'
            $rows | Where-Object { $_ -like '*Zeta.Silent*' } | Should -BeLike '*| 0.1.0 | Unknown |*'
        }

        It 'reproduces a license text it cannot match, in a code fence longer than any run of backticks in the text' {
            Invoke-Generator -Root $script:Root

            $text = Get-NoticeFileText -Root $script:Root
            $fence = $script:Tick * 5
            Get-GeneratedLine -Text $text -Name 'dotnet' | Where-Object { $_ -like '*Delta.Custom*' } | Should -BeLike '*| Custom (see License texts) |*'
            $licenseTexts = (Get-GeneratedLine -Text $text -Name 'license-texts') -join "`n"
            $licenseTexts | Should -Match ([regex]::Escape("### Delta.Custom 4.0.0`n`n${fence}text`nDelta Source License 1.0"))
            $licenseTexts | Should -Match ([regex]::Escape("must not end the block.`n$fence"))
            $licenseTexts | Should -Not -Match 'Beta\.Tool|Gamma\.Sdk'
        }
    }

    Context 'npm packages' {
        It 'lists production packages once per name and version, optional ones included, without dev-only or linked ones' {
            Invoke-Generator -Root $script:Root

            Get-TableEntry -Text (Get-NoticeFileText -Root $script:Root) -Name 'npm' |
                Should -Be @('1st 1.0.0', '@scope/yankee 2.0.0', 'a-c 1.0.0', 'ab 1.0.0', 'kilo 1.0.0', 'lima 1.0.0', 'lima 2.0.0', 'nolicense 1.0.0', 'zulu 1.0.0')
        }

        It 'sorts by ordinal comparison, so the order is the same on every machine' {
            Invoke-Generator -Root $script:Root

            # Ordinal puts a digit before "@"; a culture-sensitive sort (ICU) puts "@" before digits.
            $names = Get-TableEntry -Text (Get-NoticeFileText -Root $script:Root) -Name 'npm'
            [array]::IndexOf($names, '1st 1.0.0') | Should -BeLessThan ([array]::IndexOf($names, '@scope/yankee 2.0.0'))
        }

        It 'records the license the lockfile gives, and Unknown when it gives none' {
            Invoke-Generator -Root $script:Root

            $rows = Get-GeneratedLine -Text (Get-NoticeFileText -Root $script:Root) -Name 'npm'
            $rows | Where-Object { $_ -like '*yankee*' } | Should -BeLike '*| 2.0.0 | Apache-2.0 |'
            $rows | Where-Object { $_ -like '*nolicense*' } | Should -BeLike '*| 1.0.0 | Unknown |'
        }
    }

    Context 'the file' {
        It 'counts the licenses of both kinds of package, most common first' {
            Invoke-Generator -Root $script:Root

            $summary = Get-GeneratedLine -Text (Get-NoticeFileText -Root $script:Root) -Name 'summary'
            $summary[0] | Should -Be '| License | .NET packages | npm packages |'
            $summary[2] | Should -Be '| MIT | 2 | 6 |'
            $summary | Should -Contain '| Apache-2.0 | 1 | 1 |'
            $summary | Should -Contain '| Unknown | 1 | 1 |'
            $summary | Should -Contain '| BSD-3-Clause | 1 | 0 |'
        }

        It 'replaces only the generated parts, and a second run changes nothing' {
            Invoke-Generator -Root $script:Root
            $first = Get-NoticeFileText -Root $script:Root
            Invoke-Generator -Root $script:Root
            $second = Get-NoticeFileText -Root $script:Root

            $second | Should -BeExactly $first
            $first | Should -Match 'Hand-written introduction that must survive\.'
            $first | Should -Match 'Hand-written closing that must survive\.'
            $first | Should -Not -Match 'stale'
        }

        It 'writes LF line endings and no byte order mark' {
            Invoke-Generator -Root $script:Root

            $bytes = [System.IO.File]::ReadAllBytes((Join-Path -Path $script:Root -ChildPath 'THIRD-PARTY-NOTICES.md'))
            $bytes[0..2] | Should -Not -Be @(0xEF, 0xBB, 0xBF)
            $bytes | Should -Not -Contain 13
        }
    }

    Context '-Check and -WhatIf' {
        It 'passes when the file is current' {
            Invoke-Generator -Root $script:Root

            { Invoke-Generator -Root $script:Root -Check } | Should -Not -Throw
        }

        It 'fails when the file is out of date, and leaves it alone' {
            $before = Get-NoticeFileText -Root $script:Root

            { Invoke-Generator -Root $script:Root -Check } | Should -Throw '*is out of date*'

            Get-NoticeFileText -Root $script:Root | Should -BeExactly $before
        }

        It 'changes nothing under -WhatIf' {
            $before = Get-NoticeFileText -Root $script:Root

            Invoke-Generator -Root $script:Root -WhatIfRun

            Get-NoticeFileText -Root $script:Root | Should -BeExactly $before
        }
    }

    Context 'the container image notices' {
        It 'fills the image file with a .NET-only summary, the package table and the license texts, and leaves the rest alone' {
            Invoke-ImageGenerator -Root $script:Root

            $text = Get-ImageNoticeText -Root $script:Root
            $summary = Get-GeneratedLine -Text $text -Name 'summary'
            $summary[0] | Should -Be '| License | Packages |'
            $summary[2] | Should -Be '| MIT | 2 |'
            $summary[3..($summary.Count - 1)] | Should -Be @('| Apache-2.0 | 1 |', '| BSD-3-Clause | 1 |', '| Custom (see License texts) | 1 |', '| Unknown | 1 |')
            Get-TableEntry -Text $text -Name 'dotnet' | Should -Be @('Alpha.Lib 1.2.3', 'Beta.Tool 2.0.0', 'Delta.Custom 4.0.0', 'Epsilon.Old 1.0.0', 'Gamma.Sdk 3.1.0', 'Zeta.Silent 0.1.0')
            $text | Should -Not -Match 'nolicense'
            $text | Should -Match 'Image hand-written introduction that must survive\.'
            $text | Should -Match 'Image hand-written closing that must survive\.'
            $text | Should -Not -Match 'stale'
        }

        It 'updates the repository-wide file and the image file from their default places when no path is named' {
            Invoke-RepositoryGenerator -Root $script:Root

            Get-RepositoryFileText -Root $script:Root -RelativePath 'THIRD-PARTY-NOTICES.md' | Should -Not -Match 'stale'
            Get-RepositoryFileText -Root $script:Root -RelativePath 'src/control-plane/THIRD-PARTY-NOTICES.md' | Should -Not -Match 'stale'
        }

        It 'leaves the image file alone when only the repository-wide file is named' {
            Invoke-RepositoryGenerator -Root $script:Root -Argument @{ NoticesPath = (Join-Path -Path $script:Root -ChildPath 'THIRD-PARTY-NOTICES.md') }

            Get-RepositoryFileText -Root $script:Root -RelativePath 'THIRD-PARTY-NOTICES.md' | Should -Not -Match 'stale'
            Get-RepositoryFileText -Root $script:Root -RelativePath 'src/control-plane/THIRD-PARTY-NOTICES.md' | Should -Match 'stale image summary'
        }

        It 'leaves the repository-wide file alone when only the image file is named' {
            Invoke-RepositoryGenerator -Root $script:Root -Argument @{ ImageNoticesPath = (Join-Path -Path $script:Root -ChildPath 'src/control-plane/THIRD-PARTY-NOTICES.md') }

            Get-RepositoryFileText -Root $script:Root -RelativePath 'src/control-plane/THIRD-PARTY-NOTICES.md' | Should -Not -Match 'stale'
            Get-RepositoryFileText -Root $script:Root -RelativePath 'THIRD-PARTY-NOTICES.md' | Should -Match 'stale summary'
        }

        It 'checks both default files when no path is named' {
            { Invoke-RepositoryGenerator -Root $script:Root -Argument @{ Check = $true } } | Should -Throw '*are out of date*'

            Invoke-RepositoryGenerator -Root $script:Root
            { Invoke-RepositoryGenerator -Root $script:Root -Argument @{ Check = $true } } | Should -Not -Throw
        }

        It 'reproduces the standard text of each license the packages use once, before the texts that are not standard' {
            Invoke-ImageGenerator -Root $script:Root

            $licenseTexts = (Get-GeneratedLine -Text (Get-ImageNoticeText -Root $script:Root) -Name 'license-texts') -join "`n"
            @([regex]::Matches($licenseTexts, '(?m)^### (.+)$') | ForEach-Object { $_.Groups[1].Value }) |
                Should -Be @('Apache-2.0', 'BSD-3-Clause', 'MIT', 'Delta.Custom 4.0.0')
            $licenseTexts | Should -Match 'Apache standard text \(fixture\)'
            $licenseTexts | Should -Match 'MIT standard text \(fixture\)'
            $licenseTexts | Should -Not -Match 'Unknown'
        }

        It 'offers each license of an SPDX expression once' {
            Add-DualLicensePackage -Root $script:Root

            Invoke-ImageGenerator -Root $script:Root

            $text = Get-ImageNoticeText -Root $script:Root
            Get-TableEntry -Text $text -Name 'dotnet' | Should -Contain 'Eta.Dual 1.0.0'
            @([regex]::Matches($text, '(?m)^### (MIT|Apache-2\.0)$')).Count | Should -Be 2
        }

        It 'stops, naming the license, when a license has no standard text' {
            Remove-Item -LiteralPath (Join-Path -Path $script:Root -ChildPath 'license-texts' -AdditionalChildPath 'BSD-3-Clause.txt')

            { Invoke-ImageGenerator -Root $script:Root } | Should -Throw "*'BSD-3-Clause'*Add the standard text*"
        }

        It 'warns about a package that declares no license' {
            $arguments = @{
                ImageNoticesPath = Join-Path -Path $script:Root -ChildPath 'image' -AdditionalChildPath 'THIRD-PARTY-NOTICES.md'
                LicenseTextsPath = Join-Path -Path $script:Root -ChildPath 'license-texts'
                AssetsPath       = Join-Path -Path $script:Root -ChildPath 'project.assets.json'
            }

            & (Join-Path -Path $script:Root -ChildPath 'scripts' -AdditionalChildPath 'Update-ThirdPartyNotices.ps1') @arguments -WarningAction SilentlyContinue -WarningVariable warnings 6>$null

            ($warnings -join "`n") | Should -Match 'Zeta\.Silent 0\.1\.0 declares no license'
        }

        It 'checks both files together, and names every one that is out of date' {
            { Invoke-ImageGenerator -Root $script:Root -Both -Check } | Should -Throw '*THIRD-PARTY-NOTICES.md*THIRD-PARTY-NOTICES.md*are out of date*'

            Invoke-ImageGenerator -Root $script:Root -Both
            { Invoke-ImageGenerator -Root $script:Root -Both -Check } | Should -Not -Throw

            Invoke-Generator -Root $script:Root
            Set-Content -LiteralPath (Join-Path -Path $script:Root -ChildPath 'image' -AdditionalChildPath 'THIRD-PARTY-NOTICES.md') -Value (Get-ImageNoticeText -Root $script:Root).Replace('| MIT | 2 |', '| MIT | 3 |') -Encoding utf8 -NoNewline
            { Invoke-ImageGenerator -Root $script:Root -Both -Check } | Should -Throw '*image*THIRD-PARTY-NOTICES.md is out of date*'
        }
    }

    Context 'inputs that are missing' {
        It 'tells you to restore when the assets file is missing' {
            Remove-Item -LiteralPath (Join-Path -Path $script:Root -ChildPath 'project.assets.json')

            { Invoke-Generator -Root $script:Root } | Should -Throw '*dotnet restore*'
        }

        It 'names the markers it cannot find' {
            Set-Content -LiteralPath (Join-Path -Path $script:Root -ChildPath 'THIRD-PARTY-NOTICES.md') -Value "# Notices without markers`n" -Encoding utf8

            { Invoke-Generator -Root $script:Root } | Should -Throw '*BEGIN GENERATED: summary*'
        }

        It 'names a package that is not in the NuGet package folder' {
            Remove-Item -LiteralPath (Join-Path -Path $script:Root -ChildPath 'packages' -AdditionalChildPath 'alpha.lib') -Recurse -Force

            { Invoke-Generator -Root $script:Root } | Should -Throw '*Alpha.Lib/1.2.3*'
        }
    }
}

Describe 'THIRD-PARTY-NOTICES.md' {
    BeforeAll {
        $repoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', '..')).Path
        $script:Notices = Get-Content -LiteralPath (Join-Path -Path $repoRoot -ChildPath 'THIRD-PARTY-NOTICES.md') -Raw
    }

    It 'has the markers that the generator fills' -ForEach @('summary', 'dotnet', 'npm', 'license-texts') {
        $script:Notices | Should -Match ([regex]::Escape("<!-- BEGIN GENERATED: $_ -->"))
        $script:Notices | Should -Match ([regex]::Escape("<!-- END GENERATED: $_ -->"))
    }
}

Describe 'the container image notices in the repository' {
    BeforeAll {
        $script:ImageRepoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', '..')).Path
        $script:ImageNotices = Get-Content -LiteralPath (Join-Path -Path $script:ImageRepoRoot -ChildPath 'src' -AdditionalChildPath 'control-plane', 'THIRD-PARTY-NOTICES.md') -Raw
    }

    It 'has the markers that the generator fills' -ForEach @('summary', 'dotnet', 'license-texts') {
        $script:ImageNotices | Should -Match ([regex]::Escape("<!-- BEGIN GENERATED: $_ -->"))
        $script:ImageNotices | Should -Match ([regex]::Escape("<!-- END GENERATED: $_ -->"))
    }

    It 'is published with the app, so the container image carries it' {
        $project = Get-Content -LiteralPath (Join-Path -Path $script:ImageRepoRoot -ChildPath 'src' -AdditionalChildPath 'control-plane', 'src', 'Forge.ControlPlane', 'Forge.ControlPlane.csproj') -Raw

        $project | Should -Match 'THIRD-PARTY-NOTICES\.md'
        $project | Should -Match 'CopyToPublishDirectory'
    }

    It 'has the standard text of the licenses most packages use' -ForEach @('MIT', 'Apache-2.0') {
        $text = Get-Content -LiteralPath (Join-Path -Path $script:ImageRepoRoot -ChildPath 'scripts' -AdditionalChildPath 'license-texts', "$_.txt") -Raw

        $text.Length | Should -BeGreaterThan 1000
    }
}
