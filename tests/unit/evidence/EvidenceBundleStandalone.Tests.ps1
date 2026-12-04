#Requires -Version 7.4
#Requires -Modules Pester

# The stand-alone evidence verifier src/scripts/dr-pipeline/Test-EvidenceBundleStandalone.ps1.
#
# What this file proves, and how:
#  - the script is one file that loads no module, runs no other script and makes no network, process or host call (a static guard over its syntax tree: Linux and Windows alike);
#  - it runs in a CHILD pwsh -NoProfile whose module path is an empty folder, so the Forge modules are not there, over the bundle of the fixture drill (the real runner with the doubles of
#    EvidencePack.Doubles.ps1: a bundle that is signed with an in-memory key and anchored with an in-memory ledger), and over every tamper case of EvidenceBundle.Verify.Tests.ps1 and of the two seals;
#  - for each case it gives the verdict of Test-EvidenceBundle -RequireSigned -RequireAnchored (the key and the certificate pinned) and words a failure as the product words it; where it is stricter than the
#    product, a test says so;
#  - what it could not check is not-checked and is never a pass, and the exit code says the difference between invalid (1) and not verified (2).
# The mutants of the script (one check skipped at a time) are run by the author and listed in the report of the task, not here.

BeforeDiscovery {
    # The tamper cases of bundle.json: the keys and reason words of $script:ManifestTamper of EvidenceBundle.Verify.Tests.ps1 (a test below reads that file and fails when a key is missing here).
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
    # The files around bundle.json. Open is the first row that is not passed, as check/reason; File is its file.
    $script:FileCase = @(
        @{ Key = 'missing-artifact'; Label = 'an artifact that bundle.json lists is not in the folder'; Open = 'artifact/missing'; File = 'results/scan-defender-posture.json' }
        @{ Key = 'unlisted-root'; Label = 'a file next to bundle.json that it does not list'; Open = 'unlisted/unlisted'; File = 'extra.txt' }
        @{ Key = 'unlisted-results'; Label = 'an unlisted file in results'; Open = 'unlisted/unlisted'; File = 'results/extra.json' }
        @{ Key = 'unlisted-oscal'; Label = 'an unlisted file in oscal'; Open = 'unlisted/unlisted'; File = 'oscal/other.json' }
        @{ Key = 'unlisted-work'; Label = 'an unlisted file in a folder that is no part of a bundle'; Open = 'unlisted/unlisted'; File = 'evidence/work/spans.json' }
        @{ Key = 'unlisted-odd'; Label = 'an unlisted file whose name is no plain path (the name is not repeated)'; Open = 'unlisted/unlisted'; File = 'file' }
        @{ Key = 'manifest-missing'; Label = 'bundle.json is not in the folder'; Open = 'manifest/missing'; File = 'bundle.json' }
    )
    # The tampers of seal/signature.json. Parity is how the standalone result is held to Test-EvidenceBundle: state (the same verdict and seal states).
    $script:SignatureCase = @(
        @{ Key = 'sig-bytes'; Label = 'one byte of the signature is changed'; Open = 'signature/signature' }
        @{ Key = 'sig-subject-hash'; Label = 'the hash of the subject is another one'; Open = 'signature/subject' }
        @{ Key = 'sig-subject-bytes'; Label = 'the size of the subject is another one'; Open = 'signature/subject' }
        @{ Key = 'sig-key-bytes'; Label = 'one byte of the public key in the sidecar is changed'; Open = 'signature/thumbprint' }
        @{ Key = 'sig-thumbprint'; Label = 'the stated thumbprint is another one'; Open = 'signature/thumbprint' }
        @{ Key = 'sig-export-time'; Label = 'the time of the verified export is another one'; Open = 'signature/export-time' }
        @{ Key = 'sig-extra-member'; Label = 'a member that the sidecar schema does not know is added'; Open = 'signature/schema' }
        @{ Key = 'sig-key-reference'; Label = 'the key id is no https address'; Open = 'signature/key-reference' }
        @{ Key = 'sig-key-version'; Label = 'the key version is not the end of the key id'; Open = 'signature/key-reference' }
        @{ Key = 'sig-not-json'; Label = 'the sidecar is no JSON'; Open = 'signature/schema' }
        @{ Key = 'sig-too-large'; Label = 'the sidecar is larger than a megabyte (it is not read)'; Open = 'signature/sidecar-too-large' }
        @{ Key = 'sig-wrong-key'; Label = 'the auditor gives the public key of another signer'; Open = 'signature/pin' }
        @{ Key = 'sig-forged'; Label = 'the bundle was signed again with the key of someone else (the auditor gives the real key)'; Open = 'signature/pin' }
        @{ Key = 'sig-export-missing'; Label = 'the export of the bundle is missing, and the bundle is signed all the same'; Open = 'signature/export-missing' }
        @{ Key = 'sig-attestation-hash'; Label = 'a sigstore sidecar names an attestation file that has other bytes'; Open = 'signature/attestation-hash' }
        @{ Key = 'sig-removed'; Label = 'there is no signature sidecar, and the auditor asks for one'; Open = 'signature/no-sidecar' }
    )
    # The tampers of seal/ledger.json. Stricter marks the one case where the standalone verifier refuses what Test-EvidenceBundle accepts.
    $script:LedgerCase = @(
        @{ Key = 'ledger-removed'; Label = 'there is no ledger sidecar, and the auditor asks for one'; Open = 'ledger/no-sidecar'; Stricter = $false }
        @{ Key = 'ledger-pending'; Label = 'the sidecar is pending, and the auditor asks for an anchor'; Open = 'ledger/pending'; Stricter = $false }
        @{ Key = 'ledger-failed'; Label = 'the sidecar is failed (the ledger refused the write)'; Open = 'ledger/LedgerForbidden'; Stricter = $false }
        @{ Key = 'ledger-state'; Label = 'the sidecar has a state that no writer uses'; Open = 'ledger/state-invalid'; Stricter = $false }
        @{ Key = 'ledger-not-json'; Label = 'the sidecar is no JSON'; Open = 'ledger/sidecar-invalid'; Stricter = $false }
        @{ Key = 'ledger-too-large'; Label = 'the sidecar is larger than a megabyte (it is not read)'; Open = 'ledger/sidecar-too-large'; Stricter = $false }
        @{ Key = 'ledger-subject-hash'; Label = 'the hash of the subject is another one'; Open = 'ledger/subject-mismatch'; Stricter = $false }
        @{ Key = 'ledger-subject-bytes'; Label = 'the size of the subject is another one'; Open = 'ledger/subject-mismatch'; Stricter = $false }
        @{ Key = 'ledger-entry-hash'; Label = 'the entry names another bundle hash'; Open = 'ledger/subject-mismatch'; Stricter = $false }
        @{ Key = 'ledger-entry-bytes'; Label = 'the entry names another bundle size'; Open = 'ledger/subject-mismatch'; Stricter = $false }
        @{ Key = 'ledger-claims-digest'; Label = 'the claims digest of the leaf is another one'; Open = 'ledger/receipt-claims-digest-mismatch'; Stricter = $false }
        @{ Key = 'ledger-claim-contents'; Label = 'the contents of the application claim are changed'; Open = 'ledger/receipt-claims-digest-mismatch'; Stricter = $false }
        @{ Key = 'ledger-no-claims'; Label = 'the receipt carries no application claim'; Open = 'ledger/receipt-expected-claims-missing'; Stricter = $false }
        @{ Key = 'ledger-collection'; Label = 'the sidecar names another collection than the claim'; Open = 'ledger/receipt-collection-id-mismatch'; Stricter = $false }
        @{ Key = 'ledger-entry-drill'; Label = 'the entry names another drill, and the receipt is the old one'; Open = 'ledger/receipt-contents-mismatch'; Stricter = $false }
        @{ Key = 'ledger-write-set'; Label = 'the write-set digest of the leaf is another one'; Open = 'ledger/receipt-signature-invalid'; Stricter = $false }
        @{ Key = 'ledger-write-set-bad'; Label = 'the write-set digest is no hash'; Open = 'ledger/receipt-write-set-digest-invalid'; Stricter = $false }
        @{ Key = 'ledger-commit-evidence'; Label = 'the commit evidence is no commit evidence'; Open = 'ledger/receipt-commit-evidence-invalid'; Stricter = $false }
        @{ Key = 'ledger-proof'; Label = 'a sibling of the Merkle proof is changed'; Open = 'ledger/receipt-signature-invalid'; Stricter = $false }
        @{ Key = 'ledger-proof-shape'; Label = 'a proof step has two sides'; Open = 'ledger/receipt-proof-invalid'; Stricter = $false }
        @{ Key = 'ledger-node-signature'; Label = 'one byte of the signature of the node is changed'; Open = 'ledger/receipt-signature-invalid'; Stricter = $false }
        @{ Key = 'ledger-node-id'; Label = 'the node id is not the hash of the key of the node'; Open = 'ledger/receipt-signature-invalid'; Stricter = $false }
        @{ Key = 'ledger-receipt-text'; Label = 'the receipt in the sidecar is no object'; Open = 'ledger/receipt-invalid'; Stricter = $false }
        @{ Key = 'ledger-other-cert'; Label = 'the auditor gives the identity certificate of another ledger'; Open = 'ledger/receipt-endorsement-invalid'; Stricter = $false }
        @{ Key = 'ledger-forged-authority'; Label = 'the entry was anchored again by a ledger of someone else (its certificate is in the sidecar)'; Open = 'ledger/receipt-endorsement-invalid'; Stricter = $false }
        @{ Key = 'ledger-chain-broken'; Label = 'the node is endorsed by a certificate that the ledger never endorsed'; Open = 'ledger/receipt-endorsement-invalid'; Stricter = $false }
        @{ Key = 'ledger-entry-other-drill'; Label = 'the entry and its receipt are those of another drill, with the hash of this bundle'; Open = 'ledger/drill-mismatch'; Stricter = $true }
    )
}

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    . (Join-Path $PSScriptRoot 'EvidencePack.Doubles.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibraryRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Test-EvidenceBundleStandalone.ps1'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'evidence-bundle.schema.json'
    $script:VerifyTestPath = Join-Path $PSScriptRoot 'EvidenceBundle.Verify.Tests.ps1'
    $script:FixtureDrillPath = Join-Path $script:RepoRoot 'tests' 'evidence' 'Invoke-FixtureEvidenceDrill.ps1'
    $script:PwshPath = (Get-Process -Id $PID).Path
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
}

