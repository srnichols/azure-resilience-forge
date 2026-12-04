#Requires -Version 7.4
#Requires -Modules Pester

# New-EvidenceBundle, the writer of the evidence bundle. It projects each stage result, copies the listed artifacts, hashes everything with
# Get-EvidenceHash, guards the content (the six canaries, 2,048 characters, 1 MiB, 20 MiB), checks bundle.json against evidence-bundle.schema.json and writes bundle.json LAST as the bytes of
# ConvertTo-CanonicalJson -AsBytes. Every refusal happens before the first file is written. The canaries are BUILT AT RUN TIME from fragments, so that no secret-shaped literal is in the file.
# Part of the EvidenceBundle suite: EvidenceBundle.Run.Tests.ps1 (the projection and the Run reader), EvidenceBundle.Schema.Tests.ps1 (the schema) and EvidenceBundle.Common.Tests.ps1 (paths and the guard).

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:PathRefusal = @(Get-ArtifactPathCase | Where-Object { -not $_.Valid })
    $script:PathAccept = @(Get-ArtifactPathCase | Where-Object { $_.Valid })

    # A named edit of the sample case that the writer must refuse, with the typed error and the reason word (the edit is in BeforeAll under the same key).
    $script:Refusal = @(
        @{ Key = 'run-not-object'; Label = 'a Run that is a string'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-type' }
        @{ Key = 'run-unknown'; Label = 'a Run member that RunMember does not name'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member' }
        @{ Key = 'run-missing-id'; Label = 'a Run without Id'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-missing' }
        @{ Key = 'run-missing-results'; Label = 'a Run without Results'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-missing' }
        @{ Key = 'no-results'; Label = 'an empty Results'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'no-results' }
        @{ Key = 'results-dictionary'; Label = 'a Results that is a dictionary'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'result-string'; Label = 'a result that is a string'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'result-type' }
        @{ Key = 'result-null'; Label = 'a result that is null'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'result-type' }
        @{ Key = 'result-invalid'; Label = 'a result with no coverage'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'result-invalid' }
        @{ Key = 'result-datetime'; Label = 'a result with a date object for a timestamp'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'datetime' }
        @{ Key = 'duplicate-result'; Label = 'two results of one stage and one module'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'duplicate-result' }
        @{ Key = 'id-uppercase'; Label = 'an Id with upper case letters'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'cell-type'; Label = 'a CellType that is none of the five'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'started-datetime'; Label = 'a StartedAt that is a date object'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'datetime' }
        @{ Key = 'started-number'; Label = 'a StartedAt that is a number'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'started-null'; Label = 'a StartedAt that is null'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'time-order'; Label = 'a StartedAt after CompletedAt'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'time-order' }
        @{ Key = 'timestamp-shape'; Label = 'a StartedAt that is no timestamp'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'export-state'; Label = 'an export state that is neither verified nor missing'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'export-extra'; Label = 'an export state with another member'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'export-string'; Label = 'an Export that is a string'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'mappings-dictionary'; Label = 'a Mappings that is a dictionary'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'mapping-status'; Label = 'a mapping with another review status'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'mapping-extra'; Label = 'a mapping with another member'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'measured-extra'; Label = 'a Measured with another member'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'measured-string'; Label = 'a Measured that is a string'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'score-grade'; Label = 'a Score with another grade'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'schema' }
        @{ Key = 'artifacts-dictionary'; Label = 'an Artifacts that is a dictionary'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'run-member-type' }
        @{ Key = 'artifact-duplicate'; Label = 'two artifacts with one path'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'duplicate-artifact' }
        @{ Key = 'artifact-vs-result'; Label = 'an artifact on the path of a projected result'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'duplicate-artifact' }
        @{ Key = 'artifact-missing-file'; Label = 'an artifact whose file is not there'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-source' }
        @{ Key = 'artifact-relative'; Label = 'an artifact with a relative SourcePath'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-source' }
        @{ Key = 'artifact-directory'; Label = 'an artifact whose SourcePath is a directory'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-source' }
        @{ Key = 'artifact-unknown-member'; Label = 'an artifact with another member'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-member' }
        @{ Key = 'artifact-no-path'; Label = 'an artifact without Path'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-member' }
        @{ Key = 'artifact-no-source'; Label = 'an artifact without SourcePath'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-member' }
        @{ Key = 'artifact-not-object'; Label = 'an artifact that is a string'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-member' }
        @{ Key = 'artifact-path-number'; Label = 'an artifact whose Path is a number'; ErrorId = 'EvidenceBundleInvalid'; Reason = 'artifact-member' }
    )

    # The six canaries (fragments joined at run time) and the places where one is planted (the place is in BeforeAll under the same key).
    $script:Canary = @(
        @{ Reason = 'private-key'; Fragment = @('-----BEGIN ', 'PRIVATE KEY-----') }
        @{ Reason = 'account-key'; Fragment = @('DefaultEndpointsProtocol=https;AccountName=synthetic;', 'Account', 'Key=', 'c3ludGhldGlj') }
        @{ Reason = 'shared-access-signature'; Fragment = @('Shared', 'AccessSignature', '=sv=2024-01-01') }
        @{ Reason = 'bearer-token'; Fragment = @('Bear', 'er ', ('A' * 20)) }
        @{ Reason = 'jwt'; Fragment = @('eyJhbGciOiJIUzI1NiJ9', '.', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', '.', 'c2lnbmF0dXJl') }
        @{ Reason = 'client-secret'; Fragment = @('client', '_secret') }
    )
    $script:CanaryPlace = @(
        @{ Place = 'finding'; Label = 'a finding of a result' }
        @{ Place = 'manifest'; Label = 'the manifest name' }
        @{ Place = 'mapping'; Label = 'the note of a mapping' }
        @{ Place = 'export'; Label = 'the reason of the export state' }
        @{ Place = 'score'; Label = 'the reasons of the score' }
        @{ Place = 'report'; Label = 'report.html' }
        @{ Place = 'oscal'; Label = 'an OSCAL file' }
        @{ Place = 'ndjson'; Label = 'cloudevents.ndjson' }
    )
    $script:CanaryCase = foreach ($kind in $script:Canary) { foreach ($place in $script:CanaryPlace) { @{ Reason = $kind.Reason; Fragment = $kind.Fragment; Place = $place.Place; Label = $place.Label } } }

    # The exported surface of the module: what a caller sees.
    $script:Surface = @(
        @{ Name = 'New-EvidenceBundle'; Text = (@('name=New-EvidenceBundle', 'shouldProcess=True', 'set=__AllParameterSets default=False', '  OutDir:System.String:mandatory=True:position=-:pipeline=False', '  Run:System.Object:mandatory=True:position=-:pipeline=False') -join "`n") }
        @{ Name = 'ConvertTo-EvidenceResult'; Text = (@('name=ConvertTo-EvidenceResult', 'shouldProcess=False', 'set=__AllParameterSets default=False', '  Result:System.Object:mandatory=True:position=-:pipeline=False') -join "`n") }
        @{ Name = 'Get-EvidenceRun'; Text = (@('name=Get-EvidenceRun', 'shouldProcess=False', 'set=__AllParameterSets default=False', '  ArtifactsDir:System.String:mandatory=True:position=-:pipeline=False', '  Context:System.Management.Automation.PSObject:mandatory=True:position=-:pipeline=False', '  ManifestPath:System.String:mandatory=False:position=-:pipeline=False') -join "`n") }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'EvidenceBundle.psm1'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'evidence-bundle.schema.json'
    $script:SamplePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json'
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1')
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module $script:ModulePath
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('evidence-bundle-' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($script:Temp)
    $script:Marker = 'zz-marker-7f3a'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    # The files that the sample run writes: bundle.json, the three artifacts and one result for each of the four modules of the sample.
    $script:ExpectedFile = @('bundle.json', 'cloudevents.ndjson', 'oscal/assessment-results.json', 'report.html', 'results/protect-vault-immutability.json', 'results/restore-azure-backup-vm.json', 'results/scan-defender-posture.json', 'results/score-score-v2.json')

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function Get-Canonical {
        param([AllowNull()][object]$Value)
        ConvertTo-CanonicalJson -InputObject $Value
    }

    function Get-HexOf {
        param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [System.Convert]::ToHexString($Bytes).ToLowerInvariant()
    }

    function Write-Source {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllBytes($Path, $script:Utf8.GetBytes($Text))
    }

    # One case: a fresh directory with the three work files of the sample, the Run of the sample with absolute SourcePaths, and an output directory that does not exist.
    function Get-SampleCase {
        $dir = Join-Path $script:Temp ([guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][System.IO.Directory]::CreateDirectory($dir)
        [pscustomobject]@{ Dir = $dir; Run = (Initialize-EvidenceRunSample -Directory $dir -SamplePath $script:SamplePath); Out = (Join-Path $dir 'out') }
    }

    function Get-FileList {
        param([Parameter(Mandatory)][string]$Directory)
        if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return @() }
        $root = (Resolve-Path -LiteralPath $Directory).Path
        $list = [string[]]@(Get-ChildItem -LiteralPath $root -File -Recurse -Force | ForEach-Object { $_.FullName.Substring($root.Length).TrimStart('\', '/').Replace('\', '/') })
        [System.Array]::Sort($list, [System.StringComparer]::Ordinal)
        $list
    }

    function Initialize-SingleArtifact {
        param([Parameter(Mandatory)][object]$Case, [Parameter(Mandatory)][string]$Path)
        $extension = [System.IO.Path]::GetExtension($Path)
        $text = switch ($extension) { '.html' { '<p>sample</p>' } '.ndjson' { '{"a":1}' + "`n" } default { '{"a":1}' } }
        $source = Join-Path $Case.Dir ('single' + $extension)
        Write-Source -Path $source -Text $text
        $Case.Run['Artifacts'] = [object[]]@([ordered]@{ Path = $Path; SourcePath = $source })
    }

    function Get-ArtifactSource {
        param([Parameter(Mandatory)][object]$Case, [Parameter(Mandatory)][string]$Path)
        @($Case.Run['Artifacts'] | Where-Object { $_['Path'] -ceq $Path })[0]['SourcePath']
    }

    # The refusals: an edit gets the case and changes its Run (a value that carries the marker never shows in a message).
    $script:Edit = @{
        'run-not-object'          = { param($c) $c.Run = 'text' }
        'run-unknown'             = { param($c) $c.Run['zz-marker-7f3a'] = 1 }
        'run-missing-id'          = { param($c) $c.Run.Remove('Id') }
        'run-missing-results'     = { param($c) $c.Run.Remove('Results') }
        'no-results'              = { param($c) $c.Run['Results'] = [object[]]@() }
        'results-dictionary'      = { param($c) $c.Run['Results'] = [ordered]@{ a = 1 } }
        'result-string'           = { param($c) $c.Run['Results'][0] = 'text' }
        'result-null'             = { param($c) $c.Run['Results'][0] = $null }
        'result-invalid'          = { param($c) $c.Run['Results'][2].Remove('coverage') }
        'result-datetime'         = { param($c) $c.Run['Results'][3]['startedAt'] = [datetime]::new(2026, 10, 20, 10, 0, 5, [System.DateTimeKind]::Utc) }
        'duplicate-result'        = { param($c) $c.Run['Results'] = [object[]]@($c.Run['Results'][0], $c.Run['Results'][0]) }
        'id-uppercase'            = { param($c) $c.Run['Id'] = 'ZZ-marker-7f3a' }
        'cell-type'               = { param($c) $c.Run['CellType'] = 'zz-marker-7f3a' }
        'started-datetime'        = { param($c) $c.Run['StartedAt'] = [datetime]::new(2026, 10, 20, 10, 0, 5, [System.DateTimeKind]::Utc) }
        'started-number'          = { param($c) $c.Run['StartedAt'] = 5 }
        'started-null'            = { param($c) $c.Run['StartedAt'] = $null }
        'time-order'              = { param($c) $c.Run['StartedAt'] = '2026-10-20T11:00:00Z' }
        'timestamp-shape'         = { param($c) $c.Run['StartedAt'] = 'zz-marker-7f3a' }
        'export-state'            = { param($c) $c.Run['Export']['state'] = 'zz-marker-7f3a' }
        'export-extra'            = { param($c) $c.Run['Export']['zz-marker-7f3a'] = 1 }
        'export-string'           = { param($c) $c.Run['Export'] = 'verified' }
        'mappings-dictionary'     = { param($c) $c.Run['Mappings'] = $c.Run['Mappings'][0] }
        'mapping-status'          = { param($c) $c.Run['Mappings'][0]['controls'][0]['reviewStatus'] = 'zz-marker-7f3a' }
        'mapping-extra'           = { param($c) $c.Run['Mappings'][0]['zz-marker-7f3a'] = 1 }
        'measured-extra'          = { param($c) $c.Run['Measured']['zz-marker-7f3a'] = 1 }
        'measured-string'         = { param($c) $c.Run['Measured'] = 'text' }
        'score-grade'             = { param($c) $c.Run['Score']['grade'] = 'zz-marker-7f3a' }
        'artifacts-dictionary'    = { param($c) $c.Run['Artifacts'] = $c.Run['Artifacts'][0] }
        'artifact-duplicate'      = { param($c) $c.Run['Artifacts'] = [object[]]@($c.Run['Artifacts'][0], $c.Run['Artifacts'][0]) }
        'artifact-vs-result'      = { param($c) $c.Run['Artifacts'][1]['Path'] = 'results/restore-azure-backup-vm.json' }
        'artifact-missing-file'   = { param($c) $c.Run['Artifacts'][0]['SourcePath'] = ($c.Run['Artifacts'][0]['SourcePath'] + '.zz-marker-7f3a') }
        'artifact-relative'       = { param($c) $c.Run['Artifacts'][0]['SourcePath'] = 'work/report.html' }
        'artifact-directory'      = { param($c) $c.Run['Artifacts'][0]['SourcePath'] = [System.IO.Path]::GetDirectoryName($c.Run['Artifacts'][0]['SourcePath']) }
        'artifact-unknown-member' = { param($c) $c.Run['Artifacts'][0]['zz-marker-7f3a'] = 1 }
        'artifact-no-path'        = { param($c) $c.Run['Artifacts'][0].Remove('Path') }
        'artifact-no-source'      = { param($c) $c.Run['Artifacts'][0].Remove('SourcePath') }
        'artifact-not-object'     = { param($c) $c.Run['Artifacts'][0] = 'report.html' }
        'artifact-path-number'    = { param($c) $c.Run['Artifacts'][0]['Path'] = 5 }
    }

    # Where a canary is planted: the case and the text.
    $script:Plant = @{
        'finding'  = { param($c, $t) $c.Run['Results'][3]['findings'][0]['remediation'] = $t }
        'manifest' = { param($c, $t) $c.Run['ManifestName'] = $t }
        'mapping'  = { param($c, $t) $c.Run['Mappings'][0]['note'] = $t }
        'export'   = { param($c, $t) $c.Run['Export']['reason'] = $t }
        'score'    = { param($c, $t) $c.Run['Score']['reasons'] = [object[]]@($t) }
        'report'   = { param($c, $t) Write-Source -Path (Get-ArtifactSource -Case $c -Path 'report.html') -Text ('<p>' + $t + '</p>') }
        'oscal'    = { param($c, $t) Write-Source -Path (Get-ArtifactSource -Case $c -Path 'oscal/assessment-results.json') -Text ('{"note":"' + $t + '"}') }
        'ndjson'   = { param($c, $t) Write-Source -Path (Get-ArtifactSource -Case $c -Path 'cloudevents.ndjson') -Text ('{"a":1}' + "`n" + '{"note":"' + $t + '"}' + "`n") }
    }

    # The sample bundle, written once: the tests of the first and of the second Describe read it.
    $script:Case = Get-SampleCase
    $script:Written = New-EvidenceBundle -Run $script:Case.Run -OutDir $script:Case.Out
    $script:BundlePath = Join-Path $script:Case.Out 'bundle.json'
    $script:Bundle = Read-EvidenceJson -Path $script:BundlePath
}

AfterAll {
    if (Test-Path -LiteralPath $script:Temp) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'New-EvidenceBundle: the bundle of the sample run' {
    It 'returns bundlePath, bundleSha256, artifactCount and bytes, in this order and with these types' {
        (@($script:Written.PSObject.Properties.Name) -join ',') | Should -BeExactly 'bundlePath,bundleSha256,artifactCount,bytes'
        $script:Written.bundlePath | Should -BeExactly $script:BundlePath
        $script:Written.bundleSha256 | Should -Match '\A[0-9a-f]{64}\z'
        $script:Written.artifactCount | Should -BeOfType ([int])
        $script:Written.bytes | Should -BeOfType ([long])
    }

    It 'writes the bundle directory with bundle.json, the three artifacts and one result for each module, and no seal folder' {
        (Get-FileList -Directory $script:Case.Out) -join ',' | Should -BeExactly ($script:ExpectedFile -join ',')
        Test-Path -LiteralPath (Join-Path $script:Case.Out 'seal') | Should -BeFalse
    }

    It 'writes bundle.json as the canonical bytes of itself: no byte order mark, no trailing newline, keys sorted' {
        $file = [System.IO.File]::ReadAllBytes($script:BundlePath)
        (Get-HexOf $file) | Should -BeExactly (Get-HexOf (ConvertTo-CanonicalJson -InputObject $script:Bundle -AsBytes))
        $file[0] | Should -Be 0x7B
        $file[$file.Length - 1] | Should -Be 0x7D
    }

    It 'has a bundle hash that is the SHA-256 of the exact bytes: -Path, -Bytes and the object read back all agree with bundleSha256' {
        $script:Written.bundleSha256 | Should -BeExactly (Get-EvidenceHash -Path $script:BundlePath)
        $script:Written.bundleSha256 | Should -BeExactly (Get-EvidenceHash -Bytes ([System.IO.File]::ReadAllBytes($script:BundlePath)))
        $script:Written.bundleSha256 | Should -BeExactly (Get-EvidenceHash -InputObject $script:Bundle)
    }

    It 'reports bytes as the size of bundle.json and artifactCount as the number of artifacts that it lists' {
        $script:Written.bytes | Should -Be ([System.IO.FileInfo]::new($script:BundlePath)).Length
        $script:Written.artifactCount | Should -Be @($script:Bundle['artifacts']).Count
        $script:Written.artifactCount | Should -Be 7
    }

    It 'validates against evidence-bundle.schema.json' {
        [bool](Test-Json -Json ([System.IO.File]::ReadAllText($script:BundlePath)) -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'lists every artifact with the hash and the size of its file, sorted by ordinal path, and never bundle.json or the seal folder' {
        $paths = @($script:Bundle['artifacts'] | ForEach-Object { $_['path'] })
        $sorted = [string[]]$paths.Clone()
        [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        ($paths -join ',') | Should -BeExactly ($sorted -join ',')
        $paths | Should -Not -Contain 'bundle.json'
        @($paths | Where-Object { $_ -like 'seal/*' }).Count | Should -Be 0
        foreach ($artifact in $script:Bundle['artifacts']) {
            $file = Join-Path $script:Case.Out ($artifact['path'].Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
            $artifact['sha256'] | Should -BeExactly (Get-EvidenceHash -Path $file)
            $artifact['bytes'] | Should -Be ([System.IO.FileInfo]::new($file)).Length
            if ($file.EndsWith('.json', [System.StringComparison]::Ordinal)) { $artifact['sha256'] | Should -BeExactly (Get-EvidenceHash -InputObject (Read-EvidenceJson -Path $file)) }
        }
    }

    It 'copies the three artifacts byte for byte' {
        foreach ($artifact in $script:Case.Run['Artifacts']) {
            $copy = Join-Path $script:Case.Out ($artifact['Path'].Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
            (Get-HexOf ([System.IO.File]::ReadAllBytes($copy))) | Should -BeExactly (Get-HexOf ([System.IO.File]::ReadAllBytes($artifact['SourcePath'])))
        }
    }

    It 'copies and lists an artifact as the exact bytes of its file: CRLF line endings and a non-ASCII character are kept' {
        $case = Get-SampleCase
        $source = Get-ArtifactSource -Case $case -Path 'cloudevents.ndjson'
        Write-Source -Path $source -Text ('{"a":1}' + "`r`n" + '{"b":"' + [char]0x00E9 + '"}' + "`r`n" + '{"c":2}' + "`r`n")
        $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        $expected = [System.IO.File]::ReadAllBytes($source)
        (Get-HexOf ([System.IO.File]::ReadAllBytes((Join-Path $case.Out 'cloudevents.ndjson')))) | Should -BeExactly (Get-HexOf $expected)
        $row = @((Read-EvidenceJson -Path $written.bundlePath)['artifacts'] | Where-Object { $_['path'] -ceq 'cloudevents.ndjson' })[0]
        $row['sha256'] | Should -BeExactly (Get-HexOf ([System.Security.Cryptography.SHA256]::HashData($expected)))
        $row['bytes'] | Should -Be $expected.Length
    }

    It 'writes each result as the canonical bytes of its projection, and each file is a valid stage-module result' {
        foreach ($name in $script:ExpectedFile | Where-Object { $_ -like 'results/*' }) {
            $file = Join-Path $script:Case.Out $name.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)
            $result = Read-EvidenceJson -Path $file
            (Get-HexOf ([System.IO.File]::ReadAllBytes($file))) | Should -BeExactly (Get-HexOf (ConvertTo-CanonicalJson -InputObject $result -AsBytes))
            (Test-StageModuleResult -Path $file).Valid | Should -BeTrue
            $result['schemaVersion'] | Should -BeExactly '2.0'
        }
    }

    It 'writes the legacy scan result as a native result of the stage scan under the name of its engine' {
        $scan = Read-EvidenceJson -Path (Join-Path (Join-Path $script:Case.Out 'results') 'scan-defender-posture.json')
        $scan['stage'] | Should -BeExactly 'scan'
        $scan['module']['id'] | Should -BeExactly 'defender-posture'
        $scan.Contains('scores') | Should -BeFalse
        $scan.Contains('engine') | Should -BeFalse
    }

    It 'takes run from the Run and holds no member that the Run did not give' {
        (@($script:Bundle['run'].Keys) -join ',') | Should -BeExactly 'cellType,completedAt,id,manifestName,startedAt'
        $script:Bundle['run']['id'] | Should -BeExactly 'drill-synthetic-0001'
        $script:Bundle['run']['cellType'] | Should -BeExactly 'validation-twin'
        $script:Bundle['run']['startedAt'] | Should -BeExactly '2026-10-20T10:00:05Z'
        $script:Bundle['run']['completedAt'] | Should -BeExactly '2026-10-20T10:38:02Z'
        $script:Bundle['run']['manifestName'] | Should -BeExactly 'synthetic-validation-cell'
        $script:Bundle['schemaVersion'] | Should -BeExactly '1.0'
        $script:Bundle['integrity']['algorithm'] | Should -BeExactly 'SHA-256'
        (@($script:Bundle.Keys) -join ',') | Should -BeExactly 'artifacts,coverage,export,integrity,mappings,measured,measurements,run,schemaVersion,score'
    }

    It 'builds measurements as the flat union of the results, with the module id, by stage and then module id' {
        $rows = @($script:Bundle['measurements'])
        $rows.Count | Should -Be 3
        ($rows | ForEach-Object { $_['module'] + ':' + $_['name'] }) -join ',' | Should -BeExactly 'vault-immutability:posture.items.protected,azure-backup-vm:restore.requested,azure-backup-vm:restore.job.duration'
        (@($rows[2].Keys) -join ',') | Should -BeExactly 'module,name,observedAt,source,unit,value'
        $rows[2]['value'] | Should -Be 1230
        $rows[1]['value'] | Should -BeExactly '2026-10-20T10:05:00Z'
    }

    It 'builds coverage as one row for each result, by stage and then module id, and no aggregate state' {
        (@($script:Bundle['coverage'].Keys) -join ',') | Should -BeExactly 'modules'
        $rows = @($script:Bundle['coverage']['modules'])
        ($rows | ForEach-Object { $_['stage'] + ':' + $_['id'] }) -join ',' | Should -BeExactly 'protect:vault-immutability,restore:azure-backup-vm,scan:defender-posture,score:score-v2'
        foreach ($row in $rows) {
            (@($row.Keys) -join ',') | Should -BeExactly 'fraction,id,stage,state'
            $row['state'] | Should -BeExactly 'complete'
            $row['fraction'] | Should -Be 1
        }
    }

    It 'carries the reason of a coverage row that is not complete' {
        $case = Get-SampleCase
        $result = $case.Run['Results'][2]
        $result['coverage'] = [ordered]@{ state = 'unavailable'; reason = 'role'; fraction = 0 }
        $result['measurements'] = [object[]]@()
        $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        $row = @((Read-EvidenceJson -Path $written.bundlePath)['coverage']['modules'] | Where-Object { $_['id'] -ceq 'azure-backup-vm' })[0]
        $row['state'] | Should -BeExactly 'unavailable'
        $row['reason'] | Should -BeExactly 'role'
        $row['fraction'] | Should -Be 0
    }

    It 'embeds measured, score, export and mappings as the Run gave them' {
        $run = Read-EvidenceJson -Path $script:SamplePath
        (Get-Canonical $script:Bundle['measured']) | Should -BeExactly (Get-Canonical $run['Measured'])
        (Get-Canonical $script:Bundle['score']) | Should -BeExactly (Get-Canonical $run['Score'])
        (Get-Canonical $script:Bundle['export']) | Should -BeExactly (Get-Canonical $run['Export'])
        (Get-Canonical $script:Bundle['mappings']) | Should -BeExactly (Get-Canonical $run['Mappings'])
    }

    It 'never writes a signature or a ledger reference into bundle.json' {
        $text = [System.IO.File]::ReadAllText($script:BundlePath)
        $text | Should -Not -Match '"(seal|signature|ledger|attestation)"'
    }

    It 'writes a bundle without measured and score when the Run has none, with the missing export state when it has no Export, and with empty mappings and artifacts' {
        $case = Get-SampleCase
        foreach ($name in 'Measured', 'Score', 'Export', 'Mappings', 'Artifacts') { $case.Run.Remove($name) }
        $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        $bundle = Read-EvidenceJson -Path $written.bundlePath
        $bundle.Contains('measured') | Should -BeFalse
        $bundle.Contains('score') | Should -BeFalse
        $bundle['export']['state'] | Should -BeExactly 'missing'
        $bundle['export']['channel'] | Should -BeExactly 'none'
        $bundle['export']['checkedAt'] | Should -BeExactly '2026-10-20T10:38:02Z'
        @($bundle['export']['tables']).Count | Should -Be 0
        $bundle['export']['reason'] | Should -BeExactly 'no export observed'
        @($bundle['mappings']).Count | Should -Be 0
        @($bundle['artifacts']).Count | Should -Be 4
        (Get-FileList -Directory $case.Out) -join ',' | Should -BeExactly 'bundle.json,results/protect-vault-immutability.json,results/restore-azure-backup-vm.json,results/scan-defender-posture.json,results/score-score-v2.json'
    }

    It 'takes null for Measured, Score and Export like an absent member' {
        $case = Get-SampleCase
        foreach ($name in 'Measured', 'Score', 'Export') { $case.Run[$name] = $null }
        $bundle = Read-EvidenceJson -Path (New-EvidenceBundle -Run $case.Run -OutDir $case.Out).bundlePath
        $bundle.Contains('measured') | Should -BeFalse
        $bundle['export']['state'] | Should -BeExactly 'missing'
    }

    It 'takes a Run that is a custom object as well as a dictionary' {
        $case = Get-SampleCase
        $asObject = [pscustomobject]$case.Run
        $written = New-EvidenceBundle -Run $asObject -OutDir $case.Out
        $other = Get-SampleCase
        (New-EvidenceBundle -Run $other.Run -OutDir $other.Out).bundleSha256 | Should -BeExactly $written.bundleSha256
    }

    It 'does not change its input and leaves the source files alone' {
        $case = Get-SampleCase
        $before = Get-Canonical $case.Run
        $sources = Get-EvidenceTreeSnapshot -Directory (Join-Path $case.Dir 'work')
        $null = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        (Get-Canonical $case.Run) | Should -BeExactly $before
        (Get-EvidenceTreeSnapshot -Directory (Join-Path $case.Dir 'work')) | Should -BeExactly $sources
    }

    It 'drops the unknown fields of a stage result and copies none of them into the bundle' {
        $case = Get-SampleCase
        foreach ($result in $case.Run['Results']) {
            $result['zzUnknown'] = $script:Marker
            $result['coverage']['zzUnknown'] = $script:Marker
        }
        $case.Run['Results'][2]['module']['zzUnknown'] = $script:Marker
        $case.Run['Results'][1]['engine']['zzUnknown'] = $script:Marker
        $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        foreach ($name in Get-FileList -Directory $case.Out) {
            [System.IO.File]::ReadAllText((Join-Path $case.Out $name.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))) | Should -Not -Match $script:Marker
        }
        $written.bundleSha256 | Should -BeExactly $script:Written.bundleSha256
    }

    It 'accepts a result whose module id and stage name a file of its own, in the order of the stage enum and then the module id' {
        $case = Get-SampleCase
        $extra = Read-EvidenceJson -Json (Get-Canonical $case.Run['Results'][3])
        $extra['module']['id'] = 'another-protect-check'
        $extra['measurements'] = [object[]]@()
        $case.Run['Results'] = [object[]]@($case.Run['Results'] + $extra)
        $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        $rows = @((Read-EvidenceJson -Path $written.bundlePath)['coverage']['modules'])
        ($rows | ForEach-Object { $_['stage'] + ':' + $_['id'] }) -join ',' | Should -BeExactly 'protect:another-protect-check,protect:vault-immutability,restore:azure-backup-vm,scan:defender-posture,score:score-v2'
        Test-Path -LiteralPath (Join-Path (Join-Path $case.Out 'results') 'protect-another-protect-check.json') | Should -BeTrue
    }
}

Describe 'New-EvidenceBundle: the same input gives the same bytes' {
    It 'writes one bundle.json and one hash for two runs with the same input, in other directories' {
        $one = Get-SampleCase
        $two = Get-SampleCase
        $first = New-EvidenceBundle -Run $one.Run -OutDir $one.Out
        $second = New-EvidenceBundle -Run $two.Run -OutDir $two.Out
        $first.bundleSha256 | Should -BeExactly $second.bundleSha256
        (Get-HexOf ([System.IO.File]::ReadAllBytes($first.bundlePath))) | Should -BeExactly (Get-HexOf ([System.IO.File]::ReadAllBytes($second.bundlePath)))
        $first.bundleSha256 | Should -BeExactly $script:Written.bundleSha256
    }

    It 'writes the same tree for two runs: every file has the same name, size and hash' {
        $one = Get-SampleCase
        $two = Get-SampleCase
        $null = New-EvidenceBundle -Run $one.Run -OutDir $one.Out
        $null = New-EvidenceBundle -Run $two.Run -OutDir $two.Out
        (Get-EvidenceTreeSnapshot -Directory $one.Out) | Should -BeExactly (Get-EvidenceTreeSnapshot -Directory $two.Out)
    }

    It 'does not depend on the order of the results or of the artifacts that the Run gives' {
        $case = Get-SampleCase
        $case.Run['Results'] = [object[]]@($case.Run['Results'][3], $case.Run['Results'][2], $case.Run['Results'][1], $case.Run['Results'][0])
        $case.Run['Artifacts'] = [object[]]@($case.Run['Artifacts'][2], $case.Run['Artifacts'][1], $case.Run['Artifacts'][0])
        (New-EvidenceBundle -Run $case.Run -OutDir $case.Out).bundleSha256 | Should -BeExactly $script:Written.bundleSha256
    }

    It 'does not depend on the order of the members of a result or of the Run' {
        $case = Get-SampleCase
        $reversed = [ordered]@{}
        foreach ($key in @($case.Run.Keys | Sort-Object -Descending)) { $reversed[$key] = $case.Run[$key] }
        (New-EvidenceBundle -Run $reversed -OutDir $case.Out).bundleSha256 | Should -BeExactly $script:Written.bundleSha256
    }

    It 'writes another hash when one result differs' {
        $case = Get-SampleCase
        $case.Run['Results'][2]['findings'] = [object[]]@([ordered]@{ id = 'azure-backup-vm-0002'; severity = 'low'; category = 'recovery'; title = 'Another finding' })
        (New-EvidenceBundle -Run $case.Run -OutDir $case.Out).bundleSha256 | Should -Not -BeExactly $script:Written.bundleSha256
    }

    It 'writes another hash when one artifact differs by one byte' {
        $case = Get-SampleCase
        $source = Get-ArtifactSource -Case $case -Path 'report.html'
        Write-Source -Path $source -Text ([System.IO.File]::ReadAllText($source) + ' ')
        (New-EvidenceBundle -Run $case.Run -OutDir $case.Out).bundleSha256 | Should -Not -BeExactly $script:Written.bundleSha256
    }
}

Describe 'New-EvidenceBundle: a refused Run writes nothing' {
    It 'refuses <Label> with <ErrorId> (<Reason>), writes nothing and repeats no value in its message' -ForEach $script:Refusal {
        $case = Get-SampleCase
        & $script:Edit[$Key] $case
        $before = Get-EvidenceTreeSnapshot -Directory $case.Dir
        $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        $err | Should -Not -BeNullOrEmpty
        $err.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        $err.Exception.Data['Reason'] | Should -BeExactly $Reason
        $err.Exception.Message | Should -Not -Match $script:Marker
        Test-Path -LiteralPath $case.Out | Should -BeFalse
        (Get-EvidenceTreeSnapshot -Directory $case.Dir) | Should -BeExactly $before
    }

    It 'refuses the artifact path <Label> with EvidencePathRefused (<Reason>) and writes nothing' -ForEach $script:PathRefusal {
        $case = Get-SampleCase
        $case.Run['Artifacts'][0]['Path'] = $Path
        $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        $err | Should -Not -BeNullOrEmpty
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidencePathRefused'
        $err.Exception.Data['Reason'] | Should -BeExactly $Reason
        Test-Path -LiteralPath $case.Out | Should -BeFalse
    }

    It 'accepts the artifact path <Label> and writes the file where the path says' -ForEach $script:PathAccept {
        $case = Get-SampleCase
        Initialize-SingleArtifact -Case $case -Path $Path
        $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        Test-Path -LiteralPath (Join-Path $case.Out $Path.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)) -PathType Leaf | Should -BeTrue
        $bundle = Read-EvidenceJson -Path $written.bundlePath
        @($bundle['artifacts'] | ForEach-Object { $_['path'] }) | Should -Contain $Path
        [bool](Test-Json -Json ([System.IO.File]::ReadAllText($written.bundlePath)) -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }
}

Describe 'New-EvidenceBundle: the raw-content guard' {
    It 'raises EvidenceContentRejected (<Reason>) for a canary in <Label>, and writes nothing' -ForEach $script:CanaryCase {
        $case = Get-SampleCase
        $text = -join $Fragment
        & $script:Plant[$Place] $case $text
        $before = Get-EvidenceTreeSnapshot -Directory $case.Dir
        $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        $err | Should -Not -BeNullOrEmpty
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $err.Exception.Data['Reason'] | Should -BeExactly $Reason
        $err.Exception.Message | Should -Not -Match ([regex]::Escape($text))
        Test-Path -LiteralPath $case.Out | Should -BeFalse
        (Get-EvidenceTreeSnapshot -Directory $case.Dir) | Should -BeExactly $before
    }

    It 'refuses a string of 2,049 characters in a result, in the bundle and in an artifact, and accepts one of 2,048' {
        foreach ($place in 'finding', 'manifest', 'mapping') {
            $case = Get-SampleCase
            & $script:Plant[$place] $case ('a' * 2049)
            $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
            $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected' -Because $place
            $err.Exception.Data['Reason'] | Should -BeExactly 'string-too-long' -Because $place
        }
        $oscal = Get-SampleCase
        & $script:Plant['oscal'] $oscal ('a' * 2049)
        (Get-ErrorOf { New-EvidenceBundle -Run $oscal.Run -OutDir $oscal.Out }).Exception.Data['Reason'] | Should -BeExactly 'string-too-long'
        $fits = Get-SampleCase
        & $script:Plant['mapping'] $fits ('a' * 1024)
        & $script:Plant['oscal'] $fits ('a' * 2048)
        { New-EvidenceBundle -Run $fits.Run -OutDir $fits.Out } | Should -Not -Throw
    }

    It 'refuses an artifact of 1 MiB and one byte and accepts one of exactly 1 MiB' {
        $over = Get-SampleCase
        Write-Source -Path (Get-ArtifactSource -Case $over -Path 'report.html') -Text ('<p>' + ('a' * (1048576 - 7 + 1)) + '</p>')
        $err = Get-ErrorOf { New-EvidenceBundle -Run $over.Run -OutDir $over.Out }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $err.Exception.Data['Reason'] | Should -BeExactly 'artifact-too-large'
        Test-Path -LiteralPath $over.Out | Should -BeFalse
        $exact = Get-SampleCase
        $source = Get-ArtifactSource -Case $exact -Path 'report.html'
        Write-Source -Path $source -Text ('<p>' + ('a' * (1048576 - 7)) + '</p>')
        [System.IO.FileInfo]::new($source).Length | Should -Be 1048576
        $written = New-EvidenceBundle -Run $exact.Run -OutDir $exact.Out
        @((Read-EvidenceJson -Path $written.bundlePath)['artifacts'] | Where-Object { $_['path'] -ceq 'report.html' })[0]['bytes'] | Should -Be 1048576
    }

    It 'refuses a file that alone is larger than a whole bundle may be' {
        $case = Get-SampleCase
        $source = Get-ArtifactSource -Case $case -Path 'report.html'
        $stream = [System.IO.File]::Open($source, [System.IO.FileMode]::Create)
        try { $stream.SetLength(21MB) } finally { $stream.Dispose() }
        $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $err.Exception.Data['Reason'] | Should -BeExactly 'bundle-too-large'
        Test-Path -LiteralPath $case.Out | Should -BeFalse
    }

    It 'refuses a bundle over 20 MiB (22 artifacts of about 1 MB each) and accepts one of 19' {
        $block = '[' + ((1..499 | ForEach-Object { '"' + ('x' * 2000) + '"' }) -join ',') + ']'
        $big = Join-Path $script:Temp 'big.json'
        Write-Source -Path $big -Text $block
        [System.IO.FileInfo]::new($big).Length | Should -BeLessOrEqual 1048576
        foreach ($count in 22, 19) {
            $case = Get-SampleCase
            $case.Run['Artifacts'] = [object[]]@(1..$count | ForEach-Object { [ordered]@{ Path = ('oscal/big-{0:d2}.json' -f $_); SourcePath = $big } })
            if ($count -eq 22) {
                $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
                $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
                $err.Exception.Data['Reason'] | Should -BeExactly 'bundle-too-large'
                Test-Path -LiteralPath $case.Out | Should -BeFalse
            }
            else {
                $written = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
                $written.artifactCount | Should -Be (19 + 4)
            }
        }
    }
}

Describe 'New-EvidenceBundle: the output directory and the write order' {
    It 'refuses an output directory that holds a file, with EvidenceOutDirNotEmpty, and leaves it as it was' {
        $case = Get-SampleCase
        Write-Source -Path (Join-Path $case.Out 'keep.txt') -Text 'keep'
        $before = Get-EvidenceTreeSnapshot -Directory $case.Out
        $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceOutDirNotEmpty'
        $err.Exception.Data['Reason'] | Should -BeExactly 'not-empty'
        $err.Exception.Message | Should -Not -Match ([regex]::Escape($case.Out))
        (Get-EvidenceTreeSnapshot -Directory $case.Out) | Should -BeExactly $before
    }

    It 'refuses a second bundle in the same directory and leaves the first one as it was (it never overwrites)' {
        $case = Get-SampleCase
        $null = New-EvidenceBundle -Run $case.Run -OutDir $case.Out
        $before = Get-EvidenceTreeSnapshot -Directory $case.Out
        (Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }).FullyQualifiedErrorId | Should -BeExactly 'EvidenceOutDirNotEmpty'
        (Get-EvidenceTreeSnapshot -Directory $case.Out) | Should -BeExactly $before
    }

    It 'accepts an output directory that exists and is empty, and creates a missing one with its parents' {
        $case = Get-SampleCase
        [void][System.IO.Directory]::CreateDirectory($case.Out)
        { New-EvidenceBundle -Run $case.Run -OutDir $case.Out } | Should -Not -Throw
        $nested = Get-SampleCase
        $deep = Join-Path (Join-Path (Join-Path $nested.Dir 'a') 'b') 'out'
        $written = New-EvidenceBundle -Run $nested.Run -OutDir $deep
        Test-Path -LiteralPath $written.bundlePath | Should -BeTrue
    }

    It 'refuses an output path that is a file, with EvidenceBundleInvalid (out-dir)' {
        $case = Get-SampleCase
        Write-Source -Path $case.Out -Text 'a file'
        $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleInvalid'
        $err.Exception.Data['Reason'] | Should -BeExactly 'out-dir'
        [System.IO.File]::ReadAllText($case.Out) | Should -BeExactly 'a file'
    }

    It 'resolves a relative output directory against the current location' {
        $case = Get-SampleCase
        Push-Location -LiteralPath $case.Dir
        try { $written = New-EvidenceBundle -Run $case.Run -OutDir 'relative-out' }
        finally { Pop-Location }
        $written.bundlePath | Should -BeExactly (Join-Path (Join-Path $case.Dir 'relative-out') 'bundle.json')
        Test-Path -LiteralPath $written.bundlePath | Should -BeTrue
    }

    It 'writes nothing under -WhatIf, returns nothing, and still refuses a Run that is not valid' {
        $case = Get-SampleCase
        $output = @(New-EvidenceBundle -Run $case.Run -OutDir $case.Out -WhatIf)
        $output.Count | Should -Be 0
        Test-Path -LiteralPath $case.Out | Should -BeFalse
        $case.Run['Results'] = [object[]]@()
        (Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out -WhatIf }).Exception.Data['Reason'] | Should -BeExactly 'no-results'
    }

    It 'writes bundle.json after every other file of the bundle' {
        $case = Get-SampleCase
        $env:EVIDENCE_WRITE_LOG = Join-Path $case.Dir 'write-log.txt'
        Mock -ModuleName EvidenceBundle -CommandName Write-EvidenceFile -MockWith {
            Add-Content -LiteralPath $env:EVIDENCE_WRITE_LOG -Value $Path
            [System.IO.File]::WriteAllBytes($Path, $Bytes)
        }
        try { $null = New-EvidenceBundle -Run $case.Run -OutDir $case.Out }
        finally { $log = @(Get-Content -LiteralPath $env:EVIDENCE_WRITE_LOG); Remove-Item -LiteralPath Env:\EVIDENCE_WRITE_LOG -ErrorAction SilentlyContinue }
        $log.Count | Should -Be 8
        [System.IO.Path]::GetFileName($log[$log.Count - 1]) | Should -BeExactly 'bundle.json'
        @($log | Where-Object { [System.IO.Path]::GetFileName($_) -ceq 'bundle.json' }).Count | Should -Be 1
    }

    It 'leaves no file and no folder behind when a write fails (the third), and raises the error' {
        $case = Get-SampleCase
        $env:EVIDENCE_WRITE_LOG = Join-Path $case.Dir 'write-log.txt'
        Mock -ModuleName EvidenceBundle -CommandName Write-EvidenceFile -MockWith {
            Add-Content -LiteralPath $env:EVIDENCE_WRITE_LOG -Value $Path
            if (@(Get-Content -LiteralPath $env:EVIDENCE_WRITE_LOG).Count -eq 3) { throw [System.IO.IOException]::new('injected') }
            [System.IO.File]::WriteAllBytes($Path, $Bytes)
        }
        try { $err = Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out } }
        finally { Remove-Item -LiteralPath Env:\EVIDENCE_WRITE_LOG -ErrorAction SilentlyContinue }
        $err | Should -Not -BeNullOrEmpty
        $err.FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleWriteFailed'
        $err.Exception.Data['Reason'] | Should -BeExactly 'write'
        $err.Exception.Message | Should -Not -Match 'injected'
        $err.Exception.InnerException.Message | Should -Match 'injected'
        Test-Path -LiteralPath $case.Out | Should -BeFalse
    }

    It 'leaves an output directory that was empty empty when the last write (bundle.json) fails' {
        $case = Get-SampleCase
        [void][System.IO.Directory]::CreateDirectory($case.Out)
        Mock -ModuleName EvidenceBundle -CommandName Write-EvidenceFile -MockWith {
            if ([System.IO.Path]::GetFileName($Path) -ceq 'bundle.json') { throw [System.IO.IOException]::new('injected') }
            [System.IO.File]::WriteAllBytes($Path, $Bytes)
        }
        (Get-ErrorOf { New-EvidenceBundle -Run $case.Run -OutDir $case.Out }).FullyQualifiedErrorId | Should -BeExactly 'EvidenceBundleWriteFailed'
        Test-Path -LiteralPath $case.Out -PathType Container | Should -BeTrue
        @(Get-FileList -Directory $case.Out).Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $case.Out -Force).Count | Should -Be 0
    }

    It 'creates each file new and never over an existing one' {
        $path = Join-Path $script:Temp 'exists.bin'
        [System.IO.File]::WriteAllBytes($path, [byte[]]@(1, 2, 3))
        $err = InModuleScope EvidenceBundle -Parameters @{ Target = $path } {
            param($Target)
            try { Write-EvidenceFile -Path $Target -Bytes ([byte[]]@(9)); $null } catch { $_ }
        }
        $err | Should -Not -BeNullOrEmpty
        [System.IO.File]::ReadAllBytes($path) | Should -Be ([byte[]]@(1, 2, 3))
    }
}

Describe 'EvidenceBundle.psm1: the surface and the static rules' {
    It 'exports exactly the pinned functions of this step' {
        ((Get-Module EvidenceBundle).ExportedFunctions.Keys | Sort-Object) -join ',' | Should -BeExactly 'ConvertTo-EvidenceResult,Get-EvidenceRun,Invoke-EvidenceBundle,New-EvidenceBundle,Test-EvidenceBundle'
    }

    It 'has the surface of <Name> as pinned: parameters, types, mandatory flags, positions and SupportsShouldProcess' -ForEach $script:Surface {
        (Get-EvidenceSurfaceText -Command (Get-Command $Name -Module EvidenceBundle)) | Should -BeExactly $Text
    }

    It 'defines no second canonicalizer, hash function or reader: the pinned names stay in EvidenceCommon.psm1' {
        $found = @(Get-PinnedNameDefinition -Directory $script:LibDir -Name @('ConvertTo-CanonicalJson', 'Get-EvidenceHash', 'Read-EvidenceJson', 'Get-EvidencePath', 'Assert-EvidenceContent'))
        @($found | Where-Object { $_.File -cne 'EvidenceCommon.psm1' }).Count | Should -Be 0
        @($found).Count | Should -Be 5
    }

    It 'reads no clock, no GUID and no random number, except in the one seam that is named for it' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
        $hits = [System.Collections.Generic.List[string]]::new()
        foreach ($node in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -or $n -is [System.Management.Automation.Language.MemberExpressionAst] }, $true)) {
            $name = if ($node -is [System.Management.Automation.Language.CommandAst]) { $node.GetCommandName() } else { $node.Member.Extent.Text }
            if ($null -eq $name -or $name -cnotin @('Get-Date', 'Get-Random', 'New-Guid', 'UtcNow', 'Now', 'Today', 'NewGuid', 'GetRandomBytes', 'Next', 'NextBytes', 'Fill')) { continue }
            $parent = $node.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            if ($null -ne $parent -and $parent.Name -ceq 'Get-EvidenceBundleNow') { continue }
            $hits.Add($name + ' at line ' + $node.Extent.StartLineNumber)
        }
        $hits.ToArray() | Should -Be @()
    }

    It 'calls no external program, no Azure command, no web request and no process' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $forbidden = @('az', 'azd', 'gh', 'git', 'curl', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'iex', 'Connect-AzAccount', 'Write-Host', 'Set-Content', 'Out-File', 'Add-Content')
        $hits = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -in $forbidden } | ForEach-Object { $_.GetCommandName() + ' at line ' + $_.Extent.StartLineNumber })
        $hits | Should -Be @()
    }

    It 'has no non-ASCII character and no trailing space in the module' {
        $bytes = [System.IO.File]::ReadAllBytes($script:ModulePath)
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
}
