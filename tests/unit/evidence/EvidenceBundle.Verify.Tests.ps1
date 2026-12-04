#Requires -Version 7.4
#Requires -Modules Pester

# Test-EvidenceBundle, the verifier of the evidence bundle. It only reads. Integrity: bundle.json is read back, checked against evidence-bundle.schema.json and
# against its own canonical bytes, and every listed artifact must exist with the size and the SHA-256 that bundle.json lists; a file of the bundle directory that is not listed (outside seal/) is a failure too.
# Signature and Anchor come from the two verifier hooks, found by name (Test-ReportSignature and Test-LedgerAnchor); this file tests the late binding and the
# none and verifier-missing rules with stubs, so ReportSigner.psm1 and LedgerAnchor.psm1 can supply the real verifiers without editing the module.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    # Every file of the sample bundle: one flipped byte in it must make the integrity invalid and name it.
    $script:BundleFile = @(
        @{ Name = 'bundle.json' }
        @{ Name = 'cloudevents.ndjson' }
        @{ Name = 'oscal/assessment-results.json' }
        @{ Name = 'report.html' }
        @{ Name = 'results/protect-vault-immutability.json' }
        @{ Name = 'results/restore-azure-backup-vm.json' }
        @{ Name = 'results/scan-defender-posture.json' }
        @{ Name = 'results/score-score-v2.json' }
    )
    # A change of the bytes of bundle.json that the verifier must find: the reason word of the detail (the change is in BeforeAll under the same key).
    $script:ManifestTamper = @(
        @{ Key = 'first-byte'; Label = 'the first byte is another character'; Reason = 'json-invalid' }
        @{ Key = 'truncated'; Label = 'the file is cut in half'; Reason = 'json-invalid' }
        @{ Key = 'trailing-newline'; Label = 'a newline is added at the end'; Reason = 'not-canonical' }
        @{ Key = 'pretty'; Label = 'the same data is written with spaces and lines'; Reason = 'not-canonical' }
        @{ Key = 'key-order'; Label = 'the same data is written with the keys in another order'; Reason = 'not-canonical' }
        @{ Key = 'byte-order-mark'; Label = 'a byte order mark is put in front'; Reason = 'json-invalid' }
        @{ Key = 'extra-member'; Label = 'a member that the schema does not know is added'; Reason = 'schema' }
        @{ Key = 'seal-member'; Label = 'a seal member is added'; Reason = 'schema' }
        @{ Key = 'signature-member'; Label = 'a signature member is added'; Reason = 'schema' }
        @{ Key = 'uppercase-hash'; Label = 'a hash is written in upper case'; Reason = 'schema' }
        @{ Key = 'path-dotdot'; Label = 'an artifact path has a dot dot segment'; Reason = 'schema' }
        @{ Key = 'empty-file'; Label = 'the file is empty'; Reason = 'json-invalid' }
        @{ Key = 'array'; Label = 'the file holds an array'; Reason = 'schema' }
        @{ Key = 'unsorted'; Label = 'the artifacts are not in ordinal order'; Reason = 'artifact-order' }
        @{ Key = 'duplicate'; Label = 'an artifact is listed twice'; Reason = 'artifact-order' }
        @{ Key = 'size'; Label = 'an artifact size is not the size of the file'; Reason = 'size-mismatch' }
        @{ Key = 'hash'; Label = 'an artifact hash is not the hash of the file'; Reason = 'hash-mismatch' }
        @{ Key = 'bundle-listed'; Label = 'bundle.json lists itself'; Reason = 'schema' }
    )
    # The states that a hook may return for each seal, and what Valid does with them (Valid without and with the flag that asks for that seal).
    $script:SignatureState = @(
        @{ State = 'valid'; Valid = $true; ValidRequired = $true }
        @{ State = 'valid-unpinned'; Valid = $true; ValidRequired = $true }
        @{ State = 'external-unverified'; Valid = $true; ValidRequired = $false }
        @{ State = 'invalid'; Valid = $false; ValidRequired = $false }
    )
    $script:AnchorState = @(
        @{ State = 'valid'; Valid = $true; ValidRequired = $true }
        @{ State = 'valid-unpinned'; Valid = $true; ValidRequired = $true }
        @{ State = 'failed'; Valid = $true; ValidRequired = $false }
        @{ State = 'invalid'; Valid = $false; ValidRequired = $false }
    )
    # What a hook may return that is no verdict: the verifier is then reported as failed and never as a pass.
    $script:BadAnswer = @(
        @{ Label = 'null'; Key = 'null' }
        @{ Label = 'a string'; Key = 'string' }
        @{ Label = 'a state that is not one of the five'; Key = 'unknown-state' }
        @{ Label = 'the state none for a sidecar that is there'; Key = 'none' }
        @{ Label = 'a state that is no string'; Key = 'number' }
        @{ Label = 'an object without a state'; Key = 'no-state' }
        @{ Label = 'an exception'; Key = 'throw' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:SamplePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json'
    $script:TestDirectory = $PSScriptRoot
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1')
    Import-Module (Join-Path $script:LibDir 'EvidenceBundle.psm1')
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('evidence-verify-' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($script:Temp)
    $script:Marker = 'zz-marker-7f3a'
    # The stubs record what they were asked in a file whose path is in an environment variable (a stub is a global function and cannot see the variables of the test).
    $script:HookLog = Join-Path $script:Temp 'hook-log.txt'
    $env:EVIDENCE_HOOK_LOG = $script:HookLog

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function Get-LocalPath {
        param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Relative)
        [System.IO.Path]::Combine($Directory, $Relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
    }

    function Write-ByteFile {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllBytes($Path, $Bytes)
    }

    function Write-Text {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        Write-ByteFile -Path $Path -Bytes $script:Utf8.GetBytes($Text)
    }

    # The sample bundle, written once; every test works on a copy of it.
    $base = Join-Path $script:Temp 'base'
    [void][System.IO.Directory]::CreateDirectory($base)
    $baseRun = Initialize-EvidenceRunSample -Directory $base -SamplePath $script:SamplePath
    $script:BaseOut = Join-Path $base 'out'
    $script:Written = New-EvidenceBundle -Run $baseRun -OutDir $script:BaseOut

    function Copy-Bundle {
        $target = Join-Path $script:Temp ([guid]::NewGuid().ToString('N').Substring(0, 8))
        Copy-Item -LiteralPath $script:BaseOut -Destination $target -Recurse
        $target
    }

    function Get-BundleObject {
        param([Parameter(Mandatory)][string]$Directory)
        Read-EvidenceJson -Path (Get-LocalPath -Directory $Directory -Relative 'bundle.json')
    }

    # Writes bundle.json again from an object, as canonical bytes (so the manifest stays canonical and only the edit differs).
    function Write-Bundle {
        param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][object]$Bundle)
        Write-ByteFile -Path (Get-LocalPath -Directory $Directory -Relative 'bundle.json') -Bytes (ConvertTo-CanonicalJson -InputObject $Bundle -AsBytes)
    }

    $script:Tamper = @{
        'first-byte'       = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; $b = [System.IO.File]::ReadAllBytes($f); $b[0] = 0x5B; Write-ByteFile -Path $f -Bytes $b }
        'truncated'        = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; $b = [System.IO.File]::ReadAllBytes($f); Write-ByteFile -Path $f -Bytes ([byte[]]$b[0..([int]($b.Length / 2))]) }
        'trailing-newline' = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; Write-ByteFile -Path $f -Bytes ([byte[]]([System.IO.File]::ReadAllBytes($f) + [byte]10)) }
        'pretty'           = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Text ((Get-BundleObject -Directory $d) | ConvertTo-Json -Depth 20) }
        'key-order'        = { param($d) $o = Get-BundleObject -Directory $d; $r = [ordered]@{}; foreach ($k in @($o.Keys | Sort-Object -Descending)) { $r[$k] = $o[$k] }; Write-Text -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Text ($r | ConvertTo-Json -Depth 20 -Compress) }
        'byte-order-mark'  = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; Write-ByteFile -Path $f -Bytes ([byte[]]@(0xEF, 0xBB, 0xBF) + [System.IO.File]::ReadAllBytes($f)) }
        'extra-member'     = { param($d) $o = Get-BundleObject -Directory $d; $o['zz-marker-7f3a'] = 1; Write-Bundle -Directory $d -Bundle $o }
        'seal-member'      = { param($d) $o = Get-BundleObject -Directory $d; $o['seal'] = [ordered]@{ path = 'seal/signature.json' }; Write-Bundle -Directory $d -Bundle $o }
        'signature-member' = { param($d) $o = Get-BundleObject -Directory $d; $o['signature'] = 'zz-marker-7f3a'; Write-Bundle -Directory $d -Bundle $o }
        'uppercase-hash'   = { param($d) $o = Get-BundleObject -Directory $d; $o['artifacts'][0]['sha256'] = ([string]$o['artifacts'][0]['sha256']).ToUpperInvariant(); Write-Bundle -Directory $d -Bundle $o }
        'path-dotdot'      = { param($d) $o = Get-BundleObject -Directory $d; $o['artifacts'][0]['path'] = 'results/../report.html'; Write-Bundle -Directory $d -Bundle $o }
        'empty-file'       = { param($d) Write-ByteFile -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Bytes ([byte[]]@()) }
        'array'            = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Text '[]' }
        'unsorted'         = { param($d) $o = Get-BundleObject -Directory $d; $a = $o['artifacts']; $o['artifacts'] = [object[]]@($a[1], $a[0]) + @($a | Select-Object -Skip 2); Write-Bundle -Directory $d -Bundle $o }
        'duplicate'        = { param($d) $o = Get-BundleObject -Directory $d; $a = $o['artifacts']; $o['artifacts'] = [object[]]@($a[0], $a[0]) + @($a | Select-Object -Skip 1); Write-Bundle -Directory $d -Bundle $o }
        'size'             = { param($d) $o = Get-BundleObject -Directory $d; $o['artifacts'][0]['bytes'] = [long]$o['artifacts'][0]['bytes'] + 1; Write-Bundle -Directory $d -Bundle $o }
        'hash'             = { param($d) $o = Get-BundleObject -Directory $d; $o['artifacts'][0]['sha256'] = ('0' * 64); Write-Bundle -Directory $d -Bundle $o }
        'bundle-listed'    = { param($d) $o = Get-BundleObject -Directory $d; $o['artifacts'] = [object[]]@([ordered]@{ path = 'bundle.json'; sha256 = ('0' * 64); bytes = 1 }) + @($o['artifacts']); Write-Bundle -Directory $d -Bundle $o }
    }

    # The stubs of the two hooks: global functions (a command that is already loaded).
    function Register-Stub {
        param([Parameter(Mandatory)][ValidateSet('signature', 'anchor')][string]$Kind, [Parameter(Mandatory)][scriptblock]$Body)
        $name = if ($Kind -ceq 'signature') { 'Test-ReportSignature' } else { 'Test-LedgerAnchor' }
        Set-Item -Path ('Function:\global:' + $name) -Value $Body
    }

    function Unregister-Stub {
        foreach ($name in 'Test-ReportSignature', 'Test-LedgerAnchor') {
            if (Test-Path -LiteralPath ('Function:\' + $name)) { Remove-Item -LiteralPath ('Function:\' + $name) -Force }
        }
        # A hook that the module imported from a folder stays in the scope of the module when its module is removed: take it out of there too.
        InModuleScope EvidenceBundle {
            foreach ($name in 'Test-ReportSignature', 'Test-LedgerAnchor') {
                if (Test-Path -LiteralPath ('Function:\' + $name)) { Remove-Item -LiteralPath ('Function:\' + $name) -Force }
            }
        }
        # Only what this file loaded after its own setup goes: the hook modules that a test made the verifier import, from the lib folder or from a folder under the temp folder. A module that was loaded before the file is not this file's to remove.
        Remove-ModuleLoadedSince -Before $script:ModulesAfterSetup -RepoRoot $script:RepoRoot
        Remove-ModuleLoadedSince -Before $script:ModulesAfterSetup -RepoRoot $script:Temp
        if (Test-Path -LiteralPath $script:HookLog) { Remove-Item -LiteralPath $script:HookLog -Force }
    }

    function Get-HookCall {
        if (-not (Test-Path -LiteralPath $script:HookLog)) { return @() }
        @(Get-Content -LiteralPath $script:HookLog | ForEach-Object {
                $part = $_ -split '\|'
                [pscustomobject]@{ Name = $part[0]; BundleDir = $part[1]; Pinned = ($part[2] -ceq 'True'); PinnedValue = $part[3] }
            })
    }

    function Get-StateStub {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$State)
        $name = if ($Kind -ceq 'signature') { 'Test-ReportSignature' } else { 'Test-LedgerAnchor' }
        $parameter = if ($Kind -ceq 'signature') { 'PinnedThumbprint' } else { 'ServiceCertificatePem' }
        $detail = if ($Kind -ceq 'signature') { 'stub detail of the signature' } else { 'stub detail of the anchor' }
        [scriptblock]::Create('[CmdletBinding()] param([Parameter(Mandatory)][string]$BundleDir, [string]$' + $parameter + ') Add-Content -LiteralPath $env:EVIDENCE_HOOK_LOG -Value ((@(''' + $name + ''', $BundleDir, $PSBoundParameters.ContainsKey(''' + $parameter + '''), $' + $parameter + ')) -join ''|''); [pscustomobject]@{ State = ''' + $State + '''; Detail = ''' + $detail + ''' }')
    }

    function Add-Sidecar {
        param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][ValidateSet('signature', 'anchor')][string]$Kind)
        $relative = if ($Kind -ceq 'signature') { 'seal/signature.json' } else { 'seal/ledger.json' }
        Write-Text -Path (Get-LocalPath -Directory $Directory -Relative $relative) -Text '{}'
    }

    function Get-BadAnswerStub {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Key)
        $body = switch ($Key) {
            'null' { '$null' }
            'string' { '''text''' }
            'unknown-state' { '[pscustomobject]@{ State = ''maybe''; Detail = ''x'' }' }
            'none' { '[pscustomobject]@{ State = ''none''; Detail = ''x'' }' }
            'number' { '[pscustomobject]@{ State = 5; Detail = ''x'' }' }
            'no-state' { '[pscustomobject]@{ Detail = ''x'' }' }
            'throw' { 'throw ''zz-marker-7f3a: the verifier failed''' }
        }
        $parameter = if ($Kind -ceq 'signature') { '[string]$PinnedThumbprint' } else { '[string]$ServiceCertificatePem' }
        [scriptblock]::Create('[CmdletBinding()] param([Parameter(Mandatory)][string]$BundleDir, ' + $parameter + ') ' + $body)
    }

    function Set-HookDirectory {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It points a variable of the module under test at a test folder.')]
        param([Parameter(Mandatory)][string]$Directory)
        InModuleScope EvidenceBundle -Parameters @{ Directory = $Directory } { param($Directory) $script:HookDirectory = $Directory }
    }

    # The modules that are loaded once the file has its own: what a hook test loads after this point is the file's to remove.
    $script:ModulesAfterSetup = @(Get-Module -All | ForEach-Object { $_.Name })
}

AfterAll {
    Unregister-Stub
    Remove-Item -LiteralPath Env:\EVIDENCE_HOOK_LOG -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $script:Temp) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-EvidenceBundle: a bundle that New-EvidenceBundle wrote' {
    BeforeEach { Unregister-Stub }

    It 'is valid, with no signature and no anchor, and names the state of the export' {
        $result = Test-EvidenceBundle -Path $script:BaseOut
        $result.Valid | Should -BeTrue
        $result.Integrity.State | Should -BeExactly 'valid'
        $result.Signature.State | Should -BeExactly 'none'
        $result.Anchor.State | Should -BeExactly 'none'
        $result.Export | Should -BeExactly 'verified'
    }

    It 'returns exactly Valid, Integrity, Signature, Anchor and Export, each seal with State and Detail as strings' {
        $result = Test-EvidenceBundle -Path $script:BaseOut
        (@($result.PSObject.Properties.Name) -join ',') | Should -BeExactly 'Valid,Integrity,Signature,Anchor,Export'
        $result.Valid | Should -BeOfType ([bool])
        foreach ($seal in 'Integrity', 'Signature', 'Anchor') {
            (@($result.$seal.PSObject.Properties.Name) -join ',') | Should -BeExactly 'State,Detail'
            $result.$seal.State | Should -BeOfType ([string])
            $result.$seal.Detail | Should -BeOfType ([string])
        }
        $result.Export | Should -BeOfType ([string])
    }

    It 'takes the bundle directory and the path of bundle.json alike, and a relative path' {
        $viaFile = Test-EvidenceBundle -Path (Join-Path $script:BaseOut 'bundle.json')
        $viaFile.Valid | Should -BeTrue
        Push-Location -LiteralPath (Split-Path -Parent $script:BaseOut)
        try { (Test-EvidenceBundle -Path 'out').Valid | Should -BeTrue }
        finally { Pop-Location }
    }

    It 'only reads: nothing is created, changed or removed' {
        $before = Get-EvidenceTreeSnapshot -Directory $script:BaseOut
        $null = Test-EvidenceBundle -Path $script:BaseOut
        (Get-EvidenceTreeSnapshot -Directory $script:BaseOut) | Should -BeExactly $before
    }

    It 'verifies a bundle that has no measured, no score, no export and no artifact, and reads the export as missing' {
        $case = Join-Path $script:Temp ('bare-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][System.IO.Directory]::CreateDirectory($case)
        $run = Initialize-EvidenceRunSample -Directory $case -SamplePath $script:SamplePath
        foreach ($name in 'Measured', 'Score', 'Export', 'Mappings', 'Artifacts') { $run.Remove($name) }
        $out = Join-Path $case 'out'
        $null = New-EvidenceBundle -Run $run -OutDir $out
        $result = Test-EvidenceBundle -Path $out
        $result.Valid | Should -BeTrue
        $result.Export | Should -BeExactly 'missing'
    }

    It 'accepts the files of the seal folder without looking at them (the two hooks do) and an empty folder' {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Write-Text -Path (Get-LocalPath -Directory $copy -Relative 'seal/attestation.json') -Text '{}'
        [void][System.IO.Directory]::CreateDirectory((Get-LocalPath -Directory $copy -Relative 'results/empty-folder'))
        (Test-EvidenceBundle -Path $copy).Integrity.State | Should -BeExactly 'valid'
    }
}

Describe 'Test-EvidenceBundle: a change of one byte' {
    BeforeEach { Unregister-Stub }

    It 'makes the integrity invalid and names the file when one byte of <Name> is flipped' -ForEach $script:BundleFile {
        $copy = Copy-Bundle
        $file = Get-LocalPath -Directory $copy -Relative $Name
        $bytes = [System.IO.File]::ReadAllBytes($file)
        $index = [int]($bytes.Length / 2)
        $bytes[$index] = $bytes[$index] -bxor 0x01
        [System.IO.File]::WriteAllBytes($file, $bytes)
        $result = Test-EvidenceBundle -Path $copy
        $result.Valid | Should -BeFalse
        $result.Integrity.State | Should -BeExactly 'invalid'
        $result.Integrity.Detail | Should -Match ('\A' + [regex]::Escape($Name) + ': ')
    }

    It 'makes the integrity invalid when one byte of an artifact is flipped, and says hash-mismatch with its path, but no hash' -ForEach @(@{ Name = 'report.html' }, @{ Name = 'results/restore-azure-backup-vm.json' }) {
        $copy = Copy-Bundle
        $file = Get-LocalPath -Directory $copy -Relative $Name
        $bytes = [System.IO.File]::ReadAllBytes($file)
        $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0x20
        [System.IO.File]::WriteAllBytes($file, $bytes)
        $result = Test-EvidenceBundle -Path $copy
        $result.Integrity.State | Should -BeExactly 'invalid'
        $result.Integrity.Detail | Should -BeExactly ($Name + ': hash-mismatch')
        $result.Integrity.Detail | Should -Not -Match '[0-9a-f]{32}'
    }

    It 'finds <Label> in bundle.json (<Reason>)' -ForEach $script:ManifestTamper {
        $copy = Copy-Bundle
        & $script:Tamper[$Key] $copy
        $result = Test-EvidenceBundle -Path $copy
        $result.Valid | Should -BeFalse
        $result.Integrity.State | Should -BeExactly 'invalid'
        $result.Integrity.Detail | Should -Match (': ' + [regex]::Escape($Reason) + '\z')
        $result.Integrity.Detail | Should -Not -Match $script:Marker
    }

    It 'finds an artifact that is listed and not in the folder, and names it' {
        $copy = Copy-Bundle
        Remove-Item -LiteralPath (Get-LocalPath -Directory $copy -Relative 'results/scan-defender-posture.json') -Force
        $result = Test-EvidenceBundle -Path $copy
        $result.Valid | Should -BeFalse
        $result.Integrity.Detail | Should -BeExactly 'results/scan-defender-posture.json: missing'
    }

    It 'finds a file of the bundle directory that bundle.json does not list: <Name>' -ForEach @(
        @{ Name = 'extra.txt' }
        @{ Name = 'results/extra.json' }
        @{ Name = 'oscal/other.json' }
        @{ Name = 'evidence/work/spans.json' }
    ) {
        $copy = Copy-Bundle
        Write-Text -Path (Get-LocalPath -Directory $copy -Relative $Name) -Text '{}'
        $result = Test-EvidenceBundle -Path $copy
        $result.Valid | Should -BeFalse
        $result.Integrity.Detail | Should -BeExactly ($Name + ': unlisted')
    }

    It 'does not repeat the name of an unlisted file that is no plain path' {
        $copy = Copy-Bundle
        Write-Text -Path (Get-LocalPath -Directory $copy -Relative ('a file ' + $script:Marker + '.txt')) -Text 'x'
        $result = Test-EvidenceBundle -Path $copy
        $result.Integrity.State | Should -BeExactly 'invalid'
        $result.Integrity.Detail | Should -Not -Match $script:Marker
        $result.Integrity.Detail | Should -Match 'unlisted\z'
    }

    It 'reports bundle.json as missing for a folder without it, for a path that is not there and for a file with another name' {
        $copy = Copy-Bundle
        Remove-Item -LiteralPath (Get-LocalPath -Directory $copy -Relative 'bundle.json') -Force
        (Test-EvidenceBundle -Path $copy).Integrity.Detail | Should -BeExactly 'bundle.json: missing'
        (Test-EvidenceBundle -Path (Join-Path $script:Temp 'nothing-here')).Integrity.Detail | Should -BeExactly 'bundle.json: missing'
        $other = Join-Path $script:Temp 'other.json'
        Write-Text -Path $other -Text '{}'
        $result = Test-EvidenceBundle -Path $other
        $result.Valid | Should -BeFalse
        $result.Integrity.Detail | Should -BeExactly 'bundle.json: not-a-bundle'
        $result.Export | Should -BeExactly 'unknown'
    }

    It 'reads the export as unknown when bundle.json cannot be read' {
        $copy = Copy-Bundle
        & $script:Tamper['first-byte'] $copy
        (Test-EvidenceBundle -Path $copy).Export | Should -BeExactly 'unknown'
    }

    It 'never throws for a bundle that is not valid: it says so' {
        $copy = Copy-Bundle
        & $script:Tamper['array'] $copy
        { Test-EvidenceBundle -Path $copy } | Should -Not -Throw
    }
}

Describe 'Test-EvidenceBundle: the two verifier hooks' {
    BeforeEach { Unregister-Stub }
    AfterEach { Unregister-Stub }

    It 'gives none for both seals when there is no sidecar, and never calls a hook' {
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'valid')
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State 'valid')
        $result = Test-EvidenceBundle -Path $script:BaseOut
        $result.Signature.State | Should -BeExactly 'none'
        $result.Anchor.State | Should -BeExactly 'none'
        @(Get-HookCall).Count | Should -Be 0
    }

    It 'gives invalid with the detail verifier-missing for a sidecar that no verifier checks, never a pass' {
        $hookDirectory = Join-Path $script:Temp ('hooks-empty-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][System.IO.Directory]::CreateDirectory($hookDirectory)
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Add-Sidecar -Directory $copy -Kind anchor
        Set-HookDirectory -Directory $hookDirectory
        try {
            $result = Test-EvidenceBundle -Path $copy
            $result.Signature.State | Should -BeExactly 'invalid'
            $result.Signature.Detail | Should -BeExactly 'verifier-missing'
            $result.Anchor.State | Should -BeExactly 'invalid'
            $result.Anchor.Detail | Should -BeExactly 'verifier-missing'
            $result.Valid | Should -BeFalse
            (Test-EvidenceBundle -Path $copy -RequireSigned -RequireAnchored).Valid | Should -BeFalse
        }
        finally { Set-HookDirectory -Directory $script:LibDir }
    }

    It 'passes the State and the Detail of the signature hook through: <State>' -ForEach $script:SignatureState {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State $State)
        $result = Test-EvidenceBundle -Path $copy
        $result.Signature.State | Should -BeExactly $State
        $result.Signature.Detail | Should -BeExactly 'stub detail of the signature'
        $result.Anchor.State | Should -BeExactly 'none'
        $result.Valid | Should -Be $Valid
        (Test-EvidenceBundle -Path $copy -RequireSigned).Valid | Should -Be $ValidRequired
    }

    It 'passes the State and the Detail of the anchor hook through: <State>' -ForEach $script:AnchorState {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State $State)
        $result = Test-EvidenceBundle -Path $copy
        $result.Anchor.State | Should -BeExactly $State
        $result.Anchor.Detail | Should -BeExactly 'stub detail of the anchor'
        $result.Signature.State | Should -BeExactly 'none'
        $result.Valid | Should -Be $Valid
        (Test-EvidenceBundle -Path $copy -RequireAnchored).Valid | Should -Be $ValidRequired
    }

    It 'needs a seal that is there when -RequireSigned or -RequireAnchored is given: none is not enough' {
        $result = Test-EvidenceBundle -Path $script:BaseOut -RequireSigned
        $result.Valid | Should -BeFalse
        $result.Signature.State | Should -BeExactly 'none'
        (Test-EvidenceBundle -Path $script:BaseOut -RequireAnchored).Valid | Should -BeFalse
        (Test-EvidenceBundle -Path $script:BaseOut -RequireSigned -RequireAnchored).Valid | Should -BeFalse
        (Test-EvidenceBundle -Path $script:BaseOut).Valid | Should -BeTrue
    }

    It 'is valid with both flags when both hooks say valid or valid-unpinned' {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'valid')
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State 'valid-unpinned')
        (Test-EvidenceBundle -Path $copy -RequireSigned -RequireAnchored).Valid | Should -BeTrue
    }

    It 'is not valid when the integrity is not, whatever the seals say' {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'valid')
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State 'valid')
        Add-Content -LiteralPath (Get-LocalPath -Directory $copy -Relative 'report.html') -Value ' ' -NoNewline
        $result = Test-EvidenceBundle -Path $copy -RequireSigned -RequireAnchored
        $result.Valid | Should -BeFalse
        $result.Integrity.State | Should -BeExactly 'invalid'
        $result.Signature.State | Should -BeExactly 'valid'
    }

    It 'gives the hook the bundle directory, also when -Path is bundle.json, and the pin only when it was given' {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'valid')
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State 'valid')
        $null = Test-EvidenceBundle -Path (Join-Path $copy 'bundle.json')
        $calls = @(Get-HookCall)
        $calls.Count | Should -Be 2
        foreach ($call in $calls) {
            $call.BundleDir | Should -BeExactly (Resolve-Path -LiteralPath $copy).Path
            $call.Pinned | Should -BeFalse
        }
        Remove-Item -LiteralPath $script:HookLog -Force
        $null = Test-EvidenceBundle -Path $copy -PinnedKeyThumbprint 'ab12' -LedgerServiceCertificatePem 'pem-text'
        $signature = @(Get-HookCall | Where-Object { $_.Name -ceq 'Test-ReportSignature' })[0]
        $anchor = @(Get-HookCall | Where-Object { $_.Name -ceq 'Test-LedgerAnchor' })[0]
        $signature.Pinned | Should -BeTrue
        $signature.PinnedValue | Should -BeExactly 'ab12'
        $anchor.Pinned | Should -BeTrue
        $anchor.PinnedValue | Should -BeExactly 'pem-text'
    }

    It 'calls only the hook of the sidecar that is there' {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'valid')
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State 'valid')
        $null = Test-EvidenceBundle -Path $copy
        @(Get-HookCall | ForEach-Object { $_.Name }) -join ',' | Should -BeExactly 'Test-LedgerAnchor'
    }

    It 'reports the signature as invalid with the detail verifier-failed when the hook answers <Label>, and the message of an exception is not repeated' -ForEach $script:BadAnswer {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Register-Stub -Kind signature -Body (Get-BadAnswerStub -Kind signature -Key $Key)
        $result = Test-EvidenceBundle -Path $copy
        $result.Signature.State | Should -BeExactly 'invalid'
        $result.Signature.Detail | Should -BeExactly 'verifier-failed'
        $result.Valid | Should -BeFalse
    }

    It 'reports the anchor as invalid with the detail verifier-failed when the hook answers <Label>' -ForEach $script:BadAnswer {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind anchor -Body (Get-BadAnswerStub -Kind anchor -Key $Key)
        $result = Test-EvidenceBundle -Path $copy
        $result.Anchor.State | Should -BeExactly 'invalid'
        $result.Anchor.Detail | Should -BeExactly 'verifier-failed'
    }

    It 'does not accept for the signature a state that belongs to the anchor, and the other way round' {
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Add-Sidecar -Directory $copy -Kind anchor
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'failed')
        Register-Stub -Kind anchor -Body (Get-StateStub -Kind anchor -State 'external-unverified')
        $result = Test-EvidenceBundle -Path $copy
        $result.Signature.Detail | Should -BeExactly 'verifier-failed'
        $result.Anchor.Detail | Should -BeExactly 'verifier-failed'
    }

    It 'uses a verifier that is already loaded and does not import the module of the same name from its own folder' {
        $directory = Join-Path $script:Temp ('hooks-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Write-Text -Path (Join-Path $directory 'ReportSigner.psm1') -Text 'function Test-ReportSignature { [CmdletBinding()] param([Parameter(Mandatory)][string]$BundleDir) [pscustomobject]@{ State = ''invalid''; Detail = ''from the module'' } }; Export-ModuleMember -Function Test-ReportSignature'
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Register-Stub -Kind signature -Body (Get-StateStub -Kind signature -State 'valid')
        Set-HookDirectory -Directory $directory
        try { (Test-EvidenceBundle -Path $copy).Signature.Detail | Should -BeExactly 'stub detail of the signature' }
        finally { Set-HookDirectory -Directory $script:LibDir }
    }

    It 'imports the module of the hook from its own folder when no such command is loaded and the file exists, and passes its answer through' {
        $directory = Join-Path $script:Temp ('hooks-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Write-Text -Path (Join-Path $directory 'ReportSigner.psm1') -Text 'function Test-ReportSignature { [CmdletBinding()] param([Parameter(Mandatory)][string]$BundleDir, [string]$PinnedThumbprint) [pscustomobject]@{ State = ''valid-unpinned''; Detail = ''from the module'' } }; Export-ModuleMember -Function Test-ReportSignature'
        Write-Text -Path (Join-Path $directory 'LedgerAnchor.psm1') -Text 'function Test-LedgerAnchor { [CmdletBinding()] param([Parameter(Mandatory)][string]$BundleDir, [string]$ServiceCertificatePem) [pscustomobject]@{ State = ''failed''; Detail = ''pending'' } }; Export-ModuleMember -Function Test-LedgerAnchor'
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Add-Sidecar -Directory $copy -Kind anchor
        Set-HookDirectory -Directory $directory
        try {
            $result = Test-EvidenceBundle -Path $copy
            $result.Signature.State | Should -BeExactly 'valid-unpinned'
            $result.Signature.Detail | Should -BeExactly 'from the module'
            $result.Anchor.State | Should -BeExactly 'failed'
            $result.Anchor.Detail | Should -BeExactly 'pending'
        }
        finally {
            Set-HookDirectory -Directory $script:LibDir
            Unregister-Stub
        }
    }

    It 'leaves a sidecar with no verifier and no module file as verifier-missing, even when the folder has other files' {
        $directory = Join-Path $script:Temp ('hooks-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Write-Text -Path (Join-Path $directory 'Other.psm1') -Text 'function Get-Other { 1 }'
        $copy = Copy-Bundle
        Add-Sidecar -Directory $copy -Kind signature
        Set-HookDirectory -Directory $directory
        try { (Test-EvidenceBundle -Path $copy).Signature.Detail | Should -BeExactly 'verifier-missing' }
        finally { Set-HookDirectory -Directory $script:LibDir }
    }
}

Describe 'Test-EvidenceBundle: the surface' {
    It 'has the pinned surface: -Path is mandatory, the pins and the two flags are optional, nothing is positional, no SupportsShouldProcess' {
        (Get-EvidenceSurfaceText -Command (Get-Command Test-EvidenceBundle -Module EvidenceBundle)) | Should -BeExactly (@(
                'name=Test-EvidenceBundle'
                'shouldProcess=False'
                'set=__AllParameterSets default=False'
                '  LedgerServiceCertificatePem:System.String:mandatory=False:position=-:pipeline=False'
                '  Path:System.String:mandatory=True:position=-:pipeline=False'
                '  PinnedKeyThumbprint:System.String:mandatory=False:position=-:pipeline=False'
                '  RequireAnchored:System.Management.Automation.SwitchParameter:mandatory=False:position=-:pipeline=False'
                '  RequireSigned:System.Management.Automation.SwitchParameter:mandatory=False:position=-:pipeline=False'
            ) -join "`n")
    }
}