AfterAll {
    Remove-Variable -Name XEvidenceChain -Scope Global -ErrorAction SilentlyContinue
    foreach ($name in 'Authority', 'Other') {
        $variable = Get-Variable -Name $name -Scope Script -ErrorAction SilentlyContinue
        if ($null -ne $variable -and $null -ne $variable.Value) { Remove-ChainAuthority -Authority $variable.Value }
    }
    if ((Get-Variable -Name Temp -Scope Script -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $script:Temp)) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-EvidenceBundleStandalone.ps1: the file' {
    BeforeAll {
        $tokens = $null
        $parseError = $null
        $script:Tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$parseError)
        $script:Tokens = $tokens
        $script:ParseError = $parseError
        $script:CommandAst = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    }

    It 'parses without an error and asks for PowerShell 7.4 and strict mode' {
        @($script:ParseError) | Should -HaveCount 0
        $script:Tree.ScriptRequirements.RequiredPSVersion.ToString() | Should -BeExactly '7.4'
        @($script:Tree.ScriptRequirements.RequiredModules) | Should -HaveCount 0
        @($script:CommandAst | Where-Object { $_.GetCommandName() -eq 'Set-StrictMode' -and $_.Extent.Text -match 'Version\s+Latest' }) | Should -HaveCount 1
    }

    It 'is one file that loads no module and runs no other script' {
        $loader = @('Import-Module', 'Install-Module', 'Save-Module', 'Find-Module', 'Update-Module', 'Install-Script', 'Invoke-Command')
        @($script:CommandAst | Where-Object { $_.GetCommandName() -in $loader }) | Should -HaveCount 0
        @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.UsingStatementAst] }, $true)) | Should -HaveCount 0
        @($script:CommandAst | Where-Object { $_.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot }) | Should -HaveCount 0
        @($script:CommandAst | Where-Object { $_.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand }) | Should -HaveCount 0
    }

    It 'makes no network call, starts no process and writes nothing to the host' {
        $banned = @('Invoke-WebRequest', 'Invoke-RestMethod', 'Start-Process', 'Write-Host', 'az', 'az.cmd', 'az.exe', 'curl', 'wget', 'Test-Connection', 'Resolve-DnsName', 'Start-BitsTransfer', 'Add-Type', 'Invoke-Expression')
        @($script:CommandAst | Where-Object { $_.GetCommandName() -in $banned }) | Should -HaveCount 0
        $code = (@($script:Tokens | Where-Object { $_.Kind -ne [System.Management.Automation.Language.TokenKind]::Comment } | ForEach-Object { $_.Text }) -join ' ')
        $code | Should -Not -Match '(?i)System\.Net|System\.Diagnostics\.Process|HttpClient|WebClient|WebRequest|TcpClient|Socket'
    }

    It 'calls only commands that PowerShell itself provides or that it defines' {
        $defined = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $defined | Should -Not -BeNullOrEmpty
        $foreign = foreach ($command in $script:CommandAst) {
            $name = $command.GetCommandName()
            if ($null -eq $name) { 'a call that has no name: ' + $command.Extent.Text; continue }
            if ($name -in $defined) { continue }
            $info = Get-Command -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($info -is [System.Management.Automation.AliasInfo]) { $info = $info.ResolvedCommand }
            if ($null -eq $info -or [string]$info.ModuleName -notlike 'Microsoft.PowerShell.*') { '{0} ({1})' -f $name, $(if ($null -eq $info) { 'unknown' } else { [string]$info.ModuleName }) }
        }
        @($foreign) | Should -HaveCount 0
    }

    It 'defines no function under the name of a command that a module of the evidence library exports' {
        $defined = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $exported = foreach ($file in @(Get-ChildItem -LiteralPath $script:LibraryRoot -Filter '*.psm1' -File)) {
            $libraryTree = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            foreach ($export in @($libraryTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Export-ModuleMember' }, $true))) {
                $export.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { [string]$_.Value }
            }
        }
        @($exported).Count | Should -BeGreaterThan 20
        @($defined | Where-Object { $_ -in $exported }) | Should -HaveCount 0
    }

    It 'compares text only in the ordinal way: no case-sensitive operator and no -CaseSensitive switch' {
        $kind = [System.Management.Automation.Language.TokenKind]
        $cultureOperator = @($kind::Ceq, $kind::Cne, $kind::Cge, $kind::Cgt, $kind::Clt, $kind::Cle, $kind::Clike, $kind::Cnotlike, $kind::Ccontains, $kind::Cnotcontains, $kind::Cin, $kind::Cnotin)
        @($script:Tokens | Where-Object { $_.Kind -in $cultureOperator } | ForEach-Object { $_.Text }) | Should -HaveCount 0
        @($script:Tokens | Where-Object { $_.Kind -eq $kind::Parameter -and $_.ParameterName -eq 'CaseSensitive' }) | Should -HaveCount 0
    }

    It 'carries the evidence bundle schema of the repository, the same JSON' {
        $assignment = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$script:BundleSchemaText' }, $true))
        $assignment | Should -HaveCount 1
        $embedded = [string]$assignment[0].Right.Expression.Value
        $embedded | Should -Not -BeNullOrEmpty
        (ConvertFrom-Json -InputObject $embedded | ConvertTo-Json -Depth 100 -Compress) | Should -BeExactly (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:SchemaPath)) | ConvertTo-Json -Depth 100 -Compress)
    }

    It 'states the verdict words, the exit codes and the rule for not-checked in its help' {
        $help = Get-Help -Name $script:ScriptPath -Full
        $text = (@($help.description) | ForEach-Object { $_.Text }) -join "`n"
        foreach ($word in 'not-checked', 'not-verified', 'valid', 'invalid', 'exit code is 0', 'never a pass') { $text | Should -Match ([regex]::Escape($word)) -Because $word }
        @($help.parameters.parameter | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('LedgerCertificate', 'Path', 'PublicKey', 'RequireAnchored', 'RequireSigned')
    }

    It 'covers every tamper key of EvidenceBundle.Verify.Tests.ps1 and no other' -ForEach @(@{ OwnKey = @($script:ManifestTamper | ForEach-Object { $_.Key }) }) {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:VerifyTestPath, [ref]$null, [ref]$null)
        $assignment = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$script:Tamper' }, $true))
        $assignment | Should -HaveCount 1
        $table = $assignment[0].Right.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true)
        $verifyKey = @($table.KeyValuePairs | ForEach-Object { [string]$_.Item1.Value } | Sort-Object)
        @($OwnKey | Sort-Object) | Should -Be $verifyKey
    }
}

