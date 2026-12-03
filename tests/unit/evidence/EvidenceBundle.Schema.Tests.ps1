#Requires -Version 7.4
#Requires -Modules Pester

# evidence-bundle.schema.json, the evidence-bundle schema of bundle.json and (in $defs) of the two detached seal files. The valid and invalid fixtures are under
# tests/evidence/fixtures/bundle/schema (one edit each, typed from the contract); every invalid fixture is also repaired by its one edit and must then be valid, so that it fails for the intended reason only.
# Part of the EvidenceBundle suite: EvidenceBundle.Tests.ps1 (the writer), EvidenceBundle.Verify.Tests.ps1 (the verifier) and EvidenceBundle.Common.Tests.ps1 (paths and the content guard) are its other files.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:ValidFixture = @(
        @{ Kind = 'bundle'; File = 'bundle-minimal.json' }
        @{ Kind = 'bundle'; File = 'bundle-full.json' }
        @{ Kind = 'signature'; File = 'signature-keyvault.json' }
        @{ Kind = 'signature'; File = 'signature-sigstore.json' }
        @{ Kind = 'ledger'; File = 'ledger-anchored.json' }
        @{ Kind = 'ledger'; File = 'ledger-pending.json' }
        @{ Kind = 'ledger'; File = 'ledger-pending-transaction.json' }
        @{ Kind = 'ledger'; File = 'ledger-failed.json' }
    )
    # The invalid fixtures, each with the one edit that repairs it (the edit is in BeforeAll under the same name).
    $script:InvalidFixture = @(
        @{ Kind = 'bundle'; File = 'bundle-seal-property.json'; Why = 'a seal property inside bundle.json' }
        @{ Kind = 'bundle'; File = 'bundle-signature-property.json'; Why = 'a signature property inside bundle.json' }
        @{ Kind = 'bundle'; File = 'bundle-uppercase-hash.json'; Why = 'an uppercase hash' }
        @{ Kind = 'bundle'; File = 'bundle-extra-property.json'; Why = 'an extra property' }
        @{ Kind = 'bundle'; File = 'bundle-path-dotdot.json'; Why = 'an artifact path with ..' }
        @{ Kind = 'bundle'; File = 'bundle-path-absolute.json'; Why = 'an absolute artifact path' }
        @{ Kind = 'bundle'; File = 'bundle-path-drive.json'; Why = 'an artifact path with a drive letter' }
        @{ Kind = 'bundle'; File = 'bundle-path-extension.json'; Why = 'an artifact path with another extension' }
        @{ Kind = 'ledger'; File = 'ledger-anchored-no-receipt.json'; Why = 'an anchored ledger sidecar without a receipt' }
        @{ Kind = 'ledger'; File = 'ledger-pending-with-receipt.json'; Why = 'a pending ledger sidecar that holds a receipt' }
        @{ Kind = 'ledger'; File = 'ledger-pending-no-entry.json'; Why = 'a pending ledger sidecar without its entry' }
        @{ Kind = 'ledger'; File = 'ledger-pending-no-tags.json'; Why = 'a pending ledger sidecar without its tags' }
        @{ Kind = 'signature'; File = 'signature-sigstore-with-signature.json'; Why = 'a sigstore signature sidecar with a signature property' }
    )
    # The artifact path table is shared with the writer tests (Get-ArtifactPathCase of EvidenceBundle.Support.ps1): the schema pattern and the path rule of New-EvidenceBundle must judge every row alike.
    $script:PathCase = @(Get-ArtifactPathCase)
    # A named edit of a full bundle that must make it invalid (the edit is in BeforeAll under the same case name).
    $script:BundleInvalidCase = @(
        @{ Case = 'no-schema-version'; Label = 'schemaVersion is missing' }
        @{ Case = 'schema-version-2'; Label = 'schemaVersion is 2.0' }
        @{ Case = 'no-run'; Label = 'run is missing' }
        @{ Case = 'no-measurements'; Label = 'measurements is missing' }
        @{ Case = 'no-coverage'; Label = 'coverage is missing' }
        @{ Case = 'no-mappings'; Label = 'mappings is missing' }
        @{ Case = 'no-export'; Label = 'export is missing' }
        @{ Case = 'no-artifacts'; Label = 'artifacts is missing' }
        @{ Case = 'no-integrity'; Label = 'integrity is missing' }
        @{ Case = 'integrity-sha1'; Label = 'integrity.algorithm is SHA-1' }
        @{ Case = 'integrity-extra'; Label = 'integrity holds another member' }
        @{ Case = 'run-extra'; Label = 'run holds another member' }
        @{ Case = 'run-cell-type'; Label = 'run.cellType is not a CELL type' }
        @{ Case = 'run-id-upper'; Label = 'run.id has an upper case letter' }
        @{ Case = 'run-id-long'; Label = 'run.id has 41 characters' }
        @{ Case = 'run-time-no-zone'; Label = 'run.startedAt has no zone' }
        @{ Case = 'run-manifest-empty'; Label = 'run.manifestName is empty' }
        @{ Case = 'run-manifest-control'; Label = 'run.manifestName holds a control character' }
        @{ Case = 'measurement-extra'; Label = 'a measurement holds another member' }
        @{ Case = 'measurement-no-unit'; Label = 'a measurement has no unit' }
        @{ Case = 'measurement-source'; Label = 'a measurement source is not platform, forge-timer or in-guest' }
        @{ Case = 'measurement-name'; Label = 'a measurement name has no dot' }
        @{ Case = 'measurement-module'; Label = 'a measurement module is not a token' }
        @{ Case = 'measurement-value'; Label = 'a measurement value is a boolean' }
        @{ Case = 'coverage-extra'; Label = 'coverage holds an aggregate state' }
        @{ Case = 'coverage-no-reason'; Label = 'an unavailable module has no reason' }
        @{ Case = 'coverage-complete-half'; Label = 'a complete module has a fraction of 0.5' }
        @{ Case = 'coverage-stage'; Label = 'a coverage stage is not a stage' }
        @{ Case = 'coverage-fraction'; Label = 'a coverage fraction is above 1' }
        @{ Case = 'export-state'; Label = 'export.state is unknown' }
        @{ Case = 'export-channel'; Label = 'export.channel is another channel' }
        @{ Case = 'export-no-tables'; Label = 'export has no tables' }
        @{ Case = 'export-extra'; Label = 'export holds another member' }
        @{ Case = 'artifact-extra'; Label = 'an artifact holds another member' }
        @{ Case = 'artifact-bytes-negative'; Label = 'an artifact has negative bytes' }
        @{ Case = 'artifact-bytes-large'; Label = 'an artifact is one byte above 1 MiB' }
        @{ Case = 'artifact-bytes-fraction'; Label = 'an artifact has a fractional byte count' }
        @{ Case = 'artifact-short-hash'; Label = 'an artifact hash has 63 characters' }
        @{ Case = 'artifact-hash-trailing'; Label = 'an artifact hash has a trailing line feed' }
        @{ Case = 'mapping-extra'; Label = 'a mapping holds another member' }
        @{ Case = 'mapping-review'; Label = 'a control review status is not unreviewed or reviewed' }
        @{ Case = 'mapping-url-query'; Label = 'a mapping source url carries a query' }
        @{ Case = 'mapping-url-http'; Label = 'a mapping source url is not https' }
        @{ Case = 'mapping-retrieved'; Label = 'a mapping source retrievedOn is not a date' }
        @{ Case = 'mapping-evidence-ref'; Label = 'a control evidence ref is not an artifact path' }
        @{ Case = 'mapping-microsoft'; Label = 'microsoftSource is a string' }
        @{ Case = 'measured-no-t0'; Label = 'measured has no t0' }
        @{ Case = 'measured-t0'; Label = 'measured.t0 has no Z' }
        @{ Case = 'measured-extra'; Label = 'measured holds another member' }
        @{ Case = 'score-overall'; Label = 'score.overall is above 100' }
        @{ Case = 'score-grade'; Label = 'score.grade is not a grade' }
        @{ Case = 'score-version'; Label = 'score.scoreVersion is 1.0' }
        @{ Case = 'score-result'; Label = 'score.overallResult is not a verdict' }
        @{ Case = 'score-health'; Label = 'a health value is above 1' }
        @{ Case = 'score-extra'; Label = 'score holds another member' }
        @{ Case = 'ledger-reference'; Label = 'bundle.json holds a ledger reference' }
        @{ Case = 'attestation'; Label = 'bundle.json holds an attestation' }
    )
    $script:SignatureInvalidCase = @(
        @{ Case = 'provider'; Label = 'provider is another provider' }
        @{ Case = 'schema'; Label = 'schema is another version' }
        @{ Case = 'subject-path'; Label = 'subject.path is not bundle.json' }
        @{ Case = 'subject-bytes-zero'; Label = 'subject.bytes is 0' }
        @{ Case = 'no-signed-at'; Label = 'signedAt is missing' }
        @{ Case = 'no-export-verified'; Label = 'exportVerifiedAt is missing' }
        @{ Case = 'algorithm'; Label = 'algorithm is ES384' }
        @{ Case = 'digest-algorithm'; Label = 'digestAlgorithm is SHA-1' }
        @{ Case = 'signature-short'; Label = 'the signature is not 64 bytes of base64' }
        @{ Case = 'signature-url'; Label = 'the signature is base64url' }
        @{ Case = 'no-key'; Label = 'a keyvault sidecar has no key' }
        @{ Case = 'no-signature'; Label = 'a keyvault sidecar has no signature' }
        @{ Case = 'thumbprint-upper'; Label = 'the thumbprint is uppercase' }
        @{ Case = 'key-extra'; Label = 'the key holds another member' }
        @{ Case = 'keyvault-attestation'; Label = 'a keyvault sidecar holds an attestation' }
        @{ Case = 'extra'; Label = 'the sidecar holds another member' }
    )
    $script:SigstoreInvalidCase = @(
        @{ Case = 'sigstore-no-attestation'; Label = 'a sigstore sidecar has no attestation' }
        @{ Case = 'sigstore-key'; Label = 'a sigstore sidecar holds a key' }
        @{ Case = 'sigstore-algorithm'; Label = 'a sigstore sidecar holds an algorithm' }
        @{ Case = 'sigstore-digest'; Label = 'a sigstore sidecar holds a digestAlgorithm' }
        @{ Case = 'sigstore-attestation-path'; Label = 'the attestation path is another path' }
    )
    $script:LedgerInvalidCase = @(
        @{ Case = 'state'; Label = 'state is another state' }
        @{ Case = 'schema'; Label = 'schema is another version' }
        @{ Case = 'anchored-no-transaction'; Label = 'an anchored sidecar has no transactionId' }
        @{ Case = 'anchored-no-tags'; Label = 'an anchored sidecar has no tags' }
        @{ Case = 'anchored-no-entry'; Label = 'an anchored sidecar has no entry' }
        @{ Case = 'anchored-no-certificate'; Label = 'an anchored sidecar has no serviceCertificatePem' }
        @{ Case = 'anchored-no-anchored-at'; Label = 'an anchored sidecar has no anchoredAt' }
        @{ Case = 'anchored-error'; Label = 'an anchored sidecar holds an error' }
        @{ Case = 'pending-anchored-at'; Label = 'a pending sidecar holds anchoredAt' }
        @{ Case = 'pending-certificate'; Label = 'a pending sidecar holds a service certificate' }
        @{ Case = 'pending-error'; Label = 'a pending sidecar holds an error' }
        @{ Case = 'pending-no-created-at'; Label = 'a pending sidecar has no createdAt' }
        @{ Case = 'failed-no-error'; Label = 'a failed sidecar has no error' }
        @{ Case = 'failed-receipt'; Label = 'a failed sidecar holds a receipt' }
        @{ Case = 'failed-anchored-at'; Label = 'a failed sidecar holds anchoredAt' }
        @{ Case = 'tags-six'; Label = 'six tags' }
        @{ Case = 'tags-empty'; Label = 'no tag in the list' }
        @{ Case = 'tag-character'; Label = 'a tag with a space' }
        @{ Case = 'tag-long'; Label = 'a tag of 64 characters' }
        @{ Case = 'api-preview'; Label = 'a preview api version' }
        @{ Case = 'transaction-id'; Label = 'a transaction id that is not two numbers' }
        @{ Case = 'ledger-name'; Label = 'a ledger name of one character' }
        @{ Case = 'collection-long'; Label = 'a collection id of 257 characters' }
        @{ Case = 'subject-hash'; Label = 'an uppercase subject hash' }
        @{ Case = 'certificate'; Label = 'a service certificate that is not a PEM certificate' }
        @{ Case = 'error-extra'; Label = 'the error holds another member' }
        @{ Case = 'extra'; Label = 'the sidecar holds another member' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:WasLoaded = [bool](Get-Module -Name EvidenceCommon -All -ErrorAction SilentlyContinue)
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceCommon.psm1')
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'evidence-bundle.schema.json'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'schema'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    $script:Schema = Read-EvidenceJson -Json $script:SchemaText

    # A sidecar is validated through a schema whose root is a $ref to its $defs entry: Test-Json resolves local references only.
    $script:SchemaCache = @{}
    function Get-SchemaTextFor {
        param([Parameter(Mandatory)][string]$Kind)
        if ($Kind -ceq 'bundle') { return $script:SchemaText }
        if ($script:SchemaCache.ContainsKey($Kind)) { return $script:SchemaCache[$Kind] }
        $definition = if ($Kind -ceq 'signature') { 'signatureSidecar' } else { 'ledgerSidecar' }
        $wrapper = [ordered]@{ '$schema' = $script:Schema['$schema']; '$id' = 'https://example.invalid/evidence-bundle-wrapper.schema.json'; '$defs' = $script:Schema['$defs']; '$ref' = ('#/$defs/' + $definition) }
        $script:SchemaCache[$Kind] = ConvertTo-CanonicalJson -InputObject $wrapper
        $script:SchemaCache[$Kind]
    }

    function Test-Document {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Json)
        [bool](Test-Json -Json $Json -Schema (Get-SchemaTextFor -Kind $Kind) -ErrorAction SilentlyContinue)
    }

    function Read-Fixture {
        param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$File)
        Read-EvidenceJson -Path (Join-Path (Join-Path $script:FixtureRoot $Folder) $File)
    }

    # One fixture, edited and written as canonical text: the edit is a script block that gets the document; without one the fixture is only re-written as canonical text.
    function Edit-Fixture {
        param([Parameter(Mandatory)][string]$File, [scriptblock]$Edit)
        $document = Read-Fixture -Folder 'valid' -File $File
        if ($null -ne $Edit) { & $Edit $document }
        ConvertTo-CanonicalJson -InputObject $document
    }

    $script:Repair = @{
        'bundle-seal-property.json'               = { param($d) $d.Remove('seal') }
        'bundle-signature-property.json'          = { param($d) $d.Remove('signature') }
        'bundle-uppercase-hash.json'              = { param($d) $d['artifacts'][0]['sha256'] = ([string]$d['artifacts'][0]['sha256']).ToLowerInvariant() }
        'bundle-extra-property.json'              = { param($d) $d.Remove('extra') }
        'bundle-path-dotdot.json'                 = { param($d) $d['artifacts'][0]['path'] = 'report.html' }
        'bundle-path-absolute.json'               = { param($d) $d['artifacts'][0]['path'] = 'results/stage-2.json' }
        'bundle-path-drive.json'                  = { param($d) $d['artifacts'][0]['path'] = 'results/stage-2.json' }
        'bundle-path-extension.json'              = { param($d) $d['artifacts'][0]['path'] = 'results/stage-2.json' }
        'ledger-anchored-no-receipt.json'         = { param($d) $d['receipt'] = [ordered]@{ cert = 'synthetic' } }
        'ledger-pending-with-receipt.json'        = { param($d) $d.Remove('receipt') }
        'ledger-pending-no-entry.json'            = { param($d) $d['entry'] = [ordered]@{ schema = 'forge.evidence-anchor/1' } }
        'ledger-pending-no-tags.json'             = { param($d) $d['tags'] = @('drill-drill-synthetic-0001') }
        'signature-sigstore-with-signature.json'  = { param($d) $d.Remove('signature') }
    }

    $script:BundleEdit = @{
        'no-schema-version'       = { param($d) $d.Remove('schemaVersion') }
        'schema-version-2'        = { param($d) $d['schemaVersion'] = '2.0' }
        'no-run'                  = { param($d) $d.Remove('run') }
        'no-measurements'         = { param($d) $d.Remove('measurements') }
        'no-coverage'             = { param($d) $d.Remove('coverage') }
        'no-mappings'             = { param($d) $d.Remove('mappings') }
        'no-export'               = { param($d) $d.Remove('export') }
        'no-artifacts'            = { param($d) $d.Remove('artifacts') }
        'no-integrity'            = { param($d) $d.Remove('integrity') }
        'integrity-sha1'          = { param($d) $d['integrity']['algorithm'] = 'SHA-1' }
        'integrity-extra'         = { param($d) $d['integrity']['extra'] = 1 }
        'run-extra'               = { param($d) $d['run']['extra'] = 1 }
        'run-cell-type'           = { param($d) $d['run']['cellType'] = 'other' }
        'run-id-upper'            = { param($d) $d['run']['id'] = 'Drill-1' }
        'run-id-long'             = { param($d) $d['run']['id'] = ('a' * 41) }
        'run-time-no-zone'        = { param($d) $d['run']['startedAt'] = '2026-10-20T10:00:00' }
        'run-manifest-empty'      = { param($d) $d['run']['manifestName'] = '' }
        'run-manifest-control'    = { param($d) $d['run']['manifestName'] = ('a' + [char]7 + 'b') }
        'measurement-extra'       = { param($d) $d['measurements'][0]['extra'] = 1 }
        'measurement-no-unit'     = { param($d) $d['measurements'][0].Remove('unit') }
        'measurement-source'      = { param($d) $d['measurements'][0]['source'] = 'guess' }
        'measurement-name'        = { param($d) $d['measurements'][0]['name'] = 'duration' }
        'measurement-module'      = { param($d) $d['measurements'][0]['module'] = 'Restore Provider' }
        'measurement-value'       = { param($d) $d['measurements'][0]['value'] = $true }
        'coverage-extra'          = { param($d) $d['coverage']['state'] = 'complete' }
        'coverage-no-reason'      = { param($d) $d['coverage']['modules'][1].Remove('reason') }
        'coverage-complete-half'  = { param($d) $d['coverage']['modules'][0]['fraction'] = 0.5 }
        'coverage-stage'          = { param($d) $d['coverage']['modules'][0]['stage'] = 'other' }
        'coverage-fraction'       = { param($d) $d['coverage']['modules'][1]['fraction'] = 1.5 }
        'export-state'            = { param($d) $d['export']['state'] = 'unknown' }
        'export-channel'          = { param($d) $d['export']['channel'] = 'queue' }
        'export-no-tables'        = { param($d) $d['export'].Remove('tables') }
        'export-extra'            = { param($d) $d['export']['extra'] = 1 }
        'artifact-extra'          = { param($d) $d['artifacts'][0]['extra'] = 1 }
        'artifact-bytes-negative' = { param($d) $d['artifacts'][0]['bytes'] = -1 }
        'artifact-bytes-large'    = { param($d) $d['artifacts'][0]['bytes'] = 1048577 }
        'artifact-bytes-fraction' = { param($d) $d['artifacts'][0]['bytes'] = 1.5 }
        'artifact-short-hash'     = { param($d) $d['artifacts'][0]['sha256'] = ('3' * 63) }
        'artifact-hash-trailing'  = { param($d) $d['artifacts'][0]['sha256'] = (('3' * 64) + "`n") }
        'mapping-extra'           = { param($d) $d['mappings'][0]['extra'] = 1 }
        'mapping-review'          = { param($d) $d['mappings'][0]['controls'][0]['reviewStatus'] = 'approved' }
        'mapping-url-query'       = { param($d) $d['mappings'][0]['sources'][0]['url'] = 'https://learn.microsoft.com/x?token=1' }
        'mapping-url-http'        = { param($d) $d['mappings'][0]['sources'][0]['url'] = 'http://learn.microsoft.com/x' }
        'mapping-retrieved'       = { param($d) $d['mappings'][0]['sources'][0]['retrievedOn'] = '20 October 2026' }
        'mapping-evidence-ref'    = { param($d) $d['mappings'][0]['controls'][0]['evidence'][0]['ref'] = '../secret.json' }
        'mapping-microsoft'       = { param($d) $d['mappings'][0]['microsoftSource'] = 'yes' }
        'measured-no-t0'          = { param($d) $d['measured'].Remove('t0') }
        'measured-t0'             = { param($d) $d['measured']['t0'] = '2026-10-20T10:05:00+02:00' }
        'measured-extra'          = { param($d) $d['measured']['extra'] = 1 }
        'score-overall'           = { param($d) $d['score']['overall'] = 100.5 }
        'score-grade'             = { param($d) $d['score']['grade'] = 'Great' }
        'score-version'           = { param($d) $d['score']['scoreVersion'] = '1.0' }
        'score-result'            = { param($d) $d['score']['overallResult'] = 'ok' }
        'score-health'            = { param($d) $d['score']['dataHealth'] = 1.1 }
        'score-extra'             = { param($d) $d['score']['extra'] = 1 }
        'ledger-reference'        = { param($d) $d['ledger'] = [ordered]@{ transactionId = '2.15' } }
        'attestation'             = { param($d) $d['attestation'] = [ordered]@{ path = 'seal/attestation.json' } }
    }

    $script:SignatureEdit = @{
        'provider'             = { param($d) $d['provider'] = 'other' }
        'schema'               = { param($d) $d['schema'] = 'forge.evidence-signature/2' }
        'subject-path'         = { param($d) $d['subject']['path'] = 'other.json' }
        'subject-bytes-zero'   = { param($d) $d['subject']['bytes'] = 0 }
        'no-signed-at'         = { param($d) $d.Remove('signedAt') }
        'no-export-verified'   = { param($d) $d.Remove('exportVerifiedAt') }
        'algorithm'            = { param($d) $d['algorithm'] = 'ES384' }
        'digest-algorithm'     = { param($d) $d['digestAlgorithm'] = 'SHA-1' }
        'signature-short'      = { param($d) $d['signature'] = 'AAECAw==' }
        'signature-url'        = { param($d) $d['signature'] = ($d['signature'] -replace '\+', '-' -replace '/', '_') -replace '^(.{20})', '$1-_' }
        'no-key'               = { param($d) $d.Remove('key') }
        'no-signature'         = { param($d) $d.Remove('signature') }
        'thumbprint-upper'     = { param($d) $d['key']['thumbprintSha256'] = ('A' * 64) }
        'key-extra'            = { param($d) $d['key']['extra'] = 1 }
        'keyvault-attestation' = { param($d) $d['attestation'] = [ordered]@{ path = 'seal/attestation.json'; sha256 = ('5' * 64); bytes = 10 } }
        'extra'                = { param($d) $d['extra'] = 1 }
    }

    $script:SigstoreEdit = @{
        'sigstore-no-attestation'   = { param($d) $d.Remove('attestation') }
        'sigstore-key'              = { param($d) $d['key'] = [ordered]@{ id = 'k'; version = 'v'; publicKey = 'c3ludGhldGlj'; thumbprintSha256 = ('4' * 64) } }
        'sigstore-algorithm'        = { param($d) $d['algorithm'] = 'ES256' }
        'sigstore-digest'           = { param($d) $d['digestAlgorithm'] = 'SHA-256' }
        'sigstore-attestation-path' = { param($d) $d['attestation']['path'] = 'seal/other.json' }
    }

    $script:LedgerEdit = @{
        'state'                    = { param($d) $d['state'] = 'unknown' }
        'schema'                   = { param($d) $d['schema'] = 'forge.evidence-ledger/2' }
        'anchored-no-transaction'  = { param($d) $d.Remove('transactionId') }
        'anchored-no-tags'         = { param($d) $d.Remove('tags') }
        'anchored-no-entry'        = { param($d) $d.Remove('entry') }
        'anchored-no-certificate'  = { param($d) $d.Remove('serviceCertificatePem') }
        'anchored-no-anchored-at'  = { param($d) $d.Remove('anchoredAt') }
        'anchored-error'           = { param($d) $d['error'] = [ordered]@{ code = 'x'; message = 'y' } }
        'pending-anchored-at'      = { param($d) $d['anchoredAt'] = '2026-10-20T10:52:00Z' }
        'pending-certificate'      = { param($d) $d['serviceCertificatePem'] = "-----BEGIN CERTIFICATE-----`nc3ludGhldGlj`n-----END CERTIFICATE-----`n" }
        'pending-error'            = { param($d) $d['error'] = [ordered]@{ code = 'x'; message = 'y' } }
        'pending-no-created-at'    = { param($d) $d.Remove('createdAt') }
        'failed-no-error'          = { param($d) $d.Remove('error') }
        'failed-receipt'           = { param($d) $d['receipt'] = [ordered]@{ cert = 'x' } }
        'failed-anchored-at'       = { param($d) $d['anchoredAt'] = '2026-10-20T10:52:00Z' }
        'tags-six'                 = { param($d) $d['tags'] = @('a', 'b', 'c', 'd', 'e', 'f') }
        'tags-empty'               = { param($d) $d['tags'] = @() }
        'tag-character'            = { param($d) $d['tags'] = @('a b') }
        'tag-long'                 = { param($d) $d['tags'] = @('a' * 64) }
        'api-preview'              = { param($d) $d['apiVersion'] = '2023-01-18-preview' }
        'transaction-id'           = { param($d) $d['transactionId'] = 'abc' }
        'ledger-name'              = { param($d) $d['ledger']['name'] = 'a' }
        'collection-long'          = { param($d) $d['ledger']['collectionId'] = ('c' * 257) }
        'subject-hash'             = { param($d) $d['subject']['sha256'] = ('A' * 64) }
        'certificate'              = { param($d) $d['serviceCertificatePem'] = 'not a certificate' }
        'error-extra'              = { param($d) $d['error']['extra'] = 1 }
        'extra'                    = { param($d) $d['extra'] = 1 }
    }
}

