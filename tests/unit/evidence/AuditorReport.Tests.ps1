#Requires -Version 7.4
#Requires -Modules Pester

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:TemplatePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'evidence-templates' 'auditor-report.html'
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceCommon.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceBundle.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ComplianceMapping.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'AuditorReport.psm1') -Force
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'New-AuditorReport' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($caseDirectory)
        $script:OutputPath = Join-Path $caseDirectory 'report.html'
        $script:EvidencePath = Join-Path $caseDirectory 'evidence.json'
        [System.IO.File]::WriteAllText($script:EvidencePath, '{"ok":true}', [System.Text.UTF8Encoding]::new($false))
        $script:Run = Read-EvidenceJson -Path (Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json')
        $script:Run['Artifacts'][0]['SourcePath'] = $script:EvidencePath
        $script:Run['Artifacts'] = [object[]]@($script:Run['Artifacts'][0])
        $script:Run['Results'][3]['findings'][0]['title'] = '<script>alert(1)</script>'
    }

    It 'renders the data-only HTML template and encodes every dynamic value' {
        $written = New-AuditorReport -Run $script:Run -TemplatePath $script:TemplatePath -OutPath $script:OutputPath
        $html = [System.IO.File]::ReadAllText($script:OutputPath, [System.Text.UTF8Encoding]::new($false, $true))

        $written.path | Should -Be ([System.IO.Path]::GetFullPath($script:OutputPath))
        $written.sha256 | Should -Match '^[0-9a-f]{64}$'
        $html | Should -Match '<html lang="en">'
        $html | Should -Match '<th scope="col">'
        $html | Should -Match '&lt;script&gt;alert\(1\)&lt;/script&gt;'
        $html | Should -Not -Match '<script(?:\s|>)'
        $html | Should -Not -Match '(?:src|href)="https?://'
    }

    It 'never presents an unknown recovery verdict as met' {
        $script:Run['Measured']['comparison'][0]['verdict'] = 'unknown'

        New-AuditorReport -Run $script:Run -TemplatePath $script:TemplatePath -OutPath $script:OutputPath | Out-Null
        $html = [System.IO.File]::ReadAllText($script:OutputPath)

        $html | Should -Match '>unknown<'
        $html | Should -Not -Match '>met<'
    }

    It 'shows artifact hashes, mappings, cost state, remediation, limits and verifier authority' {
        New-AuditorReport -Run $script:Run -TemplatePath $script:TemplatePath -OutPath $script:OutputPath | Out-Null
        $html = [System.IO.File]::ReadAllText($script:OutputPath)

        $html | Should -Match 'report\.html'
        $html | Should -Match '[0-9a-f]{12}'
        $html | Should -Match 'No mapping states that a framework has been attained'
        $html | Should -Match 'Billing is pending while metered cost is unavailable'
        $html | Should -Match 'Lock the immutability setting'
        $html | Should -Match 'Test-EvidenceBundle'
        $html | Should -Match 'Limits'
        $html | Should -Match 'Sign-off'
        Test-ComplianceWording -Text $html | Should -BeTrue
    }
}
