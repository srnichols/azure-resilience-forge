#Requires -Version 7.4
#Requires -Modules Pester

# ConvertTo-RedactedFixture and Get-FixtureLeak (tests/core-security/_common.ps1).
# What it guards: every class of value that must never reach a committed fixture (GUIDs, Azure and Microsoft hosts,
# URLs with their query strings and credentials, email addresses, IPv4 and IPv6 addresses, the names the caller lists)
# becomes a stable placeholder; the same value is the same placeholder in one call and, with a shared registry, across
# calls; the output of a call is accepted again unchanged; the leak check is broader than the replacement, so a value the
# replacement missed (glued to hex digits, written with escapes, a five-part dotted number) makes the call throw with a
# message that names the class and never the value; secrets are never replaced, only refused; ordinary content (times,
# api-versions, versions, key names, Learn links) is left alone; a value right after a percent escape (a URL-encoded
# resource id) is replaced and the escape stays; an image digest after an at sign (repository@sha256:<hex digits>) becomes a
# name placeholder and is no email address; a listed name is replaced as written and percent-encoded (a colon is %3a in a
# URL-encoded resource id; Get-FixtureKnownForm), with one placeholder for both spellings and in no other spelling (a JSON
# escape or an HTML entity is refused). The tests use synthetic values only.