AfterAll {
    if (-not $script:WasLoaded) { Remove-Module -Name EvidenceCommon -ErrorAction SilentlyContinue }
}

Describe 'evidence-bundle.schema.json: the schema itself' {
    It 'is JSON Schema 2020-12' {
        $script:Schema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
    }

    It 'declares the $id, built from the path of the file itself, and no forge.azure.com or forge.microsoft.com identifier' {
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $script:SchemaPath).Replace('\', '/')
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/evidence-bundle.schema.json'
        $script:Schema['$id'] | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $relative)
        $script:SchemaText | Should -Not -Match 'forge\.(azure|microsoft)\.com'
    }

    It 'is a schema that Test-Json can read and that refuses what it must: an empty object, an array, a string and null' {
        (Test-Json -Json (Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'valid' 'bundle-minimal.json') -Raw) -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        foreach ($text in '{}', '[]', '"bundle"', 'null', '1') { (Test-Json -Json $text -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeFalse }
    }

    It 'lists exactly the members of bundle.json that the contract names, requires all but measured and score, and closes the object' {
        ((@($script:Schema['properties'].Keys)) -join ',') | Should -BeExactly 'schemaVersion,run,measurements,coverage,measured,score,mappings,export,artifacts,integrity'
        ((@($script:Schema['required'])) -join ',') | Should -BeExactly 'schemaVersion,run,measurements,coverage,mappings,export,artifacts,integrity'
        $script:Schema['additionalProperties'] | Should -BeFalse
        $script:Schema['properties'].Keys | Should -Not -Contain 'seal'
        $script:Schema['properties'].Keys | Should -Not -Contain 'signature'
        $script:Schema['properties'].Keys | Should -Not -Contain 'ledger'
    }

    It 'closes every object of bundle.json and of the two sidecars: additionalProperties is false' -ForEach @(
        @{ Name = 'run' }, @{ Name = 'measurement' }, @{ Name = 'moduleCoverage' }, @{ Name = 'measured' }, @{ Name = 'score' }, @{ Name = 'mapping' }, @{ Name = 'mappingSource' }, @{ Name = 'mappingControl' },
        @{ Name = 'exportState' }, @{ Name = 'artifact' }, @{ Name = 'sealSubject' }, @{ Name = 'signatureSidecar' }, @{ Name = 'ledgerSidecar' }
    ) {
        $script:Schema['$defs'][$Name]['additionalProperties'] | Should -BeFalse
    }

    It 'holds the two detached seal files in $defs: signatureSidecar for seal/signature.json and ledgerSidecar for seal/ledger.json' {
        $script:Schema['$defs'].Keys | Should -Contain 'signatureSidecar'
        $script:Schema['$defs'].Keys | Should -Contain 'ledgerSidecar'
        $script:Schema['$defs']['signatureSidecar']['properties']['schema']['const'] | Should -BeExactly 'forge.evidence-signature/1'
        $script:Schema['$defs']['ledgerSidecar']['properties']['schema']['const'] | Should -BeExactly 'forge.evidence-ledger/1'
    }
}