Describe 'Test-EvidenceBundleStandalone.ps1: a child process that has no Forge module, over the bundle of the fixture drill' {
    BeforeAll {
        $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('x14t13-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
        [void][System.IO.Directory]::CreateDirectory($script:Temp)
        foreach ($name in @('StageModule.Common', 'ScanEngine.Common', 'EvidenceCommon', 'StageProfile', 'StageOrchestrator', 'MeasuredRecovery', 'ScoreV2', 'EvidenceStore', 'EvidenceExport', 'ComplianceMapping', 'AuditorReport', 'EvidenceFormats', 'EvidenceBundle', 'ReportSigner', 'LedgerAnchor')) {
            Import-Module (Join-Path $script:LibraryRoot ($name + '.psm1'))
        }
        $script:Authority = New-ChainAuthority
        $script:Other = New-ChainAuthority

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

        function Get-JsonFile {
            param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Relative)
            Read-EvidenceJson -Path (Get-LocalPath -Directory $Directory -Relative $Relative)
        }

        function Write-JsonFile {
            param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Relative, [Parameter(Mandatory)][object]$Value)
            Write-ByteFile -Path (Get-LocalPath -Directory $Directory -Relative $Relative) -Bytes (ConvertTo-CanonicalJson -InputObject $Value -AsBytes)
        }

        function Edit-JsonFile {
            param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Relative, [Parameter(Mandatory)][scriptblock]$Edit)
            $value = Get-JsonFile -Directory $Directory -Relative $Relative
            & $Edit $value
            Write-JsonFile -Directory $Directory -Relative $Relative -Value $value
        }

        function Edit-Hex {
            param([Parameter(Mandatory)][string]$Hex)
            $character = $Hex.ToCharArray()
            $character[0] = if ($character[0] -ceq '0') { '1' } else { '0' }
            -join $character
        }

        function Edit-Base64 {
            param([Parameter(Mandatory)][string]$Text)
            $bytes = [System.Convert]::FromBase64String($Text)
            $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0x01
            [System.Convert]::ToBase64String($bytes)
        }

        function Get-HexOf {
            param([Parameter(Mandatory)][byte[]]$Bytes)
            [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
        }

        function Write-SignatureBy {
            # Rewrites seal/signature.json so that it names the bundle.json of the folder and is signed by the given key, which is the key of the drill or the key of someone else.
            param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][System.Security.Cryptography.ECDsa]$Key)
            $bytes = [System.IO.File]::ReadAllBytes((Get-LocalPath -Directory $Directory -Relative 'bundle.json'))
            $digest = [System.Security.Cryptography.SHA256]::HashData($bytes)
            $spki = $Key.ExportSubjectPublicKeyInfo()
            $sidecar = Get-JsonFile -Directory $Directory -Relative 'seal/signature.json'
            $sidecar['subject']['sha256'] = [System.Convert]::ToHexString($digest).ToLowerInvariant()
            $sidecar['subject']['bytes'] = [long]$bytes.Length
            $sidecar['signature'] = [System.Convert]::ToBase64String($Key.SignHash($digest, [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation))
            $sidecar['key']['publicKey'] = [System.Convert]::ToBase64String($spki)
            $sidecar['key']['thumbprintSha256'] = Get-HexOf -Bytes $spki
            Write-JsonFile -Directory $Directory -Relative 'seal/signature.json' -Value $sidecar
        }

        function Write-Attestation {
            # Turns seal/signature.json into the sidecar of a sigstore attestation that names seal/attestation.json, and writes that file with the given text (the sidecar records the hash of the first text).
            param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Text, [string]$Recorded = '')
            $recordedText = if ($Recorded.Length -eq 0) { $Text } else { $Recorded }
            Write-Text -Path (Get-LocalPath -Directory $Directory -Relative 'seal/attestation.json') -Text $Text
            $sidecar = Get-JsonFile -Directory $Directory -Relative 'seal/signature.json'
            foreach ($name in 'algorithm', 'digestAlgorithm', 'signature', 'key') { $sidecar.Remove($name) }
            $sidecar['provider'] = 'sigstore'
            $sidecar['attestation'] = [ordered]@{ path = 'seal/attestation.json'; sha256 = (Get-HexOf -Bytes $script:Utf8.GetBytes($recordedText)); bytes = [long]$script:Utf8.GetBytes($recordedText).Length }
            Write-JsonFile -Directory $Directory -Relative 'seal/signature.json' -Value $sidecar
        }

        function Write-ReceiptBy {
            # Rewrites seal/ledger.json so that its receipt is made by the node of the given authority for the (edited) entry; the sidecar keeps its transaction id and collection.
            param(
                [Parameter(Mandatory)][string]$Directory,
                [Parameter(Mandatory)][object]$Authority,
                [AllowNull()][scriptblock]$EditEntry,
                [string[]]$Endorsement = @(),
                [string]$ServiceCertificatePem
            )
            $sidecar = Get-JsonFile -Directory $Directory -Relative 'seal/ledger.json'
            if ($null -ne $EditEntry) { & $EditEntry $sidecar['entry'] }
            $contents = ConvertTo-CanonicalJson -InputObject $sidecar['entry']
            $receipt = ConvertTo-ChainReceipt -Authority $Authority -TransactionId ([string]$sidecar['transactionId']) -CollectionId ([string]$sidecar['ledger']['collectionId']) -Contents $contents
            if ($Endorsement.Count -gt 0) { $receipt['receipt']['serviceEndorsements'] = [object[]]$Endorsement }
            $sidecar['receipt'] = $receipt
            if (-not [string]::IsNullOrEmpty($ServiceCertificatePem)) { $sidecar['serviceCertificatePem'] = $ServiceCertificatePem }
            Write-JsonFile -Directory $Directory -Relative 'seal/ledger.json' -Value $sidecar
        }

        function New-TestAuthority {
            # A certificate and its key that the issuer signs: the validity window is given, so that an issuer of the same window may issue it (the helper of the doubles cannot make an authority below an authority).
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It makes throwaway in-memory certificates.')]
            param(
                [Parameter(Mandatory)][string]$Name,
                [Parameter(Mandatory)][datetimeoffset]$NotBefore,
                [Parameter(Mandatory)][datetimeoffset]$NotAfter,
                [System.Security.Cryptography.X509Certificates.X509Certificate2]$Issuer,
                [switch]$CertificateAuthority
            )
            $key = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new([System.Security.Cryptography.X509Certificates.X500DistinguishedName]::new("CN=$Name"), $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
            $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new([bool]$CertificateAuthority, $false, 0, $true))
            $usage = if ($CertificateAuthority) { [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature } else { [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature }
            $request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage, $true))
            if ($null -eq $Issuer) { return [pscustomobject]@{ Key = $key; Certificate = $request.CreateSelfSigned($NotBefore, $NotAfter) } }
            $serial = [byte[]]@(for ($index = 0; $index -lt 16; $index++) { [byte](Get-Random -Minimum 1 -Maximum 255) })
            $publicCertificate = $request.Create($Issuer, $NotBefore, $NotAfter, $serial)
            try { $certificate = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($publicCertificate, $key) }
            finally { $publicCertificate.Dispose() }
            [pscustomobject]@{ Key = $key; Certificate = $certificate }
        }

        function Close-TestAuthority {
            param([Parameter(Mandatory)][object[]]$Pair)
            foreach ($item in $Pair) { $item.Key.Dispose(); $item.Certificate.Dispose() }
        }

        function Get-KeyThumbprint {
            # The SHA-256 of the DER SubjectPublicKeyInfo of a public key that is given as a PEM text or as base64 text.
            param([Parameter(Mandatory)][string]$Text)
            if ($Text.Contains('-----BEGIN')) {
                $key = [System.Security.Cryptography.ECDsa]::Create()
                try { $key.ImportFromPem($Text); return (Get-HexOf -Bytes $key.ExportSubjectPublicKeyInfo()) }
                finally { $key.Dispose() }
            }
            Get-HexOf -Bytes ([System.Convert]::FromBase64String(($Text -replace '\s', '')))
        }

        function Get-ArgumentText {
            # An argument of the script that is a file of the key or certificate as the text of that file, else the text itself.
            param([Parameter(Mandatory)][string]$Value)
            if (-not $Value.Contains("`n") -and [System.IO.File]::Exists($Value)) { return [System.IO.File]::ReadAllText($Value) }
            $Value
        }

        # The drill: the real runner with the doubles of the Azure seams, signed with an in-memory key and anchored in an in-memory ledger.
        $script:Artifacts = Join-Path $script:Temp 'drill'
        $state = New-ChainState -ArtifactsDir $script:Artifacts -Authority $script:Authority
        Install-ChainDouble -State $state
        $script:Summary = & $script:FixtureDrillPath -ArtifactsDir $script:Artifacts -Scenario complete -Confirm:$false
        $script:Source = Join-Path $script:Artifacts 'evidence' 'bundle'
        $script:BundleFile = @([System.IO.Directory]::EnumerateFiles($script:Source, '*', [System.IO.SearchOption]::AllDirectories) |
                ForEach-Object { $_.Substring($script:Source.Length).TrimStart('\', '/').Replace('\', '/') } | Where-Object { -not $_.StartsWith('seal/', [System.StringComparison]::Ordinal) } | Sort-Object)

        # What the auditor holds: the public key of the signer and the identity certificate of the ledger, as files, as another authority's, and as text.
        $script:KeyFile = Join-Path $script:Temp 'signer-key.pem'
        $script:CertFile = Join-Path $script:Temp 'ledger-identity.pem'
        $script:OtherKeyFile = Join-Path $script:Temp 'other-key.pem'
        $script:OtherCertFile = Join-Path $script:Temp 'other-identity.pem'
        $script:KeyText = $script:Authority.VaultKey.ExportSubjectPublicKeyInfoPem()
        $script:CertText = $script:Authority.ServicePem
        Write-Text -Path $script:KeyFile -Text $script:KeyText
        Write-Text -Path $script:CertFile -Text $script:CertText
        Write-Text -Path $script:OtherKeyFile -Text $script:Other.VaultKey.ExportSubjectPublicKeyInfoPem()
        Write-Text -Path $script:OtherCertFile -Text $script:Other.ServicePem
        $script:KeyBase64 = (($script:KeyText -split "`n") | Where-Object { $_ -and -not $_.StartsWith('-----') }) -join ''
        $privateKey = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
        try { $script:PrivateKeyText = $privateKey.ExportPkcs8PrivateKeyPem() }
        finally { $privateKey.Dispose() }

        # Every case: a copy of the bundle, one tamper, and the arguments of the script. A $null argument is left out.
        $script:Case = [ordered]@{}
        $script:CaseIndex = 0
        function Add-Case {
            param(
                [Parameter(Mandatory)][string]$Key,
                [AllowNull()][scriptblock]$Tamper,
                [hashtable]$Argument = @{},
                [string]$PathTail = '',
                [string]$Cwd = '',
                [switch]$NoOfficial
            )
            $script:CaseIndex++
            $directory = Join-Path $script:Temp ('case-' + $script:CaseIndex)
            Copy-Item -LiteralPath $script:Source -Destination $directory -Recurse
            if ($null -ne $Tamper) { & $Tamper $directory }
            $merged = @{ Path = $directory; PublicKey = $script:KeyFile; LedgerCertificate = $script:CertFile; RequireSigned = $true; RequireAnchored = $true }
            if ($PathTail.Length -gt 0) { $merged['Path'] = Join-Path $directory $PathTail }
            foreach ($name in $Argument.Keys) {
                if ($null -eq $Argument[$name]) { $merged.Remove($name) } else { $merged[$name] = $Argument[$name] }
            }
            $script:Case[$Key] = [pscustomobject]@{ Key = $Key; Directory = $directory; Argument = $merged; Cwd = $Cwd; NoOfficial = [bool]$NoOfficial }
        }

        $script:Tamper = @{
            'first-byte'       = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; $b = [System.IO.File]::ReadAllBytes($f); $b[0] = 0x5B; Write-ByteFile -Path $f -Bytes $b }
            'truncated'        = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; $b = [System.IO.File]::ReadAllBytes($f); Write-ByteFile -Path $f -Bytes ([byte[]]$b[0..([int]($b.Length / 2))]) }
            'trailing-newline' = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; Write-ByteFile -Path $f -Bytes ([byte[]]([System.IO.File]::ReadAllBytes($f) + [byte]10)) }
            'pretty'           = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Text ((Get-JsonFile -Directory $d -Relative 'bundle.json') | ConvertTo-Json -Depth 20) }
            'key-order'        = { param($d) $o = Get-JsonFile -Directory $d -Relative 'bundle.json'; $r = [ordered]@{}; foreach ($k in @($o.Keys | Sort-Object -Descending)) { $r[$k] = $o[$k] }; Write-Text -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Text ($r | ConvertTo-Json -Depth 20 -Compress) }
            'byte-order-mark'  = { param($d) $f = Get-LocalPath -Directory $d -Relative 'bundle.json'; Write-ByteFile -Path $f -Bytes ([byte[]]@(0xEF, 0xBB, 0xBF) + [System.IO.File]::ReadAllBytes($f)) }
            'extra-member'     = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['zz-marker-7f3a'] = 1 } }
            'seal-member'      = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['seal'] = [ordered]@{ path = 'seal/signature.json' } } }
            'signature-member' = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['signature'] = 'zz-marker-7f3a' } }
            'uppercase-hash'   = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['artifacts'][0]['sha256'] = ([string]$o['artifacts'][0]['sha256']).ToUpperInvariant() } }
            'path-dotdot'      = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['artifacts'][0]['path'] = 'results/../report.html' } }
            'empty-file'       = { param($d) Write-ByteFile -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Bytes ([byte[]]@()) }
            'array'            = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'bundle.json') -Text '[]' }
            'unsorted'         = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $a = $o['artifacts']; $o['artifacts'] = [object[]]@($a[1], $a[0]) + @($a | Select-Object -Skip 2) } }
            'duplicate'        = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $a = $o['artifacts']; $o['artifacts'] = [object[]]@($a[0], $a[0]) + @($a | Select-Object -Skip 1) } }
            'size'             = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['artifacts'][0]['bytes'] = [long]$o['artifacts'][0]['bytes'] + 1 } }
            'hash'             = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['artifacts'][0]['sha256'] = ('0' * 64) } }
            'bundle-listed'    = { param($d) Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['artifacts'] = [object[]]@([ordered]@{ path = 'bundle.json'; sha256 = ('0' * 64); bytes = 1 }) + @($o['artifacts']) } }

            'missing-artifact' = { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'results/scan-defender-posture.json') -Force }
            'unlisted-root'    = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'extra.txt') -Text '{}' }
            'unlisted-results' = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'results/extra.json') -Text '{}' }
            'unlisted-oscal'   = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'oscal/other.json') -Text '{}' }
            'unlisted-work'    = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'evidence/work/spans.json') -Text '{}' }
            'unlisted-odd'     = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'a file zz-marker-7f3a.txt') -Text 'x' }
            'manifest-missing' = { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'bundle.json') -Force }

            'sig-bytes'        = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['signature'] = Edit-Base64 -Text $o['signature'] } }
            'sig-subject-hash' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['subject']['sha256'] = Edit-Hex -Hex $o['subject']['sha256'] } }
            'sig-subject-bytes' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['subject']['bytes'] = [long]$o['subject']['bytes'] + 1 } }
            'sig-key-bytes'    = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['key']['publicKey'] = Edit-Base64 -Text $o['key']['publicKey'] } }
            'sig-thumbprint'   = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['key']['thumbprintSha256'] = Edit-Hex -Hex $o['key']['thumbprintSha256'] } }
            'sig-export-time'  = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['exportVerifiedAt'] = '2020-01-01T00:00:00Z' } }
            'sig-extra-member' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['zz-marker-7f3a'] = 1 } }
            'sig-key-reference' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['key']['id'] = 'http://kv-fixture.example.invalid/keys/evidence/fixture' } }
            'sig-key-version'  = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/signature.json' -Edit { param($o) $o['key']['version'] = 'another' } }
            'sig-not-json'     = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'seal/signature.json') -Text 'not json' }
            'sig-too-large'    = { param($d) Write-ByteFile -Path (Get-LocalPath -Directory $d -Relative 'seal/signature.json') -Bytes ([byte[]]::new(1048577)) }
            'sig-forged'       = { param($d) Write-SignatureBy -Directory $d -Key $script:Other.VaultKey }
            'sig-export-missing' = {
                param($d)
                Edit-JsonFile -Directory $d -Relative 'bundle.json' -Edit { param($o) $o['export']['state'] = 'missing' }
                Write-SignatureBy -Directory $d -Key $script:Authority.VaultKey
            }
            'sig-attestation-hash' = { param($d) Write-Attestation -Directory $d -Text '{"attestation":"changed"}' -Recorded '{"attestation":"synthetic"}' }
            'sig-removed'      = { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'seal/signature.json') -Force }

            'ledger-removed'   = { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'seal/ledger.json') -Force }
            'ledger-pending'   = {
                param($d)
                Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit {
                    param($o)
                    $o['state'] = 'pending'
                    foreach ($name in 'receipt', 'serviceCertificatePem', 'anchoredAt') { $o.Remove($name) }
                    $o['createdAt'] = $o['entry']['createdAt']
                }
            }
            'ledger-failed'    = {
                param($d)
                Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit {
                    param($o)
                    $o['state'] = 'failed'
                    foreach ($name in 'receipt', 'serviceCertificatePem', 'anchoredAt', 'transactionId', 'tags', 'entry') { $o.Remove($name) }
                    $o['error'] = [ordered]@{ code = 'LedgerForbidden'; message = 'The ledger refused the write before accepting it.' }
                }
            }
            'ledger-state'     = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['state'] = 'sealed' } }
            'ledger-not-json'  = { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'seal/ledger.json') -Text 'not json' }
            'ledger-too-large' = { param($d) Write-ByteFile -Path (Get-LocalPath -Directory $d -Relative 'seal/ledger.json') -Bytes ([byte[]]::new(1048577)) }
            'ledger-subject-hash' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['subject']['sha256'] = Edit-Hex -Hex $o['subject']['sha256'] } }
            'ledger-subject-bytes' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['subject']['bytes'] = [long]$o['subject']['bytes'] + 1 } }
            'ledger-entry-hash' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['entry']['bundleSha256'] = Edit-Hex -Hex $o['entry']['bundleSha256'] } }
            'ledger-entry-bytes' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['entry']['bundleBytes'] = [long]$o['entry']['bundleBytes'] + 1 } }
            'ledger-claims-digest' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['leafComponents']['claimsDigest'] = Edit-Hex -Hex $o['receipt']['receipt']['leafComponents']['claimsDigest'] } }
            'ledger-claim-contents' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['applicationClaims'][0]['ledgerEntry']['contents'] = '{"schema":"forge.evidence-anchor/1"}' } }
            'ledger-no-claims' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt'].Remove('applicationClaims') } }
            'ledger-collection' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['ledger']['collectionId'] = 'another-collection' } }
            'ledger-entry-drill' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['entry']['drillId'] = 'drill-another' } }
            'ledger-write-set' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['leafComponents']['writeSetDigest'] = Edit-Hex -Hex $o['receipt']['receipt']['leafComponents']['writeSetDigest'] } }
            'ledger-write-set-bad' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['leafComponents']['writeSetDigest'] = 'not-a-hash' } }
            'ledger-commit-evidence' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['leafComponents']['commitEvidence'] = 'changed' } }
            'ledger-proof'     = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['proof'][0]['left'] = Edit-Hex -Hex $o['receipt']['receipt']['proof'][0]['left'] } }
            'ledger-proof-shape' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['proof'][0]['right'] = $o['receipt']['receipt']['proof'][0]['left'] } }
            'ledger-node-signature' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['signature'] = Edit-Base64 -Text $o['receipt']['receipt']['signature'] } }
            'ledger-node-id'   = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt']['receipt']['nodeId'] = Edit-Hex -Hex $o['receipt']['receipt']['nodeId'] } }
            'ledger-receipt-text' = { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['receipt'] = 'none' } }
            'ledger-forged-authority' = { param($d) Write-ReceiptBy -Directory $d -Authority $script:Other -ServiceCertificatePem $script:Other.ServicePem }
            'ledger-entry-other-drill' = { param($d) Write-ReceiptBy -Directory $d -Authority $script:Authority -EditEntry { param($entry) $entry['drillId'] = 'drill-another' } }
        }

        # The chain of the ledger: the identity certificate of the drill endorses one more certificate, which endorses the node; and a chain that the ledger never endorsed.
        $root = $script:Authority.Service
        $notBefore = [datetimeoffset]$root.Certificate.NotBefore
        $notAfter = [datetimeoffset]$root.Certificate.NotAfter.AddHours(-1)
        $endorser = New-TestAuthority -Name 'Fixture Ledger Endorser' -NotBefore $notBefore -NotAfter $notAfter -Issuer $root.Certificate -CertificateAuthority
        $chainNode = New-TestAuthority -Name 'Fixture Ledger Chain Node' -NotBefore $notBefore -NotAfter $notAfter.AddMinutes(-1) -Issuer $endorser.Certificate
        $rogueRoot = New-TestAuthority -Name 'Rogue Ledger Root' -NotBefore $notBefore -NotAfter $notAfter -CertificateAuthority
        $rogueEndorser = New-TestAuthority -Name 'Rogue Ledger Endorser' -NotBefore $notBefore -NotAfter $notAfter -Issuer $rogueRoot.Certificate -CertificateAuthority
        $rogueNode = New-TestAuthority -Name 'Rogue Ledger Node' -NotBefore $notBefore -NotAfter $notAfter.AddMinutes(-1) -Issuer $rogueEndorser.Certificate
        $script:ChainPair = @($endorser, $chainNode, $rogueRoot, $rogueEndorser, $rogueNode)
        $script:ChainNode = [pscustomobject]@{ Node = $chainNode }
        $script:ChainPem = $endorser.Certificate.ExportCertificatePem()
        $script:RogueNode = [pscustomobject]@{ Node = $rogueNode }
        $script:RoguePem = $rogueEndorser.Certificate.ExportCertificatePem()
        $script:Tamper['ledger-chain-valid'] = { param($d) Write-ReceiptBy -Directory $d -Authority $script:ChainNode -Endorsement @($script:ChainPem) }
        $script:Tamper['ledger-chain-broken'] = { param($d) Write-ReceiptBy -Directory $d -Authority $script:RogueNode -Endorsement @($script:RoguePem) }

        # The cases of the tables above.
        foreach ($key in @($script:Tamper.Keys)) { Add-Case -Key $key -Tamper $script:Tamper[$key] }
        Add-Case -Key 'accepted'
        Add-Case -Key 'seal-extra-file' -Tamper { param($d) Write-Text -Path (Get-LocalPath -Directory $d -Relative 'seal/other.json') -Text '{}' }
        Add-Case -Key 'sig-wrong-key' -Argument @{ PublicKey = $script:OtherKeyFile }
        Add-Case -Key 'ledger-other-cert' -Argument @{ LedgerCertificate = $script:OtherCertFile }
        foreach ($file in $script:BundleFile) {
            $script:FlipTarget = $file
            Add-Case -Key ('flip:' + $file) -Tamper { param($d) $f = Get-LocalPath -Directory $d -Relative $script:FlipTarget; $b = [System.IO.File]::ReadAllBytes($f); $i = [int]($b.Length / 2); $b[$i] = $b[$i] -bxor 0x01; Write-ByteFile -Path $f -Bytes $b }
        }

        # What the auditor may give, and how: text, a file, base64, the bundle.json, a relative path.
        Add-Case -Key 'input-text' -Argument @{ PublicKey = $script:KeyText; LedgerCertificate = $script:CertText }
        Add-Case -Key 'input-base64' -Argument @{ PublicKey = $script:KeyBase64 }
        Add-Case -Key 'input-bundle-json' -PathTail 'bundle.json'
        Add-Case -Key 'input-relative' -Cwd $script:Temp -Argument @{ Path = 'case-RELATIVE'; PublicKey = 'signer-key.pem'; LedgerCertificate = 'ledger-identity.pem' }
        $script:Case['input-relative'].Argument['Path'] = Split-Path -Leaf $script:Case['input-relative'].Directory

        # Nothing given, something given that cannot be read, and what the switches change.
        Add-Case -Key 'no-key' -Argument @{ PublicKey = $null } -NoOfficial
        Add-Case -Key 'no-cert' -Argument @{ LedgerCertificate = $null } -NoOfficial
        Add-Case -Key 'no-key-no-cert' -Argument @{ PublicKey = $null; LedgerCertificate = $null } -NoOfficial
        Add-Case -Key 'no-switch' -Argument @{ RequireSigned = $null; RequireAnchored = $null }
        Add-Case -Key 'garbage' -Argument @{ PublicKey = 'not a key'; LedgerCertificate = 'not a certificate' } -NoOfficial
        Add-Case -Key 'private-key' -Argument @{ PublicKey = $script:PrivateKeyText } -NoOfficial
        Add-Case -Key 'no-seal' -Tamper { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'seal') -Recurse -Force } -Argument @{ RequireSigned = $null; RequireAnchored = $null }
        Add-Case -Key 'no-seal-signed' -Tamper { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'seal') -Recurse -Force } -Argument @{ RequireAnchored = $null }
        Add-Case -Key 'no-seal-anchored' -Tamper { param($d) Remove-Item -LiteralPath (Get-LocalPath -Directory $d -Relative 'seal') -Recurse -Force } -Argument @{ RequireSigned = $null }
        Add-Case -Key 'pending-open' -Tamper $script:Tamper['ledger-pending'] -Argument @{ RequireAnchored = $null }
        Add-Case -Key 'failed-open' -Tamper $script:Tamper['ledger-failed'] -Argument @{ RequireAnchored = $null }
        Add-Case -Key 'attestation-ok' -Tamper { param($d) Write-Attestation -Directory $d -Text '{"attestation":"synthetic"}' }
        Add-Case -Key 'forged-no-key' -Tamper $script:Tamper['sig-forged'] -Argument @{ PublicKey = $null } -NoOfficial
        Add-Case -Key 'forged-no-cert' -Tamper $script:Tamper['ledger-forged-authority'] -Argument @{ LedgerCertificate = $null } -NoOfficial
        Add-Case -Key 'damaged-signature-no-key' -Tamper $script:Tamper['sig-bytes'] -Argument @{ PublicKey = $null } -NoOfficial
        Add-Case -Key 'damaged-receipt-no-cert' -Tamper $script:Tamper['ledger-proof'] -Argument @{ LedgerCertificate = $null } -NoOfficial
        Add-Case -Key 'other-path-file' -PathTail 'report.html'
        Add-Case -Key 'path-missing' -PathTail 'nothing-here'

        # A character that a culture-aware comparison ignores (U+00AD, U+200B) makes another word for the script, which compares ordinally. There is no official verdict: the product is not asked.
        Add-Case -Key 'soft-hyphen-state' -Tamper { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['state'] = 'anch' + [string][char]0x00AD + 'ored' } } -NoOfficial
        Add-Case -Key 'zero-width-drill' -Tamper { param($d) Write-ReceiptBy -Directory $d -Authority $script:Authority -EditEntry { param($entry) $entry['drillId'] = [string]$entry['drillId'] + [string][char]0x200B } } -NoOfficial
        Add-Case -Key 'zero-width-collection' -Tamper { param($d) Edit-JsonFile -Directory $d -Relative 'seal/ledger.json' -Edit { param($o) $o['ledger']['collectionId'] = [string]$o['ledger']['collectionId'] + [string][char]0x200B } } -NoOfficial

        # The official verdict of every case that has one: Test-EvidenceBundle -RequireSigned -RequireAnchored with the key and the certificate pinned, as the auditor gives them to the script.
        $script:Official = @{}
        foreach ($case in $script:Case.Values) {
            if ($case.NoOfficial) { continue }
            $absolute = $case.Cwd.Length -gt 0
            $argument = @{ Path = $(if ($absolute) { $case.Directory } else { $case.Argument['Path'] }) }
            if ($case.Argument.ContainsKey('RequireSigned')) { $argument['RequireSigned'] = $true }
            if ($case.Argument.ContainsKey('RequireAnchored')) { $argument['RequireAnchored'] = $true }
            if ($case.Argument.ContainsKey('PublicKey')) { $argument['PinnedKeyThumbprint'] = Get-KeyThumbprint -Text (Get-ArgumentText -Value $(if ($absolute) { $script:KeyFile } else { $case.Argument['PublicKey'] })) }
            if ($case.Argument.ContainsKey('LedgerCertificate')) { $argument['LedgerServiceCertificatePem'] = Get-ArgumentText -Value $(if ($absolute) { $script:CertFile } else { $case.Argument['LedgerCertificate'] }) }
            $script:Official[$case.Key] = Test-EvidenceBundle @argument
        }

        # The child: pwsh -NoProfile with an empty folder as its module path. It runs the script once for each case and writes what it saw to a file.
        $script:EmptyModuleDirectory = Join-Path $script:Temp 'no-modules'
        [void][System.IO.Directory]::CreateDirectory($script:EmptyModuleDirectory)
        $script:ChildCommand = @'