BeforeDiscovery {
    # The secret-shaped values below are assembled from pieces that are not secret-shaped alone, so that no commit of
    # this repository holds a literal that a secret scan flags. Every value is made up.
    $jwt = @('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.'
    $bearerWord = 'Bear' + 'er'
    $bearerValue = 'abcdefghijklm' + 'nopqrstuvwxyz012345'
    $sigName = 'si' + 'g'
    $tokenName = 'tok' + 'en'
    $accountKeyName = 'Account' + 'Key'
    $sasName = 'SharedAccess' + 'Signature'
    $connectionStart = 'DefaultEndpoints' + 'Protocol='
    $passwordName = 'pass' + 'word'
    $clientSecretName = 'client' + 'Secret'
    $guid = '3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6c'
    $upperGuid = $guid.ToUpperInvariant()
    # A value that follows a percent escape, as it does in a URL-encoded resource id: the escape stays, the value is replaced.
    $script:EscapedCases = @(
        @{ Name = 'a GUID between lower-case slash escapes'; Text = "x%2f${guid}%2fy"; Expected = 'x%2f<guid-1>%2fy' }
        @{ Name = 'a GUID between upper-case slash escapes'; Text = "x%2F${guid}%2Fy"; Expected = 'x%2F<guid-1>%2Fy' }
        @{ Name = 'an upper-case GUID after an escape'; Text = "x%2f${upperGuid}%2fy"; Expected = 'x%2f<guid-1>%2fy' }
        @{ Name = 'a GUID at the end of the text'; Text = "x%2f${guid}"; Expected = 'x%2f<guid-1>' }
        @{ Name = 'a GUID after a colon escape'; Text = "x%3a${guid}"; Expected = 'x%3a<guid-1>' }
        @{ Name = 'a GUID inside escaped brackets and quotes'; Text = "%5b%22${guid}%22%5d"; Expected = '%5b%22<guid-1>%22%5d' }
        @{ Name = 'a GUID in the path of an encoded link'; Text = "https://management.azure.com/x/resourceId/%2fsubscriptions%2f${guid}%2fresourcegroups"; Expected = 'https://<host-1>/x/resourceId/%2fsubscriptions%2f<guid-1>%2fresourcegroups' }
        @{ Name = 'an IPv4 address between slash escapes'; Text = 'x%2f203.0.113.45%2fy'; Expected = 'x%2f<ip-1>%2fy' }
        @{ Name = 'an IPv4 address between upper-case slash escapes'; Text = 'x%2F203.0.113.45%2Fy'; Expected = 'x%2F<ip-1>%2Fy' }
        @{ Name = 'an IPv4 address after an escape made of digits'; Text = 'x%20203.0.113.45'; Expected = 'x%20<ip-1>' }
        @{ Name = 'a host between slash escapes'; Text = 'x%2fstscratchdemo01.blob.core.windows.net%2fy'; Expected = 'x%2f<host-1>%2fy' }
        @{ Name = 'a host between upper-case slash escapes'; Text = 'x%2Fstscratchdemo01.blob.core.windows.net%2Fy'; Expected = 'x%2F<host-1>%2Fy' }
        @{ Name = 'a host whose first label starts with hex digits'; Text = 'x%2fdeadbeef.blob.core.windows.net%2fy'; Expected = 'x%2f<host-1>%2fy' }
        @{ Name = 'a host after two escapes'; Text = 'x%2f%2fstscratchdemo01.blob.core.windows.net'; Expected = 'x%2f%2f<host-1>' }
        @{ Name = 'a host in an encoded URL'; Text = 'https%3A%2F%2Fstscratchdemo01.blob.core.windows.net%2Fscan-samples'; Expected = 'https%3A%2F%2F<host-1>%2Fscan-samples' }
    )
    # Text next to the escape rule where nothing changed: the replacement is what it was before the rule existed.
    $script:PercentSignCases = @(
        @{ Name = 'a host right after a percent sign that no hex digits follow'; Text = '100%stscratchdemo01.blob.core.windows.net'; Expected = '100%<host-1>' }
        @{ Name = 'a host whose first label is two hex digits right after a percent sign'; Text = '%ab.stscratchdemo01.blob.core.windows.net'; Expected = '%<host-1>' }
        @{ Name = 'a host whose first label starts with hex digits and has no percent sign in front'; Text = 'deadbeef.blob.core.windows.net'; Expected = '<host-1>' }
        @{ Name = 'a GUID right after a lone percent sign'; Text = "x%${guid}"; Expected = 'x%<guid-1>' }
    )
    # Made-up image digests, built from short fragments so that no literal of this file is a digest.
    $digest256 = '0123456789abcdef' * 4
    $digest384 = '0123456789abcdef' * 6
    $digest512 = '0123456789abcdef' * 8
    $repo = 'forge-control-plane'
    # An image digest after an at sign: the algorithm and the digits are replaced, the at sign and what is before it stay.
    $script:DigestCases = @(
        @{ Name = 'a sha256 digest'; Text = "${repo}@sha256:${digest256}"; Expected = 'forge-control-plane@<name-1>' }
        @{ Name = 'a sha384 digest'; Text = "${repo}@sha384:${digest384}"; Expected = 'forge-control-plane@<name-1>' }
        @{ Name = 'a sha512 digest'; Text = "${repo}@sha512:${digest512}"; Expected = 'forge-control-plane@<name-1>' }
        @{ Name = 'a digest in upper-case hex digits'; Text = "${repo}@sha256:$($digest256.ToUpperInvariant())"; Expected = 'forge-control-plane@<name-1>' }
        @{ Name = 'a digest whose algorithm is in upper case'; Text = "${repo}@SHA256:${digest256}"; Expected = 'forge-control-plane@<name-1>' }
        @{ Name = 'a digest of an image with a registry, a path and a tag'; Text = "myregistry.azurecr.io/team/${repo}:v1.2@sha256:${digest256}"; Expected = '<host-1>/team/forge-control-plane:v1.2@<name-1>' }
        @{ Name = 'a digest inside a JSON string'; Text = ('{"image":"' + $repo + '@sha256:' + $digest256 + '"}'); Expected = '{"image":"forge-control-plane@<name-1>"}' }
        @{ Name = 'a digest between JSON escapes of a quote'; Text = ('{"a":"{\"image\":\"' + $repo + '@sha256:' + $digest256 + '\"}"}'); Expected = '{"a":"{\"image\":\"forge-control-plane@<name-1>\"}"}' }
        @{ Name = 'a digest between percent escapes'; Text = "x%2fmyregistry.azurecr.io%2f${repo}@sha256:${digest256}%2fy"; Expected = 'x%2f<host-1>%2fforge-control-plane@<name-1>%2fy' }
        @{ Name = 'a digest in the path of a URL'; Text = "https://management.azure.com/x/${repo}@sha256:${digest256}"; Expected = 'https://<host-1>/x/forge-control-plane@<name-1>' }
        @{ Name = 'a digest after an at sign that has no repository in front'; Text = "@sha256:${digest256}"; Expected = '@<name-1>' }
    )
    # A made-up container image name of the shape an answer carries: 40 letters and hyphens, sha256:, and 64 hex digits (from fragments).
    # A colon is no unreserved character, so the name has a percent-encoded form, and a URL-encoded resource id or a portal link spells it so.
    $imagePrefix = 'forge-sample-container-image-assessment-'
    $imageName = $imagePrefix + 'sha256:' + $digest256
    $imageUpper = $imagePrefix + 'sha256%3A' + $digest256
    $imageLower = $imagePrefix + 'sha256%3a' + $digest256
    $accent = [string][char]0x00E9
    # A listed name in the spellings that are replaced, one placeholder for both: Text, the names to list, and the expected output.
    $script:EncodedNameCases = @(
        @{ Name = 'a name with a colon, as written'; Text = "x${imageName}y"; KnownName = @($imageName); Expected = 'x<name-1>y' }
        @{ Name = 'a name with a colon, percent-encoded in upper case'; Text = "x${imageUpper}y"; KnownName = @($imageName); Expected = 'x<name-1>y' }
        @{ Name = 'a name with a colon, percent-encoded in lower case'; Text = "x${imageLower}y"; KnownName = @($imageName); Expected = 'x<name-1>y' }
        @{ Name = 'a name in its three spellings'; Text = "a $imageName b $imageUpper c $imageLower d"; KnownName = @($imageName); Expected = 'a <name-1> b <name-1> c <name-1> d' }
        @{ Name = 'a percent-encoded name written in capitals'; Text = "x$($imageUpper.ToUpperInvariant())y"; KnownName = @($imageName); Expected = 'x<name-1>y' }
        @{ Name = 'a percent-encoded name between slash escapes'; Text = "%2fproviders%2fmicrosoft.security%2fassessments%2f${imageLower}%2fsubassessments"; KnownName = @($imageName); Expected = '%2fproviders%2fmicrosoft.security%2fassessments%2f<name-1>%2fsubassessments' }
        @{ Name = 'a percent-encoded name in the path of a URL'; Text = "https://management.azure.com/x/${imageUpper}/y"; KnownName = @($imageName); Expected = 'https://<host-1>/x/<name-1>/y' }
        @{ Name = 'a percent-encoded name in a JSON string'; Text = ('{"id":"' + $imageLower + '"}'); KnownName = @($imageName); Expected = '{"id":"<name-1>"}' }
        @{ Name = 'a name with spaces'; Text = 'a scratch%20demo%20vault b scratch demo vault c'; KnownName = @('scratch demo vault'); Expected = 'a <name-1> b <name-1> c' }
        @{ Name = 'a name with slashes, the escape in both letter cases'; Text = 'a scratch%2Fdemo%2Fvault b scratch%2fdemo%2fvault c scratch/demo/vault'; KnownName = @('scratch/demo/vault'); Expected = 'a <name-1> b <name-1> c <name-1>' }
        @{ Name = 'a name with a non-ASCII letter'; Text = "a caf%C3%A9-demo b caf%c3%a9-demo c caf${accent}-demo"; KnownName = @("caf${accent}-demo"); Expected = 'a <name-1> b <name-1> c <name-1>' }
        @{ Name = 'a name whose two escapes are written in different letter cases'; Text = 'scratch-demo%3avault%2Fone and scratch-demo%3Avault%2fone'; KnownName = @('scratch-demo:vault/one'); Expected = '<name-1> and <name-1>' }
        @{ Name = 'a name that is the start of another name'; Text = 'rg-sample%3aone-two rg-sample%3aone rg-sample:one-two rg-sample:one'; KnownName = @('rg-sample:one', 'rg-sample:one-two'); Expected = '<name-1> <name-2> <name-1> <name-2>' }
        @{ Name = 'a name that has nothing to escape'; Text = 'stscratchdemo01 and STSCRATCHDEMO01'; KnownName = @('stscratchdemo01'); Expected = '<name-1> and <name-1>' }
        @{ Name = 'a form that two names share'; Text = 'x a%20b-c y a b-c z'; KnownName = @('a b-c', 'a%20b-c'); Expected = 'x <name-1> y <name-2> z' }
    )
    # The percent-encoded form of a name, as the helper lists it.
    $script:EncodedFormCases = @(
        @{ Name = 'a colon'; Value = 'rg:one'; Encoded = 'rg%3Aone' }
        @{ Name = 'a space'; Value = 'rg one'; Encoded = 'rg%20one' }
        @{ Name = 'a slash'; Value = 'rg/one'; Encoded = 'rg%2Fone' }
        @{ Name = 'a plus sign'; Value = 'rg+one'; Encoded = 'rg%2Bone' }
        @{ Name = 'a percent sign'; Value = 'rg%one'; Encoded = 'rg%25one' }
        @{ Name = 'an at sign'; Value = 'rg@one'; Encoded = 'rg%40one' }
        @{ Name = 'a non-ASCII letter, as UTF-8'; Value = "caf${accent}-demo"; Encoded = 'caf%C3%A9-demo' }
        @{ Name = 'several characters'; Value = 'a:b c/d'; Encoded = 'a%3Ab%20c%2Fd' }
    )
    # Each case is text that the replacement leaves alone and the check refuses: Text, Class, and optionally KnownName.
    $script:RefusedCases = @(
        @{ Name = 'a GUID glued to a hex digit in front'; Text = '{"id":"a3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6c"}'; Class = 'GUID' }
        @{ Name = 'a GUID followed by a hex digit'; Text = '{"id":"3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6c0"}'; Class = 'GUID' }
        @{ Name = 'a GUID written with escaped hyphens'; Text = '{"id":"3f2a9c1e\u002d7b4d\u002d4e8a\u002d9c53\u002d1d2e3f4a5b6c"}'; Class = 'GUID' }
        @{ Name = 'a GUID written with HTML entities'; Text = '{"id":"3f2a9c1e&#45;7b4d&#45;4e8a&#45;9c53&#45;1d2e3f4a5b6c"}'; Class = 'GUID' }
        @{ Name = 'a GUID glued to a hex digit behind a percent escape'; Text = ('{"id":"x%2fa' + $guid + '%2fy"}'); Class = 'GUID' }
        @{ Name = 'a GUID followed by a hex digit inside a percent-escaped id'; Text = ('{"id":"x%2f' + $guid + 'b%2fy"}'); Class = 'GUID' }
        @{ Name = 'a GUID behind a run of hex digits and a percent escape'; Text = ('{"id":"%2f' + ('abcdef0123' * 4) + $guid + '"}'); Class = 'GUID' }
        @{ Name = 'a GUID behind a percent sign and one hex digit'; Text = ('{"id":"x%2' + $guid + '"}'); Class = 'GUID' }
        @{ Name = 'an IPv4 address glued to a letter behind a percent escape'; Text = '{"ip":"x%2fa203.0.113.45"}'; Class = 'IPv4 address' }
        @{ Name = 'an IPv4 address followed by a letter inside a percent-escaped id'; Text = '{"ip":"x%2f203.0.113.45a%2fy"}'; Class = 'IPv4 address' }
        @{ Name = 'a GUID behind a long run of hex digits and no escape'; Text = ('{"id":"' + ('abcdef0123' * 4) + $guid + '"}'); Class = 'GUID' }
        @{ Name = 'a digest that is too short'; Text = ('{"image":"' + $repo + '@sha256:abc"}'); Class = 'email address' }
        @{ Name = 'a sha256 digest of 63 hex digits'; Text = ('{"image":"' + $repo + '@sha256:' + $digest256.Substring(1) + '"}'); Class = 'email address' }
        @{ Name = 'a sha256 digest of 65 hex digits'; Text = ('{"image":"' + $repo + '@sha256:' + $digest256 + 'a"}'); Class = 'email address' }
        @{ Name = 'a sha384 digest of 95 hex digits'; Text = ('{"image":"' + $repo + '@sha384:' + $digest384.Substring(1) + '"}'); Class = 'email address' }
        @{ Name = 'a sha384 digest of 97 hex digits'; Text = ('{"image":"' + $repo + '@sha384:' + $digest384 + 'a"}'); Class = 'email address' }
        @{ Name = 'a sha512 digest of 127 hex digits'; Text = ('{"image":"' + $repo + '@sha512:' + $digest512.Substring(1) + '"}'); Class = 'email address' }
        @{ Name = 'a sha512 digest of 129 hex digits'; Text = ('{"image":"' + $repo + '@sha512:' + $digest512 + 'a"}'); Class = 'email address' }
        @{ Name = 'a sha256 digest with the digits of a sha384 digest'; Text = ('{"image":"' + $repo + '@sha256:' + $digest384 + '"}'); Class = 'email address' }
        @{ Name = 'a sha512 digest with the digits of a sha256 digest'; Text = ('{"image":"' + $repo + '@sha512:' + $digest256 + '"}'); Class = 'email address' }
        @{ Name = 'a digest of an algorithm that is not known'; Text = ('{"image":"' + $repo + '@sha999:' + $digest256 + '"}'); Class = 'email address' }
        @{ Name = 'a digest whose last character is not a hex digit'; Text = ('{"image":"' + $repo + '@sha256:' + $digest256.Substring(1) + 'g"}'); Class = 'email address' }
        @{ Name = 'a digest glued to a letter behind it'; Text = ('{"image":"' + $repo + '@sha256:' + $digest256 + 'g"}'); Class = 'email address' }
        @{ Name = 'an at sign and a word that is no digest'; Text = '{"owner":"a@b"}'; Class = 'email address' }
        @{ Name = 'a five-part dotted number'; Text = '{"version":"1.2.3.4.5"}'; Class = 'IPv4 address' }
        @{ Name = 'an octet above 255'; Text = '{"address":"256.10.20.30"}'; Class = 'IPv4 address' }
        @{ Name = 'an Azure host written with escaped dots'; Text = '{"host":"stscratchdemo01\u002eblob\u002ecore\u002ewindows\u002enet"}'; Class = 'Azure or Microsoft host' }
        @{ Name = 'a lookalike of the Learn host written with escaped dots'; Text = '{"host":"learn\u002emicrosoft\u002ecom.evil.example"}'; Class = 'Azure or Microsoft host' }
        @{ Name = 'an email address without a top-level domain'; Text = '{"owner":"alice@localhost"}'; Class = 'email address' }
        @{ Name = 'an email address with a one-letter top-level domain'; Text = '{"owner":"a@b.c"}'; Class = 'email address' }
        @{ Name = 'an IPv6 address written with escaped colons'; Text = '{"ip":"2001\u003adb8\u003a\u003a1"}'; Class = 'IPv6 address' }
        @{ Name = 'a URL written with escaped slashes'; Text = '{"link":"https:\/\/example.org\/path"}'; Class = 'URL' }
        @{ Name = 'a URL whose host only starts like the Learn host'; Text = '{"link":"https:\/\/learn.microsoft.com-evil.example\/x"}'; Class = 'URL' }
        @{ Name = 'a known name written with escapes'; Text = '{"name":"stscratchdemo\u0030\u0031"}'; Class = 'known name'; KnownName = @('stscratchdemo01') }
        @{ Name = 'a known name written with percent escapes'; Text = '{"name":"stscratch%64emo01"}'; Class = 'known name'; KnownName = @('stscratchdemo01') }
        # A KNOWN LIMIT, pinned on purpose: a listed name is replaced as written and percent-encoded, and in no other spelling. A colon that
        # is written as a JSON escape or as an HTML entity stays in the text, and the leak check, which reads those escapes, refuses it.
        @{ Name = 'a listed name whose colon is a JSON escape (a known limit: only the percent-encoded form is replaced)'; Text = ('{"name":"' + $imagePrefix + 'sha256\u003a' + $digest256 + '"}'); Class = 'known name'; KnownName = @($imageName) }
        @{ Name = 'a listed name whose colon is an HTML entity (a known limit: only the percent-encoded form is replaced)'; Text = ('{"name":"' + $imagePrefix + 'sha256&#58;' + $digest256 + '"}'); Class = 'known name'; KnownName = @($imageName) }
        @{ Name = 'a sig parameter outside a URL'; Text = ('{"note":"append ' + $sigName + '=abcdef123456 to the call"}'); Class = 'secret' }
        @{ Name = 'a JSON web token'; Text = ('{"t":"' + $jwt + '"}'); Class = 'secret' }
        @{ Name = 'a bearer token'; Text = ('Authorization: ' + $bearerWord + ' ' + $bearerValue); Class = 'secret' }
        @{ Name = 'a private key block'; Text = ('-----BEGIN ' + 'PRIVATE KEY-----'); Class = 'secret' }
        @{ Name = 'a storage account key'; Text = ($accountKeyName + '=' + ('A' * 86) + '=='); Class = 'secret' }
        @{ Name = 'a bare key of the length of a storage account key'; Text = ('{"k":"' + ('Ab1+' * 21) + 'Zz' + '=="}'); Class = 'secret' }
        @{ Name = 'a connection string'; Text = ('{"cs":"' + $connectionStart + 'https;AccountName=x"}'); Class = 'secret' }
        @{ Name = 'a shared access signature setting'; Text = ($sasName + '=abc'); Class = 'secret' }
        @{ Name = 'a password property with a value'; Text = ('{"' + $passwordName + '":"hunter2"}'); Class = 'secret' }
        @{ Name = 'a client secret property with a value'; Text = ('{"' + $clientSecretName + '": "s3cr3t-value"}'); Class = 'secret' }
        @{ Name = 'a token parameter'; Text = ('callback?' + $tokenName + '=abc123'); Class = 'secret' }
    )
    # StrictMode refuses a variable that a case does not define: every case gets a KnownName.
    $script:RefusedCases = @($script:RefusedCases | ForEach-Object {
            if (-not $_.ContainsKey('KnownName')) { $_['KnownName'] = @() }
            $_
        })
    # Content that the function must hand back unchanged.
    $script:BenignCases = @(
        @{ Name = 'api-versions'; Text = '{"stable":"2025-06-01","preview":"2026-01-01-preview"}' }
        @{ Name = 'a timestamp'; Text = '{"time":"2026-10-29T22:40:40.622Z"}' }
        @{ Name = 'a clock time and a hardware address'; Text = '{"at":"12:34:56","mac":"aa:bb:cc:dd:ee:ff"}' }
        @{ Name = 'a resource type'; Text = '{"type":"Microsoft.Security/defenderForStorageSettings"}' }
        @{ Name = 'short and long version numbers'; Text = '{"v":"1.2.3","engine":"1.421.1234.0","build":"10.0.19045.5011"}' }
        @{ Name = 'a Microsoft Learn link'; Text = '{"link":"https://learn.microsoft.com/azure/defender-for-cloud/introduction-malware-scanning"}' }
        @{ Name = 'the word Bearer in a sentence'; Text = ('{"text":"' + $bearerWord + ' authentication is required"}') }
        @{ Name = 'key and token property names with no secret'; Text = ('{"key":"env","value":"prod","tokenType":"' + $bearerWord + '","password":null,"secret":"","token":""}') }
        @{ Name = 'a scan status'; Text = '{"scanStatus":"Succeeded","scanResultType":"NoThreatsFound"}' }
        @{ Name = 'a file hash'; Text = ('{"sha256":"' + 'e3b0c44298fc1c14' + '9afbf4c8996fb924' + '27ae41e4649b934c' + 'a495991b7852b855"}') }
        @{ Name = 'placeholders from an earlier call'; Text = '{"a":"<guid-1>","b":"<name-3>","c":"<host-2>","d":"<ip-1>/16","e":"<email-4>"}' }
        @{ Name = 'a long run of letters'; Text = ('{"blob":"' + ('abcdefghij' * 2000) + '"}') }
        @{ Name = 'a host that only ends like an Azure host'; Text = '{"a":"notmicrosoft.com","b":"myazure.com","c":"Microsoft.Compute/virtualMachines"}' }
        @{ Name = 'a file URL with no host'; Text = '{"p":"file:///C:/data/x.txt"}' }
        @{ Name = 'a word that ends like a secret parameter'; Text = '{"note":"monkey=banana"}' }
        @{ Name = 'an empty string'; Text = '' }
        @{ Name = 'an empty object'; Text = '{}' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')

    $script:G1 = '3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6c'
    $script:G2 = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
    # Made-up image digests, built from short fragments so that no literal of this file is a digest.
    $script:D256 = '0123456789abcdef' * 4
    $script:D256B = 'fedcba9876543210' * 4
    # A made-up container image name of the shape an answer carries (a colon inside), as written and percent-encoded.
    $script:ImagePrefix = 'forge-sample-container-image-assessment-'
    $script:ImageName = $script:ImagePrefix + 'sha256:' + $script:D256
    $script:ImageUpper = $script:ImagePrefix + 'sha256%3A' + $script:D256
    $script:ImageLower = $script:ImagePrefix + 'sha256%3a' + $script:D256
    # Pieces of secret-shaped values, assembled so that no literal of this file looks like a secret to a scan.
    $script:Sig = 'si' + 'g='
    $script:UserInfo = 'user:' + 'p4ss@'

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try {
            $null = & $Script
            $null
        }
        catch {
            $_
        }
    }
}

Describe 'ConvertTo-RedactedFixture' {
    Context 'GUIDs' {
        It 'replaces a GUID with a stable placeholder' {
            ConvertTo-RedactedFixture -Text "{`"id`":`"$script:G1`"}" | Should -BeExactly '{"id":"<guid-1>"}'
        }

        It 'gives the same placeholder to the same GUID in any letter case and numbers different GUIDs in order' {
            $upper = $script:G1.ToUpperInvariant()
            ConvertTo-RedactedFixture -Text "$script:G1 $script:G2 $upper $script:G2" | Should -BeExactly '<guid-1> <guid-2> <guid-1> <guid-2>'
        }

        It 'replaces a GUID inside a resource id and inside braces' {
            ConvertTo-RedactedFixture -Text "/subscriptions/$script:G1/resourceGroups/x {$script:G2}" | Should -BeExactly '/subscriptions/<guid-1>/resourceGroups/x {<guid-2>}'
        }

        It 'replaces a GUID that touches letters which are not hex digits' {
            ConvertTo-RedactedFixture -Text "x${script:G1}y" | Should -BeExactly 'x<guid-1>y'
        }

        It 'leaves a GUID that is one digit short alone' {
            ConvertTo-RedactedFixture -Text '3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6' | Should -BeExactly '3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6'
        }
    }

    Context 'the names the caller lists' {
        It 'replaces a listed name in any letter case with one placeholder' {
            ConvertTo-RedactedFixture -Text 'stscratchdemo01 and STSCRATCHDEMO01' -KnownName 'stscratchdemo01' | Should -BeExactly '<name-1> and <name-1>'
        }

        It 'numbers different names in the order they first appear' {
            ConvertTo-RedactedFixture -Text 'vault-b then rg-a then vault-b' -KnownName @('rg-a', 'vault-b') | Should -BeExactly '<name-1> then <name-2> then <name-1>'
        }

        It 'replaces the longest of two overlapping names whole' {
            ConvertTo-RedactedFixture -Text 'stscratch and stscratchdemo01' -KnownName @('stscratch', 'stscratchdemo01') | Should -BeExactly '<name-1> and <name-2>'
        }

        It 'treats the characters of a name as text, not as a pattern' {
            ConvertTo-RedactedFixture -Text 'a.b+c and axb+c and a.bbc' -KnownName 'a.b+c' | Should -BeExactly '<name-1> and axb+c and a.bbc'
        }

        It 'replaces a listed name inside a resource id' {
            ConvertTo-RedactedFixture -Text '/resourceGroups/rg-scratch-demo/providers/Microsoft.Storage/storageAccounts/stscratchdemo01' -KnownName @('rg-scratch-demo', 'stscratchdemo01') |
                Should -BeExactly '/resourceGroups/<name-1>/providers/Microsoft.Storage/storageAccounts/<name-2>'
        }

        It 'ignores empty and blank entries and entries that differ only in letter case' {
            ConvertTo-RedactedFixture -Text 'rg-a RG-A' -KnownName @('', '  ', 'rg-a', 'RG-A') | Should -BeExactly '<name-1> <name-1>'
        }

        It 'does not touch a placeholder that is already in the text, even when a name is part of its word' {
            ConvertTo-RedactedFixture -Text 'host <host-1> and a host' -KnownName 'host' | Should -BeExactly '<name-1> <host-1> and a <name-1>'
        }

        It 'trims the names it is given' {
            ConvertTo-RedactedFixture -Text 'rg-a here' -KnownName '  rg-a  ' | Should -BeExactly '<name-1> here'
        }

        It 'accepts a name of exactly three characters and refuses one of two' {
            ConvertTo-RedactedFixture -Text 'a abc b' -KnownName 'abc' | Should -BeExactly 'a <name-1> b'
            $failure = Get-Failure { ConvertTo-RedactedFixture -Text 'a ab b' -KnownName 'ab' }
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
        }

        It 'refuses a name shorter than three characters without echoing it' {
            $failure = Get-Failure { ConvertTo-RedactedFixture -Text 'text' -KnownName 'q9' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.Message | Should -Not -Match 'q9'
        }
    }

    Context 'the percent-encoded form of a listed name' {
        It 'replaces <Name> with one placeholder and leaves no trace of the name' -ForEach $script:EncodedNameCases {
            $result = ConvertTo-RedactedFixture -Text $Text -KnownName $KnownName
            $result | Should -BeExactly $Expected
            @(Get-FixtureLeak -Text $result -KnownName $KnownName).Count | Should -Be 0
        }

        It 'accepts the output for <Name> again unchanged' -ForEach $script:EncodedNameCases {
            $once = ConvertTo-RedactedFixture -Text $Text -KnownName $KnownName
            ConvertTo-RedactedFixture -Text $once -KnownName $KnownName | Should -BeExactly $once
        }

        It 'numbers a name where it first appears, whether its literal or its percent-encoded form comes first' {
            $names = @('rg-scratch-demo', $script:ImageName)
            ConvertTo-RedactedFixture -Text "rg-scratch-demo $script:ImageName then $script:ImageUpper and $script:ImageLower and rg-scratch-demo" -KnownName $names |
                Should -BeExactly '<name-1> <name-2> then <name-2> and <name-2> and <name-1>'
            ConvertTo-RedactedFixture -Text "$script:ImageLower then $script:ImageName and rg-scratch-demo" -KnownName $names |
                Should -BeExactly '<name-1> then <name-1> and <name-2>'
        }

        It 'keeps the numbering of a shared registry when a name comes back percent-encoded in a later call' {
            $registry = @{}
            $names = @('rg-scratch-demo', $script:ImageName)
            ConvertTo-RedactedFixture -Text "$script:ImageName and rg-scratch-demo" -KnownName $names -Registry $registry | Should -BeExactly '<name-1> and <name-2>'
            ConvertTo-RedactedFixture -Text "$script:ImageUpper and rg-scratch-demo and $script:ImageLower" -KnownName $names -Registry $registry | Should -BeExactly '<name-1> and <name-2> and <name-1>'
        }

        It 'registers a name once, under the name in lower case, and never registers its percent-encoded text' {
            $registry = @{}
            $null = ConvertTo-RedactedFixture -Text "$script:ImageUpper then $script:ImageName then $script:ImageLower" -KnownName $script:ImageName -Registry $registry
            @($registry.Keys | Where-Object { $_ -like 'name|*' }) | Should -Be @('name|' + $script:ImageName.ToLowerInvariant())
            $registry['#name'] | Should -Be 1
        }

        It 'leaves the percent-encoded text of a name that is not listed alone, because only a listed name is known' {
            $text = '%2fassessments%2f' + $script:ImageLower
            ConvertTo-RedactedFixture -Text $text | Should -BeExactly $text
        }

        It 'replaces an encoded name next to a GUID and a host of the same encoded id, each with its own placeholder' {
            $text = '%2fsubscriptions%2f' + $script:G1 + '%2fproviders%2fmicrosoft.security%2fassessments%2f' + $script:ImageLower + '%2fx and ' + $script:ImageName + ' on stscratchdemo01.blob.core.windows.net'
            $result = ConvertTo-RedactedFixture -Text $text -KnownName @($script:ImageName)
            $result | Should -BeExactly '%2fsubscriptions%2f<guid-1>%2fproviders%2fmicrosoft.security%2fassessments%2f<name-1>%2fx and <name-1> on <host-1>'
            @(Get-FixtureLeak -Text $result -KnownName @($script:ImageName)).Count | Should -Be 0
        }
    }

    Context 'hosts' {
        It 'replaces <Name>' -ForEach @(
            @{ Name = 'a blob endpoint'; Text = '{"endpoint":"stscratchdemo01.blob.core.windows.net"}'; Expected = '{"endpoint":"<host-1>"}' }
            @{ Name = 'a bare Key Vault host'; Text = '{"vaultUri":"kv-demo.vault.azure.net"}'; Expected = '{"vaultUri":"<host-1>"}' }
            @{ Name = 'a tenant domain'; Text = 'contoso.onmicrosoft.com'; Expected = '<host-1>' }
            @{ Name = 'the Log Analytics host'; Text = 'api.loganalytics.io'; Expected = '<host-1>' }
            @{ Name = 'the management host'; Text = 'management.azure.com'; Expected = '<host-1>' }
            @{ Name = 'a host that has the Learn host as a prefix'; Text = 'learn.microsoft.com.evil.example'; Expected = '<host-1>' }
            @{ Name = 'a host that has the Learn host as a suffix'; Text = 'evil.learn.microsoft.com'; Expected = '<host-1>' }
            @{ Name = 'the old documentation host'; Text = 'docs.microsoft.com'; Expected = '<host-1>' }
        ) {
            ConvertTo-RedactedFixture -Text $Text | Should -BeExactly $Expected
        }

        It 'gives one host one placeholder and numbers different hosts in order' {
            ConvertTo-RedactedFixture -Text 'a.azure.com b.azure.com a.azure.com' | Should -BeExactly '<host-1> <host-2> <host-1>'
        }

        It 'keeps the Microsoft Learn host in any letter case and replaces another host next to it' {
            ConvertTo-RedactedFixture -Text 'see Learn.Microsoft.com and docs.microsoft.com' | Should -BeExactly 'see Learn.Microsoft.com and <host-1>'
        }

        It 'replaces a listed storage account name inside its host whole, as the host' {
            ConvertTo-RedactedFixture -Text 'stscratchdemo01.blob.core.windows.net' -KnownName 'stscratchdemo01' | Should -BeExactly '<host-1>'
        }
    }

    Context 'URLs' {
        It 'drops the query string of a SAS link' {
            $text = "https://stscratchdemo01.blob.core.windows.net/scan-samples/clean.txt?sv=2022-11-02&${script:Sig}abc%2Fdef&se=2026-10-30T00%3A00%3A00Z"
            ConvertTo-RedactedFixture -Text $text | Should -BeExactly 'https://<host-1>/scan-samples/clean.txt'
        }

        It 'keeps only the api-version of a query string' {
            $text = "https://management.azure.com/subscriptions/$script:G1/x?api-version=2025-06-01&`$skiptoken=opaque&${script:Sig}zzz"
            ConvertTo-RedactedFixture -Text $text | Should -BeExactly 'https://<host-1>/subscriptions/<guid-1>/x?api-version=2025-06-01'
        }

        It 'drops credentials, the port and the fragment of a URL' {
            ConvertTo-RedactedFixture -Text "https://${script:UserInfo}host.example.org:8443/path#frag" | Should -BeExactly 'https://<host-1>/path'
            ConvertTo-RedactedFixture -Text 'https://portal.azure.com/#@contoso.onmicrosoft.com/resource/x' | Should -BeExactly 'https://<host-1>/'
        }

        It 'replaces the host of a URL that is not an Azure host, so that any link is a placeholder' {
            ConvertTo-RedactedFixture -Text '{"u":"https://example.org/a/b"}' | Should -BeExactly '{"u":"https://<host-1>/a/b"}'
        }

        It 'replaces an address used as a host, bracketed IPv6 included' {
            ConvertTo-RedactedFixture -Text 'http://203.0.113.45:8080/x and https://[2001:db8::8a2e:370:7334]:443/y' | Should -BeExactly 'http://<ip-1>/x and https://<ip-2>/y'
        }

        It 'keeps a Microsoft Learn link and drops what it carries after the path' {
            ConvertTo-RedactedFixture -Text 'https://learn.microsoft.com/azure/x?view=a&b=c#d' | Should -BeExactly 'https://learn.microsoft.com/azure/x'
        }

        It 'does not swallow the quote that ends the JSON string' {
            $result = ConvertTo-RedactedFixture -Text '{"a":"https://example.org/x?y=1","b":"z"}'
            $result | Should -BeExactly '{"a":"https://<host-1>/x","b":"z"}'
            { $result | ConvertFrom-Json } | Should -Not -Throw
        }

        It 'gives one host one placeholder whatever credentials or port its URLs carry' {
            ConvertTo-RedactedFixture -Text "https://${script:UserInfo}example.org/a https://example.org:8443/b https://example.org/c" | Should -BeExactly 'https://<host-1>/a https://<host-1>/b https://<host-1>/c'
        }

        It 'treats the scheme in any letter case' {
            ConvertTo-RedactedFixture -Text "HTTPS://Example.org/x?${script:Sig}1" | Should -BeExactly 'HTTPS://<host-1>/x'
        }

        It 'replaces the host of a URL with any other scheme' {
            ConvertTo-RedactedFixture -Text 'sftp://example.org/path' | Should -BeExactly 'sftp://<host-1>/path'
        }

        It 'drops the query of a link whose host is already a placeholder and keeps that placeholder' {
            ConvertTo-RedactedFixture -Text "https://<host-7>/x?${script:Sig}abc&api-version=2025-06-01" | Should -BeExactly 'https://<host-7>/x?api-version=2025-06-01'
        }
    }

    Context 'email addresses' {
        It 'replaces an address and gives it the same placeholder every time, in any letter case' {
            ConvertTo-RedactedFixture -Text 'alice@contoso.com bob.smith+tag@mail.example.org Alice@Contoso.com' | Should -BeExactly '<email-1> <email-2> <email-1>'
        }

        It 'replaces an address that is part of a larger string' {
            ConvertTo-RedactedFixture -Text '{"upn":"mailto:alice@contoso.onmicrosoft.com"}' | Should -BeExactly '{"upn":"mailto:<email-1>"}'
        }

        It 'replaces an address whose domain holds a listed name before the name is replaced' {
            ConvertTo-RedactedFixture -Text 'alice@contoso.com' -KnownName 'contoso' | Should -BeExactly '<email-1>'
        }
    }

    Context 'IP addresses' {
        It 'replaces an IPv4 address with a stable placeholder' {
            ConvertTo-RedactedFixture -Text 'from 203.0.113.45 to 198.51.100.7 and 203.0.113.45 again' | Should -BeExactly 'from <ip-1> to <ip-2> and <ip-1> again'
        }

        It 'keeps the prefix length of a range' {
            ConvertTo-RedactedFixture -Text '{"range":"10.20.0.0/16"}' | Should -BeExactly '{"range":"<ip-1>/16"}'
        }

        It 'replaces an IPv4 address next to punctuation' {
            ConvertTo-RedactedFixture -Text '("203.0.113.45"), 203.0.113.46.' | Should -BeExactly '("<ip-1>"), <ip-2>.'
        }

        It 'replaces IPv6 addresses in full and compressed form and shares the numbering with IPv4' {
            $result = ConvertTo-RedactedFixture -Text '2001:0db8:0000:0000:0000:8a2e:0370:7334 2001:db8::1 203.0.113.45 ::1'
            $tokens = @($result -split ' ')
            $tokens.Count | Should -Be 4
            @($tokens | Select-Object -Unique).Count | Should -Be 4
            foreach ($token in $tokens) { $token | Should -Match '^<ip-[1-4]>$' }
        }

        It 'gives the spellings of one IPv6 address one placeholder' {
            ConvertTo-RedactedFixture -Text '2001:db8::1 2001:0DB8:0000:0000:0000:0000:0000:0001' | Should -BeExactly '<ip-1> <ip-1>'
        }
    }

    Context 'values that follow a percent escape' {
        It 'replaces <Name> and leaves the escape' -ForEach $script:EscapedCases {
            $result = ConvertTo-RedactedFixture -Text $Text
            $result | Should -BeExactly $Expected
            @(Get-FixtureLeak -Text $result).Count | Should -Be 0
        }

        It 'accepts the output for <Name> again unchanged' -ForEach $script:EscapedCases {
            $once = ConvertTo-RedactedFixture -Text $Text
            ConvertTo-RedactedFixture -Text $once | Should -BeExactly $once
        }

        It 'gives a GUID one placeholder in its plain and its encoded forms and numbers another GUID in order' {
            $text = "/subscriptions/${script:G1}/x %2fsubscriptions%2f${script:G1}%2fx %2F$($script:G1.ToUpperInvariant())%2F %2f${script:G2}%2f"
            ConvertTo-RedactedFixture -Text $text | Should -BeExactly '/subscriptions/<guid-1>/x %2fsubscriptions%2f<guid-1>%2fx %2F<guid-1>%2F %2f<guid-2>%2f'
        }

        It 'gives an IPv4 address and a host one placeholder in their plain and their encoded forms' {
            ConvertTo-RedactedFixture -Text '203.0.113.45 and %2f203.0.113.45%2f' | Should -BeExactly '<ip-1> and %2f<ip-1>%2f'
            ConvertTo-RedactedFixture -Text 'stscratchdemo01.blob.core.windows.net and %2fstscratchdemo01.blob.core.windows.net%2f' | Should -BeExactly '<host-1> and %2f<host-1>%2f'
        }

        It 'gives the subscription id of an assessments-style answer one placeholder, plain and encoded' {
            $names = @('rg-scratch-demo', 'stscratchdemo01')
            $text = '{"id":"/subscriptions/' + $script:G1 + '/resourceGroups/rg-scratch-demo/providers/Microsoft.Security/assessments/' + $script:G2 + '",' +
                '"portal":"/blade/RecommendationsBlade/assessmentKey/' + $script:G2 + '/resourceId/%2fsubscriptions%2f' + $script:G1 +
                '%2fresourcegroups%2frg-scratch-demo%2fproviders%2fmicrosoft.storage%2fstorageaccounts%2fstscratchdemo01' +
                '%2fproviders%2fmicrosoft.security%2fassessments%2f' + $script:G2 + '"}'
            $result = ConvertTo-RedactedFixture -Text $text -KnownName $names
            $result | Should -BeExactly ('{"id":"/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.Security/assessments/<guid-2>",' +
                '"portal":"/blade/RecommendationsBlade/assessmentKey/<guid-2>/resourceId/%2fsubscriptions%2f<guid-1>%2fresourcegroups%2f<name-1>%2fproviders%2fmicrosoft.storage%2fstorageaccounts%2f<name-2>' +
                '%2fproviders%2fmicrosoft.security%2fassessments%2f<guid-2>"}')
            @(Get-FixtureLeak -Text $result -KnownName $names).Count | Should -Be 0
            { $result | ConvertFrom-Json } | Should -Not -Throw
        }

        It 'replaces <Name> as it did before the escape rule' -ForEach $script:PercentSignCases {
            ConvertTo-RedactedFixture -Text $Text | Should -BeExactly $Expected
        }
    }

    Context 'image digest references' {
        It 'replaces <Name> and keeps the at sign and what is before it' -ForEach $script:DigestCases {
            $result = ConvertTo-RedactedFixture -Text $Text
            $result | Should -BeExactly $Expected
            @(Get-FixtureLeak -Text $result).Count | Should -Be 0
        }

        It 'accepts the output for <Name> again unchanged' -ForEach $script:DigestCases {
            $once = ConvertTo-RedactedFixture -Text $Text
            ConvertTo-RedactedFixture -Text $once | Should -BeExactly $once
        }

        It 'gives one digest one placeholder in any letter case and numbers different digests in order' {
            $text = "a@sha256:${script:D256} b@sha256:${script:D256B} c@sha256:$($script:D256.ToUpperInvariant()) d@SHA256:${script:D256}"
            ConvertTo-RedactedFixture -Text $text | Should -BeExactly 'a@<name-1> b@<name-2> c@<name-1> d@<name-1>'
        }

        It 'keeps the numbering of a shared registry across calls' {
            $registry = @{}
            ConvertTo-RedactedFixture -Text "a@sha256:${script:D256}" -Registry $registry | Should -BeExactly 'a@<name-1>'
            ConvertTo-RedactedFixture -Text "b@sha256:${script:D256B} c@sha256:${script:D256}" -Registry $registry | Should -BeExactly 'b@<name-2> c@<name-1>'
        }

        It 'numbers a digest and a listed name on one counter, so that they never share a placeholder' {
            $result = ConvertTo-RedactedFixture -Text "rg-scratch-demo forge-control-plane@sha256:${script:D256}" -KnownName 'rg-scratch-demo'
            $result | Should -Match '^<name-[12]> forge-control-plane@<name-[12]>$'
            @([regex]::Matches($result, '<name-[0-9]+>') | ForEach-Object { $_.Value } | Select-Object -Unique).Count | Should -Be 2
        }

        It 'replaces a real email address of the same text as an email address' {
            ConvertTo-RedactedFixture -Text "owner alice@contoso.com pulls forge-control-plane@sha256:${script:D256}" | Should -BeExactly 'owner <email-1> pulls forge-control-plane@<name-1>'
        }

        It 'reads the hex digits as a digest, not as the local part of an address, when an at sign and a domain follow them' {
            ConvertTo-RedactedFixture -Text "forge-control-plane@sha256:${script:D256}@example.org" | Should -BeExactly 'forge-control-plane@<name-1>@example.org'
        }

        It 'does not count the placeholder after an at sign as an email address' {
            @(Get-FixtureLeak -Text 'forge-control-plane@<name-5>').Count | Should -Be 0
            ConvertTo-RedactedFixture -Text 'forge-control-plane@<name-5>' | Should -BeExactly 'forge-control-plane@<name-5>'
        }

        It 'leaves a bare digest that has no at sign in front alone' {
            $bare = '{"digest":"sha256:' + $script:D256 + '","id":"sha256:' + $script:D256B + '"}'
            ConvertTo-RedactedFixture -Text $bare | Should -BeExactly $bare
        }

        It 'replaces the digest, a GUID, a host and an address of one text with one registry' {
            $registry = @{}
            $first = '{"image":"myregistry.azurecr.io/forge-control-plane@sha256:' + $script:D256 + '","sub":"' + $script:G1 + '","registry":"myregistry.azurecr.io","owner":"alice@contoso.com"}'
            $second = '{"image":"myregistry.azurecr.io/other@sha256:' + $script:D256B + '","again":"forge-control-plane@sha256:' + $script:D256.ToUpperInvariant() + '","sub":"' + $script:G1 + '"}'
            $one = ConvertTo-RedactedFixture -Text $first -Registry $registry
            $one | Should -BeExactly '{"image":"<host-1>/forge-control-plane@<name-1>","sub":"<guid-1>","registry":"<host-1>","owner":"<email-1>"}'
            @(Get-FixtureLeak -Text $one).Count | Should -Be 0
            $two = ConvertTo-RedactedFixture -Text $second -Registry $registry
            $two | Should -BeExactly '{"image":"<host-1>/other@<name-2>","again":"forge-control-plane@<name-1>","sub":"<guid-1>"}'
            @(Get-FixtureLeak -Text $two).Count | Should -Be 0
        }
    }

    Context 'the shape of the output' {
        It 'returns a string and keeps line endings' {
            $result = ConvertTo-RedactedFixture -Text "{`r`n  `"a`": `"$script:G1`"`r`n}"
            $result | Should -BeOfType ([string])
            $result | Should -BeExactly "{`r`n  `"a`": `"<guid-1>`"`r`n}"
        }

        It 'keeps a mixed JSON document valid and keeps its keys' {
            $text = @"
{
  "id": "/subscriptions/$script:G1/resourceGroups/rg-scratch-demo/providers/Microsoft.Storage/storageAccounts/stscratchdemo01",
  "properties": {
    "endpoint": "https://stscratchdemo01.blob.core.windows.net/scan-samples/clean.txt?sv=2022&${script:Sig}abc",
    "owner": "alice@contoso.com",
    "clientAddress": "203.0.113.45",
    "tenantId": "$script:G2",
    "docs": "https://learn.microsoft.com/azure/defender-for-cloud/introduction-malware-scanning",
    "nextLink": "https://management.azure.com/subscriptions/$script:G1/x?api-version=2025-06-01&`$skiptoken=abc"
  }
}
"@
            $result = ConvertTo-RedactedFixture -Text $text -KnownName @('rg-scratch-demo', 'stscratchdemo01')
            $parsed = $result | ConvertFrom-Json
            $parsed.properties.PSObject.Properties.Name | Should -Be @('endpoint', 'owner', 'clientAddress', 'tenantId', 'docs', 'nextLink')
            $parsed.id | Should -BeExactly '/subscriptions/<guid-1>/resourceGroups/<name-1>/providers/Microsoft.Storage/storageAccounts/<name-2>'
            $parsed.properties.docs | Should -BeExactly 'https://learn.microsoft.com/azure/defender-for-cloud/introduction-malware-scanning'
            $parsed.properties.nextLink | Should -BeExactly 'https://<host-2>/subscriptions/<guid-1>/x?api-version=2025-06-01'
        }

        It 'accepts the output of a call and returns it unchanged' {
            $text = "see https://stscratchdemo01.blob.core.windows.net/x?${script:Sig}1 and rg-scratch-demo and $script:G1 and alice@contoso.com and 203.0.113.45 and 2001:db8::1 and docs.microsoft.com and learn.microsoft.com"
            $names = @('rg-scratch-demo', 'host')
            $once = ConvertTo-RedactedFixture -Text $text -KnownName $names
            ConvertTo-RedactedFixture -Text $once -KnownName $names | Should -BeExactly $once
        }

        It '<Name> stays as it is' -ForEach $script:BenignCases {
            ConvertTo-RedactedFixture -Text $Text | Should -BeExactly $Text
        }

        It 'removes the fake token and the SAS-like query string of a canary' {
            $canary = ('{"url":"https://stscratchdemo01.blob.core.windows.net/c/b?sv=2022-11-02&' + $script:Sig + 'AbCdEfGhIjKl%2Bmno&se=2026-10-30","note":"done"}')
            $result = ConvertTo-RedactedFixture -Text $canary
            $result | Should -Not -Match ([regex]::Escape($script:Sig))
            $result | Should -Not -Match 'AbCdEf'
            $result | Should -Not -Match 'sv='
            $result | Should -BeExactly '{"url":"https://<host-1>/c/b","note":"done"}'
        }
    }

    Context 'the registry that several calls share' {
        It 'continues the numbering and reuses a placeholder across calls' {
            $registry = @{}
            ConvertTo-RedactedFixture -Text "$script:G1" -Registry $registry | Should -BeExactly '<guid-1>'
            ConvertTo-RedactedFixture -Text "$script:G2 $script:G1" -Registry $registry | Should -BeExactly '<guid-2> <guid-1>'
        }

        It 'numbers each kind on its own and covers every kind' {
            $registry = @{}
            $null = ConvertTo-RedactedFixture -Text "$script:G1 a.azure.com alice@contoso.com 203.0.113.45 rg-a" -KnownName 'rg-a' -Registry $registry
            ConvertTo-RedactedFixture -Text "$script:G2 b.azure.com bob@contoso.com 203.0.113.46 vault-a" -KnownName 'vault-a' -Registry $registry |
                Should -BeExactly '<guid-2> <host-2> <email-2> <ip-2> <name-2>'
        }

        It 'starts again at one in every call that has no registry' {
            ConvertTo-RedactedFixture -Text $script:G2 | Should -BeExactly '<guid-1>'
            ConvertTo-RedactedFixture -Text $script:G1 | Should -BeExactly '<guid-1>'
        }

        It 'shares one placeholder across letter case even when the registry compares its keys with case' {
            # A Hashtable made by .NET compares its keys with case, unlike the @{} literal.
            $registry = [System.Activator]::CreateInstance([System.Collections.Hashtable])
            ConvertTo-RedactedFixture -Text "$script:G1 $($script:G1.ToUpperInvariant())" -Registry $registry | Should -BeExactly '<guid-1> <guid-1>'
        }

        It 'never puts a value it replaced into the text it returns' {
            $registry = @{}
            $result = ConvertTo-RedactedFixture -Text "$script:G1 alice@contoso.com rg-scratch-demo 203.0.113.45 a.azure.com" -KnownName 'rg-scratch-demo' -Registry $registry
            foreach ($value in @($script:G1, 'alice', 'contoso', 'rg-scratch-demo', '203.0.113.45', 'azure.com')) {
                $result | Should -Not -Match ([regex]::Escape($value))
            }
        }
    }

    Context 'what it refuses' {
        It 'throws for <Name>, names the class and never the value' -ForEach $script:RefusedCases {
            $failure = Get-Failure { ConvertTo-RedactedFixture -Text $Text -KnownName $KnownName }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            $failure.Exception.Message | Should -BeExactly "Redaction left a $Class in the fixture."
        }

        # A KNOWN LIMITATION, pinned on purpose. The tail of a package version such as 4.19.0-3ubuntu0.22.04.1 is 0.22.04.1, which
        # the loose leak pattern reads as an IPv4 address; the exact replacement pattern correctly leaves a number that is glued to
        # letters alone. A version is not an address, but the leak check stays loose on purpose: shape the query, so that such
        # text never reaches the redactor, and do not "fix" the leak pattern.
        It 'refuses a package version whose tail reads as an IPv4 address (a known limitation: shape the query instead)' {
            $version = '4.19.0-3ubuntu' + '0.22.04.1'
            $text = '{"FixedVersion":"' + $version + '"}'
            [regex]::IsMatch($text, (Get-FixtureRule).Ipv4) | Should -BeFalse
            @(Get-FixtureLeak -Text $text) | Should -Be @('IPv4 address')
            $failure = Get-Failure { ConvertTo-RedactedFixture -Text $text }
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            $failure.Exception.Message | Should -BeExactly 'Redaction left a IPv4 address in the fixture.'
        }

        It 'throws for the first class in a fixed order when several remain' {
            $text = '{"a":"a3f2a9c1e-7b4d-4e8a-9c53-1d2e3f4a5b6c","b":"1.2.3.4.5","c":"' + $script:Sig + 'abc"}'
            $failure = Get-Failure { ConvertTo-RedactedFixture -Text $text }
            $failure.Exception.Message | Should -BeExactly 'Redaction left a GUID in the fixture.'
        }

        It 'throws when a listed name survives in an unanticipated form' {
            $failure = Get-Failure { ConvertTo-RedactedFixture -Text '{"n":"rg\u002dscratch\u002ddemo"}' -KnownName 'rg-scratch-demo' }
            $failure.Exception.Message | Should -BeExactly 'Redaction left a known name in the fixture.'
        }
    }
}