Describe 'evidence-bundle.schema.json: the fixtures' {
    It 'accepts the valid fixture <File> (<Kind>)' -ForEach $script:ValidFixture {
        $text = [System.IO.File]::ReadAllText((Join-Path (Join-Path $script:FixtureRoot 'valid') $File))
        (Test-Document -Kind $Kind -Json $text) | Should -BeTrue
    }

    It 'refuses the invalid fixture <File>: <Why>' -ForEach $script:InvalidFixture {
        $text = [System.IO.File]::ReadAllText((Join-Path (Join-Path $script:FixtureRoot 'invalid') $File))
        (Test-Document -Kind $Kind -Json $text) | Should -BeFalse
    }

    It 'accepts the invalid fixture <File> once its one edit is made (<Why>): it fails for that reason only' -ForEach $script:InvalidFixture {
        $document = Read-Fixture -Folder 'invalid' -File $File
        & $script:Repair[$File] $document
        (Test-Document -Kind $Kind -Json (ConvertTo-CanonicalJson -InputObject $document)) | Should -BeTrue
    }

    It 'accepts a bundle and a sidecar that are written as canonical JSON, with the keys sorted' {
        foreach ($case in @(@{ Kind = 'bundle'; File = 'bundle-full.json' }, @{ Kind = 'signature'; File = 'signature-keyvault.json' }, @{ Kind = 'ledger'; File = 'ledger-anchored.json' })) {
            (Test-Document -Kind $case.Kind -Json (Edit-Fixture -File $case.File)) | Should -BeTrue
        }
    }

    It 'has valid pending sidecars with and without a transactionId' {
        $without = Read-Fixture -Folder 'valid' -File 'ledger-pending.json'
        $with = Read-Fixture -Folder 'valid' -File 'ledger-pending-transaction.json'
        $without.Contains('transactionId') | Should -BeFalse
        $with.Contains('transactionId') | Should -BeTrue
    }
}