$ErrorActionPreference = 'Stop'
$request = [System.IO.File]::ReadAllText($env:X14T13_REQUEST) | ConvertFrom-Json -AsHashtable
$result = [ordered]@{}
foreach ($item in $request.cases) {
    $argument = $item.arguments
    if ($item.cwd) { Push-Location -LiteralPath $item.cwd }
    try {
        $global:LASTEXITCODE = $null
        $output = @(& $request.script @argument)
        $result[$item.key] = [ordered]@{ exitCode = $LASTEXITCODE; count = $output.Count; result = $(if ($output.Count -gt 0) { $output[0] } else { $null }) }
    }
    catch { $result[$item.key] = [ordered]@{ error = $_.Exception.Message } }
    finally { if ($item.cwd) { Pop-Location } }
}
$proof = [ordered]@{
    modulePath    = $env:PSModulePath
    version       = $PSVersionTable.PSVersion.ToString()
    forgeCommands = @(Get-Command -Name 'Test-EvidenceBundle', 'Test-ReportSignature', 'Test-LedgerAnchor', 'Get-EvidenceHash', 'ConvertTo-CanonicalJson', 'Read-EvidenceJson', 'Test-LedgerReceipt' -ErrorAction SilentlyContinue).Count
    forgeModules  = @(Get-Module -ListAvailable -Name 'EvidenceCommon', 'EvidenceBundle', 'ReportSigner', 'LedgerAnchor', 'StageModule.Common' -ErrorAction SilentlyContinue).Count
    loadedRepo    = @(Get-Module | Where-Object { $_.Path -and $_.Path.StartsWith($env:X14T13_REPO, [System.StringComparison]::OrdinalIgnoreCase) }).Count
}
[System.IO.File]::WriteAllText($env:X14T13_RESPONSE, ([ordered]@{ proof = $proof; cases = $result } | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
'@

        function Invoke-ChildPwsh {
            param([Parameter(Mandatory)][string[]]$ArgumentList, [hashtable]$Environment = @{})
            $start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
            foreach ($item in $ArgumentList) { $start.ArgumentList.Add($item) }
            $start.Environment['PSModulePath'] = $script:EmptyModuleDirectory
            $start.Environment['NO_COLOR'] = '1'
            foreach ($name in $Environment.Keys) { $start.Environment[$name] = [string]$Environment[$name] }
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $start.UseShellExecute = $false
            $process = [System.Diagnostics.Process]::Start($start)
            $output = $process.StandardOutput.ReadToEndAsync()
            $errorText = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(900000)) { $process.Kill($true); throw 'The child process did not end in 15 minutes.' }
            $process.WaitForExit()
            [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output.Result; Error = $errorText.Result }
        }

        $request = [ordered]@{
            script = $script:ScriptPath
            cases  = @($script:Case.Values | ForEach-Object { [ordered]@{ key = $_.Key; cwd = $_.Cwd; arguments = $_.Argument } })
        }
        $requestPath = Join-Path $script:Temp 'request.json'
        $responsePath = Join-Path $script:Temp 'response.json'
        [System.IO.File]::WriteAllText($requestPath, ($request | ConvertTo-Json -Depth 6), $script:Utf8)
        $script:Batch = Invoke-ChildPwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $script:ChildCommand) -Environment @{ X14T13_REQUEST = $requestPath; X14T13_RESPONSE = $responsePath; X14T13_REPO = $script:RepoRoot }
        $script:Response = if ([System.IO.File]::Exists($responsePath)) { ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($responsePath)) -AsHashtable } else { $null }
        $script:Run = if ($null -ne $script:Response) { $script:Response['cases'] } else { @{} }
        $script:Proof = if ($null -ne $script:Response) { $script:Response['proof'] } else { $null }

        function Get-Result {
            param([Parameter(Mandatory)][string]$Key)
            $run = $script:Run[$Key]
            if ($null -eq $run) { throw "The child process gave no answer for the case '$Key'. Output: $($script:Batch.Output) Error: $($script:Batch.Error)" }
            if ($run.ContainsKey('error')) { throw "The script failed in the case '$Key': $($run['error'])" }
            $run['count'] | Should -Be 1 -Because 'the script writes one result object'
            $run['result']
        }

        function Get-ExitCode {
            param([Parameter(Mandatory)][string]$Key)
            [int]$script:Run[$Key]['exitCode']
        }

        function Get-Row {
            # The rows of one check, as an array that stays an array when it holds one row.
            param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Check)
            , @($Result['Checks'] | Where-Object { $_['Check'] -ceq $Check })
        }

        function Get-OpenRow {
            # The first row that is not passed, or $null when every row passed.
            param([Parameter(Mandatory)][object]$Result)
            $Result['Checks'] | Where-Object { $_['Result'] -cne 'passed' } | Select-Object -First 1
        }

        function Get-RowText {
            param([AllowNull()][object]$Row)
            if ($null -eq $Row) { return 'every row passed' }
            '{0}/{1}' -f $Row['Check'], $Row['Reason']
        }

        function Get-ParityProblem {
            # '' when the result of the script agrees with Test-EvidenceBundle -RequireSigned -RequireAnchored for this case, else the first thing that differs: the verdict, the state of the export, the first
            # failure of the integrity in the words of the product, and the result of each seal (valid is passed, invalid is failed, none and failed are failed when the seal was asked for, external-unverified is not-checked).
            param([Parameter(Mandatory)][string]$Key)
            $official = $script:Official[$Key]
            $result = Get-Result -Key $Key
            $case = $script:Case[$Key]
            $problem = [System.Collections.Generic.List[string]]::new()
            if ([bool]$official.Valid -ne [bool]$result['Valid']) { $problem.Add("Valid: Test-EvidenceBundle says $($official.Valid), the script says $($result['Valid'])") }
            $isZero = (Get-ExitCode -Key $Key) -eq 0
            if ($isZero -ne [bool]$official.Valid) { $problem.Add("exit code $(Get-ExitCode -Key $Key) for Valid $($official.Valid)") }
            if ([string]$official.Export -cne [string]$result['Export']) { $problem.Add("Export: $($official.Export) and $($result['Export'])") }
            $integrity = $result['Checks'] | Where-Object { $_['Check'] -cin @('manifest', 'artifact-order', 'artifact', 'unlisted') -and $_['Result'] -cne 'passed' } | Select-Object -First 1
            if ($official.Integrity.State -ceq 'valid') { if ($null -ne $integrity) { $problem.Add('integrity: valid for Test-EvidenceBundle, ' + (Get-RowText -Row $integrity) + ' for the script') } }
            elseif ($null -eq $integrity -or ('{0}: {1}' -f $integrity['File'], $integrity['Reason']) -cne $official.Integrity.Detail) { $problem.Add('integrity: ' + $official.Integrity.Detail + ' for Test-EvidenceBundle, ' + (Get-RowText -Row $integrity) + ' for the script') }
            $asked = @{ signature = $case.Argument.ContainsKey('RequireSigned'); ledger = $case.Argument.ContainsKey('RequireAnchored') }
            foreach ($seal in @(@{ Check = 'signature'; State = [string]$official.Signature.State }, @{ Check = 'ledger'; State = [string]$official.Anchor.State })) {
                $expected = switch ($seal.State) {
                    'valid' { 'passed' }
                    'invalid' { 'failed' }
                    'external-unverified' { 'not-checked' }
                    default { if ($asked[$seal.Check]) { 'failed' } else { 'not-checked' } }
                }
                $actual = [string](Get-Row -Result $result -Check $seal.Check)[0]['Result']
                if ($actual -cne $expected) { $problem.Add("$($seal.Check): $($seal.State) for Test-EvidenceBundle ($expected expected), $actual for the script") }
            }
            $problem -join '; '
        }
    }

    AfterAll {
        if ($null -ne (Get-Variable -Name ChainPair -Scope Script -ErrorAction SilentlyContinue)) { Close-TestAuthority -Pair $script:ChainPair }
    }

    Context 'the child process' {
        It 'ended, read the request and answered every case' {
            $script:Response | Should -Not -BeNullOrEmpty -Because ('exit code ' + $script:Batch.ExitCode + ' ' + $script:Batch.Error)
            @($script:Run.Keys) | Should -HaveCount $script:Case.Count
            $script:Batch.ExitCode | Should -Be 0
        }

        It 'had an empty folder as its module path, found none of the commands of the evidence library and loaded no module of the repository' {
            $script:Proof['modulePath'] | Should -Match ([regex]::Escape($script:EmptyModuleDirectory))
            $script:Proof['forgeCommands'] | Should -Be 0
            $script:Proof['forgeModules'] | Should -Be 0
            $script:Proof['loadedRepo'] | Should -Be 0
        }

        It 'checked the drill that made the bundle: it is complete, signed and anchored' {
            $script:Summary.state | Should -BeExactly 'complete'
            (Test-EvidenceBundle -Path $script:Source -RequireSigned -RequireAnchored).Valid | Should -BeTrue
        }
    }

    Context 'the accepted bundle' {
        It 'is valid with the key and the certificate: every row passed, the exit code is 0 and Test-EvidenceBundle says the same' {
            $result = Get-Result -Key 'accepted'
            $result['Verdict'] | Should -BeExactly 'valid'
            $result['Valid'] | Should -BeTrue
            @($result['Checks'] | Where-Object { $_['Result'] -cne 'passed' } | ForEach-Object { Get-RowText -Row $_ }) | Should -HaveCount 0
            Get-ExitCode -Key 'accepted' | Should -Be 0
            Get-ParityProblem -Key 'accepted' | Should -BeExactly ''
            $script:Official['accepted'].Signature.State | Should -BeExactly 'valid'
            $script:Official['accepted'].Anchor.State | Should -BeExactly 'valid'
        }

        It 'names the checks in order, one row for each file, and the files that they are about' {
            $result = Get-Result -Key 'accepted'
            $row = @($result['Checks'])
            $artifact = @($script:BundleFile | Where-Object { $_ -cne 'bundle.json' })
            @($row | ForEach-Object { $_['Check'] }) | Should -Be (@('manifest', 'artifact-order') + @($artifact | ForEach-Object { 'artifact' }) + @('unlisted', 'signature', 'ledger'))
            @($row | Where-Object { $_['Check'] -ceq 'artifact' } | ForEach-Object { $_['File'] }) | Should -Be $artifact
            @($row | Where-Object { $_['Check'] -cin @('manifest', 'artifact-order') } | ForEach-Object { $_['File'] }) | Should -Be @('bundle.json', 'bundle.json')
            (Get-Row -Result $result -Check 'signature')[0]['File'] | Should -BeExactly 'seal/signature.json'
            (Get-Row -Result $result -Check 'ledger')[0]['File'] | Should -BeExactly 'seal/ledger.json'
            @($row | ForEach-Object { $_['Reason'] } | Select-Object -Unique) | Should -Be @('verified')
        }

        It 'reports the state of the export and the SHA-256 of bundle.json as Test-EvidenceBundle and the file do' {
            $result = Get-Result -Key 'accepted'
            $result['Export'] | Should -BeExactly $script:Official['accepted'].Export
            $result['BundleSha256'] | Should -BeExactly (Get-EvidenceHash -Path (Join-Path $script:Case['accepted'].Directory 'bundle.json'))
        }

        It 'takes the key and the certificate as <Label>' -ForEach @(
            @{ Label = 'text (PEM, and the key as PEM too)'; Key = 'input-text' }
            @{ Label = 'base64 (the key as the base64 of its SubjectPublicKeyInfo)'; Key = 'input-base64' }
            @{ Label = 'files, with the path of bundle.json for the bundle'; Key = 'input-bundle-json' }
            @{ Label = 'relative paths, from the folder where the script runs'; Key = 'input-relative' }
        ) {
            (Get-Result -Key $Key)['Verdict'] | Should -BeExactly 'valid'
            Get-ExitCode -Key $Key | Should -Be 0
        }

        It 'does not ask for the seals when the switches are not given, and still passes them' {
            $result = Get-Result -Key 'no-switch'
            $result['Verdict'] | Should -BeExactly 'valid'
            Get-ParityProblem -Key 'no-switch' | Should -BeExactly ''
        }

        It 'does not take a file under seal/ for an unlisted file, as Test-EvidenceBundle does not' {
            $result = Get-Result -Key 'seal-extra-file'
            $result['Verdict'] | Should -BeExactly 'valid'
            Get-ParityProblem -Key 'seal-extra-file' | Should -BeExactly ''
        }

        It 'reads a chain of the ledger with one more endorsing certificate between the node and the identity certificate as valid' {
            $result = Get-Result -Key 'ledger-chain-valid'
            $result['Verdict'] | Should -BeExactly 'valid'
            (Get-Row -Result $result -Check 'ledger')[0]['Result'] | Should -BeExactly 'passed'
            Get-ParityProblem -Key 'ledger-chain-valid' | Should -BeExactly ''
        }
    }

    Context 'every tamper of bundle.json (the cases of EvidenceBundle.Verify.Tests.ps1)' {
        It 'finds <Label>: invalid, first failure <Reason>, the same as Test-EvidenceBundle' -ForEach $script:ManifestTamper {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'invalid'
            $result['Valid'] | Should -BeFalse
            Get-ExitCode -Key $Key | Should -Be 1
            (Get-OpenRow -Result $result)['Reason'] | Should -BeExactly $Reason
            $script:Official[$Key].Integrity.Detail | Should -Match (': ' + [regex]::Escape($Reason) + '\z')
            Get-ParityProblem -Key $Key | Should -BeExactly ''
        }
    }

    Context 'a change of one byte, and the files around bundle.json' {
        It 'finds a flipped byte in the files that the bundle always has: <Name>' -ForEach @(
            @{ Name = 'bundle.json' }
            @{ Name = 'cloudevents.ndjson' }
            @{ Name = 'oscal/assessment-results.json' }
            @{ Name = 'report.html' }
            @{ Name = 'results/score-evidence-export.json' }
        ) {
            $result = Get-Result -Key ('flip:' + $Name)
            $result['Verdict'] | Should -BeExactly 'invalid'
            Get-ParityProblem -Key ('flip:' + $Name) | Should -BeExactly ''
        }

        It 'finds a flipped byte in each of the files that the bundle has, and names the file when it is an artifact' {
            $script:BundleFile.Count | Should -BeGreaterThan 8
            foreach ($file in $script:BundleFile) {
                $key = 'flip:' + $file
                $result = Get-Result -Key $key
                $result['Verdict'] | Should -BeExactly 'invalid' -Because $file
                Get-ParityProblem -Key $key | Should -BeExactly '' -Because $file
                if ($file -cne 'bundle.json') {
                    $open = Get-OpenRow -Result $result
                    '{0}/{1}/{2}' -f $open['Check'], $open['Reason'], $open['File'] | Should -BeExactly "artifact/hash-mismatch/$file"
                }
            }
        }

        It 'finds <Label> (<Open>) and names <File>' -ForEach $script:FileCase {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'invalid'
            $firstOpen = Get-OpenRow -Result $result
            Get-RowText -Row $firstOpen | Should -BeExactly $Open
            $firstOpen['File'] | Should -BeExactly $File
            Get-ParityProblem -Key $Key | Should -BeExactly ''
        }

        It 'does not repeat a name that is no plain path' {
            $text = ConvertTo-Json -InputObject (Get-Result -Key 'unlisted-odd') -Depth 6
            $text | Should -Not -Match 'zz-marker-7f3a'
        }

        It 'says bundle-not-found for what the path does not name, and checks nothing else: <Label>' -ForEach @(
            @{ Label = 'a file with another name'; Key = 'other-path-file'; Reason = 'not-a-bundle' }
            @{ Label = 'a path that is not there'; Key = 'path-missing'; Reason = 'missing' }
        ) {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'invalid'
            $open = Get-OpenRow -Result $result
            Get-RowText -Row $open | Should -BeExactly "manifest/$Reason"
            @($result['Checks'] | Where-Object { $_['Result'] -ceq 'not-checked' } | ForEach-Object { $_['Reason'] } | Select-Object -Unique) | Should -Be @('no-bundle')
            $result['BundleSha256'] | Should -BeNullOrEmpty
            $result['Export'] | Should -BeExactly 'unknown'
            $script:Official[$Key].Valid | Should -BeFalse
            $script:Official[$Key].Integrity.Detail | Should -BeExactly "bundle.json: $Reason"
            $script:Official[$Key].Export | Should -BeExactly 'unknown'
        }
    }

    Context 'the detached signature' {
        It 'finds <Label> (<Open>)' -ForEach $script:SignatureCase {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'invalid'
            Get-ExitCode -Key $Key | Should -Be 1
            Get-RowText -Row (Get-OpenRow -Result $result) | Should -BeExactly $Open
            (Get-Row -Result $result -Check 'signature')[0]['Result'] | Should -BeExactly 'failed'
            Get-ParityProblem -Key $Key | Should -BeExactly ''
        }

        It 'leaves the other checks alone when only the signature is changed' {
            $result = Get-Result -Key 'sig-bytes'
            @($result['Checks'] | Where-Object { $_['Check'] -cne 'signature' -and $_['Result'] -cne 'passed' }) | Should -HaveCount 0
        }

        It 'does not take the key of the sidecar for the key of the auditor: a bundle signed again by someone else is not-checked without a key, never passed, although it verifies against its own key' {
            $unpinned = Test-EvidenceBundle -Path $script:Case['sig-forged'].Directory -RequireSigned
            $unpinned.Signature.State | Should -BeExactly 'valid-unpinned'
            $result = Get-Result -Key 'forged-no-key'
            $row = (Get-Row -Result $result -Check 'signature')[0]
            $row['Result'] | Should -BeExactly 'not-checked'
            $row['Reason'] | Should -BeExactly 'public-key-not-given'
            $result['Verdict'] | Should -BeExactly 'not-verified'
            Get-ExitCode -Key 'forged-no-key' | Should -Be 2
        }

        It 'still fails a damaged signature when no key is given' {
            $result = Get-Result -Key 'damaged-signature-no-key'
            $result['Verdict'] | Should -BeExactly 'invalid'
            Get-RowText -Row (Get-OpenRow -Result $result) | Should -BeExactly 'signature/signature'
        }

        It 'does not pass a sigstore attestation, which this script cannot verify, and checks the file that it names' {
            $result = Get-Result -Key 'attestation-ok'
            $row = (Get-Row -Result $result -Check 'signature')[0]
            $row['Result'] | Should -BeExactly 'not-checked'
            $row['Reason'] | Should -BeExactly 'external-unverified'
            $result['Verdict'] | Should -BeExactly 'not-verified'
            $script:Official['attestation-ok'].Signature.State | Should -BeExactly 'external-unverified'
            Get-ParityProblem -Key 'attestation-ok' | Should -BeExactly ''
        }
    }

    Context 'the ledger anchor' {
        It 'finds <Label> (<Open>)' -ForEach $script:LedgerCase {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'invalid'
            Get-ExitCode -Key $Key | Should -Be 1
            Get-RowText -Row (Get-OpenRow -Result $result) | Should -BeExactly $Open
            (Get-Row -Result $result -Check 'ledger')[0]['Result'] | Should -BeExactly 'failed'
            if (-not $Stricter) { Get-ParityProblem -Key $Key | Should -BeExactly '' }
        }

        It 'is stricter than Test-EvidenceBundle in one case: a receipt of the hash of this bundle that was written for another drill' {
            $official = $script:Official['ledger-entry-other-drill']
            $official.Anchor.State | Should -BeExactly 'valid'
            $official.Valid | Should -BeTrue
            $result = Get-Result -Key 'ledger-entry-other-drill'
            $result['Valid'] | Should -BeFalse
            (Get-Row -Result $result -Check 'ledger')[0]['Reason'] | Should -BeExactly 'drill-mismatch'
            (Get-Row -Result $result -Check 'signature')[0]['Result'] | Should -BeExactly 'passed'
        }

        It 'does not let a character that a culture-aware comparison ignores stand for no character: <Label> (<Open>)' -ForEach @(
            @{ Key = 'soft-hyphen-state'; Label = 'a state written with a soft hyphen inside'; Open = 'ledger/state-invalid' }
            @{ Key = 'zero-width-drill'; Label = 'a drill id with a zero-width space behind it'; Open = 'ledger/drill-mismatch' }
            @{ Key = 'zero-width-collection'; Label = 'a collection id with a zero-width space behind it'; Open = 'ledger/receipt-collection-id-mismatch' }
        ) {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'invalid'
            Get-ExitCode -Key $Key | Should -Be 1
            Get-RowText -Row (Get-OpenRow -Result $result) | Should -BeExactly $Open
        }

        It 'does not take the certificate in the sidecar for the certificate of the ledger: an anchor by a ledger of someone else is not-checked without a certificate, never passed, although it verifies against its own certificate' {
            $unpinned = Test-EvidenceBundle -Path $script:Case['ledger-forged-authority'].Directory -RequireAnchored
            $unpinned.Anchor.State | Should -BeExactly 'valid-unpinned'
            $result = Get-Result -Key 'forged-no-cert'
            $row = (Get-Row -Result $result -Check 'ledger')[0]
            $row['Result'] | Should -BeExactly 'not-checked'
            $row['Reason'] | Should -BeExactly 'ledger-certificate-not-given'
            $result['Verdict'] | Should -BeExactly 'not-verified'
        }

        It 'still fails a damaged receipt when no certificate is given' {
            $result = Get-Result -Key 'damaged-receipt-no-cert'
            $result['Verdict'] | Should -BeExactly 'invalid'
            Get-RowText -Row (Get-OpenRow -Result $result) | Should -BeExactly 'ledger/receipt-signature-invalid'
        }

        It 'reads a pending or a failed sidecar as not-checked, and as failed only when the anchor is asked for' -ForEach @(
            @{ Key = 'pending-open'; Strict = 'ledger-pending'; Reason = 'pending' }
            @{ Key = 'failed-open'; Strict = 'ledger-failed'; Reason = 'LedgerForbidden' }
        ) {
            $anchorOpen = Get-Result -Key $Key
            $row = (Get-Row -Result $anchorOpen -Check 'ledger')[0]
            $row['Result'] | Should -BeExactly 'not-checked'
            $row['Reason'] | Should -BeExactly $Reason
            $anchorOpen['Verdict'] | Should -BeExactly 'not-verified'
            Get-ExitCode -Key $Key | Should -Be 2
            (Get-Row -Result (Get-Result -Key $Strict) -Check 'ledger')[0]['Result'] | Should -BeExactly 'failed'
            $script:Official[$Key].Anchor.State | Should -BeExactly 'failed'
            $script:Official[$Key].Valid | Should -BeTrue
        }
    }

    Context 'what is not checked is not a pass' {
        It 'reads not-verified, with exit code 2, when the key, the certificate or both are not given, and names what is missing' -ForEach @(
            @{ Key = 'no-key'; Open = 'signature/public-key-not-given'; Rows = @('signature') }
            @{ Key = 'no-cert'; Open = 'ledger/ledger-certificate-not-given'; Rows = @('ledger') }
            @{ Key = 'no-key-no-cert'; Open = 'signature/public-key-not-given'; Rows = @('signature', 'ledger') }
        ) {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'not-verified'
            $result['Valid'] | Should -BeFalse
            Get-ExitCode -Key $Key | Should -Be 2
            Get-RowText -Row (Get-OpenRow -Result $result) | Should -BeExactly $Open
            @($result['Checks'] | Where-Object { $_['Result'] -ceq 'not-checked' } | ForEach-Object { $_['Check'] }) | Should -Be $Rows
            @($result['Checks'] | Where-Object { $_['Result'] -ceq 'failed' }) | Should -HaveCount 0
        }

        It 'reads a key or a certificate that cannot be read as not-checked too, and a private key block is never taken for a public key' -ForEach @(
            @{ Key = 'garbage'; Rows = @('signature/public-key-invalid', 'ledger/ledger-certificate-invalid') }
            @{ Key = 'private-key'; Rows = @('signature/public-key-invalid') }
        ) {
            $result = Get-Result -Key $Key
            $result['Verdict'] | Should -BeExactly 'not-verified'
            Get-ExitCode -Key $Key | Should -Be 2
            @($result['Checks'] | Where-Object { $_['Result'] -ceq 'not-checked' } | ForEach-Object { Get-RowText -Row $_ }) | Should -Be $Rows
        }

        It 'reads a bundle without seals as not-checked, as failed when the seal is asked for, and says no-sidecar' -ForEach @(
            @{ Key = 'no-seal'; Failed = @(); Parity = $false }
            @{ Key = 'no-seal-signed'; Failed = @('signature'); Parity = $true }
            @{ Key = 'no-seal-anchored'; Failed = @('ledger'); Parity = $true }
        ) {
            $result = Get-Result -Key $Key
            @($result['Checks'] | Where-Object { $_['Result'] -ceq 'failed' } | ForEach-Object { $_['Check'] }) | Should -Be $Failed
            @($result['Checks'] | Where-Object { $_['Check'] -cin @('signature', 'ledger') } | ForEach-Object { $_['Reason'] } | Select-Object -Unique) | Should -Be @('no-sidecar')
            $result['Verdict'] | Should -BeExactly $(if ($Failed.Count -gt 0) { 'invalid' } else { 'not-verified' })
            if ($Parity) { Get-ParityProblem -Key $Key | Should -BeExactly '' }
            else {
                # Without the switches the product calls a bundle with no seal valid, and the script does not: nothing about its authenticity was checked.
                $script:Official[$Key].Valid | Should -BeTrue
                $result['Valid'] | Should -BeFalse
            }
        }

        It 'differs from Test-EvidenceBundle where it must: the same bundle without key and certificate is valid-unpinned for the product and not-verified for the script' {
            $official = Test-EvidenceBundle -Path $script:Case['no-key-no-cert'].Directory -RequireSigned -RequireAnchored
            $official.Valid | Should -BeTrue
            $official.Signature.State | Should -BeExactly 'valid-unpinned'
            $official.Anchor.State | Should -BeExactly 'valid-unpinned'
            (Get-Result -Key 'no-key-no-cert')['Valid'] | Should -BeFalse
        }

        It 'answers with the same words in every row: a result has no row with a result that is not passed, failed or not-checked' {
            foreach ($key in $script:Case.Keys) {
                $result = Get-Result -Key $key
                @($result['Checks'] | Where-Object { $_['Result'] -cnotin @('passed', 'failed', 'not-checked') }) | Should -HaveCount 0 -Because $key
                $result['Verdict'] | Should -BeIn @('valid', 'invalid', 'not-verified') -Because $key
                $expectedCode = switch ($result['Verdict']) { 'valid' { 0 } 'invalid' { 1 } default { 2 } }
                Get-ExitCode -Key $key | Should -Be $expectedCode -Because $key
                $result['Valid'] | Should -Be ($result['Verdict'] -ceq 'valid') -Because $key
                $failed = @($result['Checks'] | Where-Object { $_['Result'] -ceq 'failed' })
                $open = @($result['Checks'] | Where-Object { $_['Result'] -ceq 'not-checked' })
                if ($failed.Count -gt 0) { $result['Verdict'] | Should -BeExactly 'invalid' -Because $key }
                elseif ($open.Count -gt 0) { $result['Verdict'] | Should -BeExactly 'not-verified' -Because $key }
                else { $result['Verdict'] | Should -BeExactly 'valid' -Because $key }
            }
        }
    }

    Context 'the exit code that a process shows, from pwsh -File' {
        It 'is <Code> for <Label>' -ForEach @(
            @{ Label = 'a bundle that is valid'; Code = 0; Case = 'accepted' }
            @{ Label = 'a bundle with a changed byte'; Code = 1; Case = 'flip:report.html' }
            @{ Label = 'a bundle without the key'; Code = 2; Case = 'no-key' }
        ) {
            $argument = $script:Case[$Case].Argument
            $list = @('-NoProfile', '-NonInteractive', '-File', $script:ScriptPath, '-Path', $argument['Path'])
            if ($argument.ContainsKey('PublicKey')) { $list += @('-PublicKey', $argument['PublicKey']) }
            if ($argument.ContainsKey('LedgerCertificate')) { $list += @('-LedgerCertificate', $argument['LedgerCertificate']) }
            if ($argument.ContainsKey('RequireSigned')) { $list += '-RequireSigned' }
            if ($argument.ContainsKey('RequireAnchored')) { $list += '-RequireAnchored' }
            $run = Invoke-ChildPwsh -ArgumentList $list
            $run.ExitCode | Should -Be $Code
            $run.Error | Should -BeNullOrEmpty
            $run.Output | Should -Match 'Verdict\s+:'
        }
    }
}