Describe 'Get-FixtureLeak' {
    It 'returns nothing for clean text and for placeholders' {
        @(Get-FixtureLeak -Text '{"a":"<guid-1>","b":"https://<host-1>/x","c":"<name-2>","d":"https://learn.microsoft.com/x"}' -KnownName 'host').Count | Should -Be 0
        @(Get-FixtureLeak -Text '').Count | Should -Be 0
    }

    It 'returns the class of every leak once, in a fixed order, and never a value' {
        $classes = @(Get-FixtureLeak -Text "x $script:G1 and 203.0.113.45 and stscratch.blob.core.windows.net and alice@contoso.com and rg-scratch-demo and ${script:Sig}abc and $script:G2" -KnownName 'rg-scratch-demo')
        $classes | Should -Be @('GUID', 'IPv4 address', 'Azure or Microsoft host', 'email address', 'known name', 'secret')
    }

    It 'sees a leak that is written with escapes' {
        @(Get-FixtureLeak -Text '{"a":"https:\/\/example.org\/x"}') | Should -Be @('URL')
    }

    It 'finds a listed name that is written percent-encoded, as it did before the redactor replaced that spelling' {
        @(Get-FixtureLeak -Text $script:ImageLower -KnownName $script:ImageName) | Should -Be @('known name')
        @(Get-FixtureLeak -Text $script:ImageUpper -KnownName $script:ImageName) | Should -Be @('known name')
        @(Get-FixtureLeak -Text '%2fassessments%2f<name-1>' -KnownName $script:ImageName).Count | Should -Be 0
    }

    It 'does not throw' {
        { Get-FixtureLeak -Text "$script:G1 1.2.3.4" } | Should -Not -Throw
    }
}