Describe 'evidence-bundle.schema.json: the artifact paths' {
    It 'judges the artifact path <Label> as valid: <Valid>' -ForEach $script:PathCase {
        $text = Edit-Fixture -File 'bundle-minimal.json' -Edit {
            param($d)
            $d['artifacts'] = @([ordered]@{ path = $Path; sha256 = ('1' * 64); bytes = 1 })
        }
        (Test-Document -Kind 'bundle' -Json $text) | Should -Be $Valid
    }

    It 'applies the same path rule to the evidence refs of a mapping control' {
        foreach ($case in @(@{ Ref = 'results/a.json'; Valid = $true }, @{ Ref = 'report.html'; Valid = $true }, @{ Ref = 'bundle.json'; Valid = $false }, @{ Ref = '../a.json'; Valid = $false })) {
            $text = Edit-Fixture -File 'bundle-full.json' -Edit { param($d) $d['mappings'][0]['controls'][0]['evidence'][0]['ref'] = $case.Ref }
            (Test-Document -Kind 'bundle' -Json $text) | Should -Be $case.Valid
        }
    }
}

Describe 'evidence-bundle.schema.json: bundle.json rules' {
    It 'refuses a full bundle when <Label>' -ForEach $script:BundleInvalidCase {
        $text = Edit-Fixture -File 'bundle-full.json' -Edit $script:BundleEdit[$Case]
        (Test-Document -Kind 'bundle' -Json $text) | Should -BeFalse
    }

    It 'accepts a bundle without measured and without score, and with both' {
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-full.json' -Edit { param($d) $d.Remove('measured'); $d.Remove('score') })) | Should -BeTrue
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-full.json')) | Should -BeTrue
    }

    It 'accepts a measurement value that is a number or a string, a measured t0 that is null, and a bundle with 1 MiB artifacts' {
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-full.json' -Edit { param($d) $d['measurements'][0]['value'] = 12.5; $d['measurements'][1]['value'] = 'text' })) | Should -BeTrue
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-full.json' -Edit { param($d) $d['measured']['t0'] = $null })) | Should -BeTrue
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-full.json' -Edit { param($d) $d['artifacts'][0]['bytes'] = 1048576 })) | Should -BeTrue
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-full.json' -Edit { param($d) $d['artifacts'][0]['bytes'] = 0 })) | Should -BeTrue
    }

    It 'accepts each CELL type, a timestamp with an offset and one with fractional seconds' {
        foreach ($cell in 'validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics') {
            (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-minimal.json' -Edit { param($d) $d['run']['cellType'] = $cell })) | Should -BeTrue
        }
        (Test-Document -Kind 'bundle' -Json (Edit-Fixture -File 'bundle-minimal.json' -Edit { param($d) $d['run']['startedAt'] = '2026-10-20T10:00:00.1234567+02:00' })) | Should -BeTrue
    }
}

Describe 'evidence-bundle.schema.json: the signature sidecar (seal/signature.json)' {
    It 'refuses a keyvault sidecar when <Label>' -ForEach $script:SignatureInvalidCase {
        $text = Edit-Fixture -File 'signature-keyvault.json' -Edit $script:SignatureEdit[$Case]
        (Test-Document -Kind 'signature' -Json $text) | Should -BeFalse
    }

    It 'refuses a sigstore sidecar when <Label>' -ForEach $script:SigstoreInvalidCase {
        $text = Edit-Fixture -File 'signature-sigstore.json' -Edit $script:SigstoreEdit[$Case]
        (Test-Document -Kind 'signature' -Json $text) | Should -BeFalse
    }

    It 'accepts a cosign sidecar like a keyvault one, and each of the three providers' {
        (Test-Document -Kind 'signature' -Json (Edit-Fixture -File 'signature-keyvault.json' -Edit { param($d) $d['provider'] = 'cosign' })) | Should -BeTrue
        (Test-Document -Kind 'signature' -Json (Edit-Fixture -File 'signature-keyvault.json' -Edit { param($d) $d['provider'] = 'keyvault' })) | Should -BeTrue
        (Test-Document -Kind 'signature' -Json (Edit-Fixture -File 'signature-sigstore.json')) | Should -BeTrue
    }
}

Describe 'evidence-bundle.schema.json: the ledger sidecar (seal/ledger.json)' {
    It 'refuses an anchored sidecar when <Label>' -ForEach @($script:LedgerInvalidCase | Where-Object { $_.Case -like 'anchored-*' -or $_.Case -in @('state', 'schema', 'tags-six', 'tags-empty', 'tag-character', 'tag-long', 'api-preview', 'transaction-id', 'ledger-name', 'collection-long', 'subject-hash', 'certificate', 'extra') }) {
        $text = Edit-Fixture -File 'ledger-anchored.json' -Edit $script:LedgerEdit[$Case]
        (Test-Document -Kind 'ledger' -Json $text) | Should -BeFalse
    }

    It 'refuses a pending sidecar when <Label>' -ForEach @($script:LedgerInvalidCase | Where-Object { $_.Case -like 'pending-*' }) {
        $text = Edit-Fixture -File 'ledger-pending-transaction.json' -Edit $script:LedgerEdit[$Case]
        (Test-Document -Kind 'ledger' -Json $text) | Should -BeFalse
    }

    It 'refuses a failed sidecar when <Label>' -ForEach @($script:LedgerInvalidCase | Where-Object { $_.Case -like 'failed-*' -or $_.Case -ceq 'error-extra' }) {
        $text = Edit-Fixture -File 'ledger-failed.json' -Edit $script:LedgerEdit[$Case]
        (Test-Document -Kind 'ledger' -Json $text) | Should -BeFalse
    }

    It 'accepts a failed sidecar with the write-ahead members and an anchored one with createdAt' {
        (Test-Document -Kind 'ledger' -Json (Edit-Fixture -File 'ledger-failed.json' -Edit { param($d) $d['tags'] = @('drill-x'); $d['entry'] = [ordered]@{ a = 1 }; $d['createdAt'] = '2026-10-20T10:51:00Z'; $d['transactionId'] = '2.15' })) | Should -BeTrue
        (Test-Document -Kind 'ledger' -Json (Edit-Fixture -File 'ledger-anchored.json' -Edit { param($d) $d['createdAt'] = '2026-10-20T10:51:00Z' })) | Should -BeTrue
    }

    It 'accepts five tags of 63 characters and an api version without a preview suffix only' {
        (Test-Document -Kind 'ledger' -Json (Edit-Fixture -File 'ledger-anchored.json' -Edit { param($d) $d['tags'] = @(('a' * 63), 'b', 'c', 'd', 'e~_.-') })) | Should -BeTrue
        (Test-Document -Kind 'ledger' -Json (Edit-Fixture -File 'ledger-anchored.json' -Edit { param($d) $d['apiVersion'] = '2026-02-23' })) | Should -BeTrue
    }
}