Describe 'Get-FixtureKnownForm' {
    It 'lists a name as written and percent-encoded, the longest first, each with the name it stands for' {
        $forms = @(Get-FixtureKnownForm -KnownName $script:ImageName)
        $forms.Count | Should -Be 2
        $forms[0].Text | Should -BeExactly $script:ImageUpper
        $forms[1].Text | Should -BeExactly $script:ImageName
        @($forms | ForEach-Object { $_.Name } | Select-Object -Unique) | Should -Be @($script:ImageName)
    }

    It 'lists a name that has nothing to escape once, whatever its letters and unreserved marks' -ForEach @(
        @{ Value = 'stscratchdemo01' }
        @{ Value = 'rg-a_b.c~d' }
    ) {
        $forms = @(Get-FixtureKnownForm -KnownName $Value)
        $forms.Count | Should -Be 1
        $forms[0].Text | Should -BeExactly $Value
        $forms[0].Name | Should -BeExactly $Value
    }

    It 'writes the percent-encoded form of a name with <Name> as <Encoded>' -ForEach $script:EncodedFormCases {
        $forms = @(Get-FixtureKnownForm -KnownName $Value)
        $forms.Count | Should -Be 2
        $forms[0].Text | Should -BeExactly $Encoded
        $forms[0].Name | Should -BeExactly $Value
    }

    It 'orders the forms of several names by length, the literals and the encoded forms together, the longest first' {
        $forms = @(Get-FixtureKnownForm -KnownName @('abc:de', 'abcdefg'))
        @($forms | ForEach-Object { $_.Text }) | Should -Be @('abc%3Ade', 'abcdefg', 'abc:de')
        @($forms | ForEach-Object { $_.Name }) | Should -Be @('abc:de', 'abcdefg', 'abc:de')
    }

    It 'gives a form that two names would share to the name that is written that way' {
        $forms = @(Get-FixtureKnownForm -KnownName @('a b-c', 'a%20b-c'))
        @($forms | ForEach-Object { $_.Text }) | Should -Be @('a%2520b-c', 'a%20b-c', 'a b-c')
        $shared = @($forms | Where-Object { $_.Text -ceq 'a%20b-c' })
        $shared.Count | Should -Be 1
        $shared[0].Name | Should -BeExactly 'a%20b-c'
    }

    It 'lists names that differ only in letter case once' {
        @(Get-FixtureKnownForm -KnownName @('rg:one', 'RG:ONE')).Count | Should -Be 2
    }

    It 'lists nothing when no name is listed' {
        @(Get-FixtureKnownForm).Count | Should -Be 0
        @(Get-FixtureKnownForm -KnownName @('', '  ')).Count | Should -Be 0
    }

    It 'refuses a name shorter than three characters without echoing it' {
        $failure = Get-Failure { Get-FixtureKnownForm -KnownName 'q9' }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.Message | Should -Not -Match 'q9'
    }
}
