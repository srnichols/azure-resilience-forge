#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect shared module: src/scripts/dr-pipeline/lib/ConnectCommon.psm1.
# Every rule that the consumers lean on is pinned here from the public contract and from the shapes of the data, not from the code:
# Get-ConnectApiVersion (one named constant per service, a typed
# ConnectConfigError for any other word, compared ordinally), Test-ConnectSecretFree (the kinds, their limits one under and one over, the walk of
# nested values, never a value in the answer), ConvertTo-ConnectBoundedText (redact, strip query strings and control characters, then bound),
# Get-ConnectProtectedResourceId (the source group and vault from the stage context and explicit SourceVaultId, with no deployment read),
# Assert-NotProtectedResource (a write toward a protected id or a child of it) and New-ConnectCheck (a state that is never
# defaulted). Nothing here reaches Azure: az is a stand-in that records every call, in the scope of ScanEngine.Common where the real
# Invoke-ScanAzRest calls it. Every secret-shaped sample is built at run time from pieces, never written as a literal (the secret scan reads every commit).

BeforeDiscovery {
    # Stable documented API versions are pinned independently of the module.
    $script:ApiVersionRow = @(
        @{ Service = 'hybridcompute'; Expected = '2026-07-15'; Quotes = 'documented Hybrid Compute management API' }
        @{ Service = 'recoveryservices'; Expected = '2026-07-01'; Quotes = 'documented Recovery Services management API' }
        @{ Service = 'recoveryservicesbackup'; Expected = '2026-10-01'; Quotes = 'documented Recovery Services Backup API' }
        @{ Service = 'storage'; Expected = '2026-04-01'; Quotes = 'documented Storage management API' }
        @{ Service = 'storagemover'; Expected = '2024-07-01'; Quotes = 'documented Storage Mover API' }
        @{ Service = 'storagesync'; Expected = '2022-09-01'; Quotes = 'documented Storage Sync API' }
        @{ Service = 'keyvault'; Expected = '2024-11-01'; Quotes = 'documented Key Vault management API' }
        @{ Service = 'authorization'; Expected = '2022-04-01'; Quotes = 'documented Authorization API' }
        @{ Service = 'defenderpricing'; Expected = '2024-01-01'; Quotes = 'documented Defender pricing API' }
        @{ Service = 'azurelocal'; Expected = '2024-04-01'; Quotes = 'documented Azure Local API' }
        @{ Service = 'resources'; Expected = '2025-04-01'; Quotes = 'documented Resources API' }
        @{ Service = 'compute'; Expected = '2026-04-01'; Quotes = 'documented Virtual Machines and Run Command API version' }
        @{ Service = 'keyvaultdata'; Expected = '2025-07-01'; Quotes = 'documented Key Vault data-plane API version' }
    )
    $script:UnknownServiceRow = @(
        @{ Case = 'an empty string'; Kind = 'text'; Text = '' }
        @{ Case = 'a space'; Kind = 'text'; Text = ' ' }
        @{ Case = 'a service that the module does not hold'; Kind = 'text'; Text = 'network' }
        @{ Case = 'upper case'; Kind = 'text'; Text = 'STORAGE' }
        @{ Case = 'a capital letter'; Kind = 'text'; Text = 'Storage' }
        @{ Case = 'a trailing space'; Kind = 'text'; Text = 'storage ' }
        @{ Case = 'a leading space'; Kind = 'text'; Text = ' storage' }
        @{ Case = 'a trailing line feed'; Kind = 'text'; Text = "storage`n" }
        @{ Case = 'a zero-width space inside the word'; Kind = 'zwsp'; Text = 'storage' }
        @{ Case = 'a soft hyphen after the word'; Kind = 'shy'; Text = 'storage' }
        @{ Case = 'the Kelvin sign in place of the k of keyvault'; Kind = 'kelvin'; Text = 'keyvault' }
        @{ Case = 'the plan name of the service with a space'; Kind = 'text'; Text = 'storage mover' }
        @{ Case = 'a member name of a dictionary (Count)'; Kind = 'text'; Text = 'Count' }
        @{ Case = 'a member name of a dictionary (Keys)'; Kind = 'text'; Text = 'Keys' }
        @{ Case = 'a member name of a dictionary (Item)'; Kind = 'text'; Text = 'Item' }
        @{ Case = 'a wildcard'; Kind = 'text'; Text = '*' }
        @{ Case = 'two services'; Kind = 'text'; Text = 'storage,keyvault' }
    )
    $script:CheckStateRow = @(
        @{ State = 'pass' }
        @{ State = 'fail' }
        @{ State = 'unavailable' }
        @{ State = 'not-applicable' }
    )
    $script:BadStateRow = @(
        @{ Case = 'an empty state'; Kind = 'text'; Text = '' }
        @{ Case = 'the word with a capital'; Kind = 'text'; Text = 'Pass' }
        @{ Case = 'upper case'; Kind = 'text'; Text = 'PASS' }
        @{ Case = 'a state that is not in the set'; Kind = 'text'; Text = 'passed' }
        @{ Case = 'a state that is not in the set (skipped)'; Kind = 'text'; Text = 'skipped' }
        @{ Case = 'unknown'; Kind = 'text'; Text = 'unknown' }
        @{ Case = 'a trailing space'; Kind = 'text'; Text = 'pass ' }
        @{ Case = 'a trailing line feed'; Kind = 'text'; Text = "fail`n" }
        @{ Case = 'a zero-width space inside'; Kind = 'zwsp'; Text = 'unavailable' }
        @{ Case = 'a soft hyphen inside'; Kind = 'shy'; Text = 'not-applicable' }
        @{ Case = 'an underscore for the hyphen'; Kind = 'text'; Text = 'not_applicable' }
        @{ Case = 'the words of two states'; Kind = 'text'; Text = 'pass,fail' }
    )
    $script:BadCheckIdRow = @(
        @{ Case = 'an empty id'; Text = '' }
        @{ Case = 'a space inside'; Text = 'arc agent' }
        @{ Case = 'a leading space'; Text = ' arc-agent' }
        @{ Case = 'a line feed at the end'; Text = "arc-agent`n" }
        @{ Case = 'a slash'; Text = 'arc/agent' }
        @{ Case = 'a dot segment'; Text = '../arc' }
        @{ Case = 'a leading hyphen'; Text = '-arc' }
        @{ Case = 'a question mark'; Text = 'arc?x=1' }
        @{ Case = 'a name of 101 characters'; Text = ('a' * 101) }
    )
    $script:SecretPositiveRow = @(
        @{ Name = 'a private key block'; Sample = 'pem'; Kind = 'private-key' }
        @{ Name = 'an RSA private key block'; Sample = 'pem-rsa'; Kind = 'private-key' }
        @{ Name = 'an EC private key block'; Sample = 'pem-ec'; Kind = 'private-key' }
        @{ Name = 'an encrypted private key block'; Sample = 'pem-encrypted'; Kind = 'private-key' }
        @{ Name = 'an OpenSSH private key block'; Sample = 'pem-openssh'; Kind = 'private-key' }
        @{ Name = 'the header of a private key alone'; Sample = 'pem-header'; Kind = 'private-key' }
        @{ Name = 'a storage connection string with the account key'; Sample = 'account-key'; Kind = 'account-key' }
        @{ Name = 'the account key in lower case'; Sample = 'account-key-lower'; Kind = 'account-key' }
        @{ Name = 'the account key of one character'; Sample = 'account-key-one'; Kind = 'account-key' }
        @{ Name = 'a SAS query string'; Sample = 'sas'; Kind = 'sas' }
        @{ Name = 'a SAS signature that is percent-encoded'; Sample = 'sas-escaped'; Kind = 'sas' }
        @{ Name = 'a signature of 20 characters'; Sample = 'sas-20'; Kind = 'sas' }
        @{ Name = 'a signature in upper case letters'; Sample = 'sas-upper'; Kind = 'sas' }
        @{ Name = 'a JWT'; Sample = 'jwt'; Kind = 'jwt' }
        @{ Name = 'a JWT after the word Bearer'; Sample = 'jwt-bearer'; Kind = 'jwt' }
        @{ Name = 'a JWT with a payload of 5 characters'; Sample = 'jwt-payload-5'; Kind = 'jwt' }
        @{ Name = 'a JWT with a header of 5 characters after eyJ'; Sample = 'jwt-header-5'; Kind = 'jwt' }
        @{ Name = 'a JWT with no signature'; Sample = 'jwt-unsigned'; Kind = 'jwt' }
        @{ Name = 'a base64 run of 200 characters'; Sample = 'base64-200'; Kind = 'credential-blob' }
        @{ Name = 'a base64 run of 201 characters'; Sample = 'base64-201'; Kind = 'credential-blob' }
        @{ Name = 'a base64 run of 4000 characters with padding'; Sample = 'base64-padded'; Kind = 'credential-blob' }
        @{ Name = 'a base64 run inside a sentence'; Sample = 'base64-in-text'; Kind = 'credential-blob' }
        @{ Name = 'an XML document of 200 characters'; Sample = 'xml-200'; Kind = 'credential-blob' }
        @{ Name = 'an XML document of 500 characters'; Sample = 'xml-500'; Kind = 'credential-blob' }
        @{ Name = 'the opening tag of a vault credential file'; Sample = 'marker-vault'; Kind = 'credential-blob' }
        @{ Name = 'the management certificate element of a vault credential file'; Sample = 'marker-certificate'; Kind = 'credential-blob' }
    )
    $script:SecretCleanRow = @(
        @{ Name = 'a certificate block (no private key)'; Sample = 'certificate' }
        @{ Name = 'a public key block'; Sample = 'public-key' }
        @{ Name = 'prose that names a private key'; Sample = 'prose-private-key' }
        @{ Name = 'a connection string with no account key'; Sample = 'connection-no-key' }
        @{ Name = 'an account key with no value'; Sample = 'account-key-empty' }
        @{ Name = 'a signature of 19 characters'; Sample = 'sas-19' }
        @{ Name = 'a word that ends in sig with a long value'; Sample = 'design-word' }
        @{ Name = 'eyJ with 4 characters in the header'; Sample = 'jwt-header-4' }
        @{ Name = 'a JWT-shaped text with a payload of 4 characters'; Sample = 'jwt-payload-4' }
        @{ Name = 'two parts that look like a JWT but have no second dot'; Sample = 'jwt-two-parts' }
        @{ Name = 'a base64 run of 199 characters'; Sample = 'base64-199' }
        @{ Name = 'a run of 199 characters, a space and 199 more'; Sample = 'base64-two-runs' }
        @{ Name = 'a SHA-256 digest (64 hex digits)'; Sample = 'sha256' }
        @{ Name = 'a SHA-512 digest (128 hex digits)'; Sample = 'sha512' }
        @{ Name = 'an XML document of 199 characters'; Sample = 'xml-199' }
        @{ Name = 'a text of 600 characters with spaces'; Sample = 'long-prose' }
        @{ Name = 'a long resource id'; Sample = 'resource-id' }
        @{ Name = 'a GUID'; Sample = 'guid' }
        @{ Name = 'a URL with no query'; Sample = 'url-plain' }
        @{ Name = 'an empty string'; Sample = 'empty' }
    )
    $script:SecretNameRow = @(
        @{ Name = 'password' }
        @{ Name = 'Password' }
        @{ Name = 'PASSWORD' }
        @{ Name = 'passwd' }
        @{ Name = 'pwd' }
        @{ Name = 'passphrase' }
        @{ Name = 'Passphrase' }
        @{ Name = 'secret' }
        @{ Name = 'clientSecret' }
        @{ Name = 'client_secret' }
        @{ Name = 'client-secret' }
        @{ Name = 'registrationToken' }
        @{ Name = 'registration_token' }
        @{ Name = 'token' }
        @{ Name = 'accessToken' }
        @{ Name = 'refreshToken' }
        @{ Name = 'idToken' }
        @{ Name = 'bearerToken' }
        @{ Name = 'apiKey' }
        @{ Name = 'accountKey' }
        @{ Name = 'sharedAccessKey' }
        @{ Name = 'primaryKey' }
        @{ Name = 'secondaryKey' }
        @{ Name = 'sasToken' }
        @{ Name = 'connectionString' }
        @{ Name = 'securityPin' }
        @{ Name = 'privateKey' }
    )
    $script:SecretNameCleanRow = @(
        @{ Name = 'secretUri' }
        @{ Name = 'secretName' }
        @{ Name = 'passwordPolicy' }
        @{ Name = 'tokenExpiry' }
        @{ Name = 'passphraseSecretName' }
        @{ Name = 'registrationTokenSecretUri' }
        @{ Name = 'keyVaultName' }
        @{ Name = 'description' }
        @{ Name = 'credentialRef' }
        @{ Name = 'pass' }
        @{ Name = 'key' }
        @{ Name = 'tokens' }
    )
    $script:SecretValueRow = @(
        @{ Case = 'a string'; Value = 'hunter2'; Flagged = $true }
        @{ Case = 'a string of one character'; Value = 'x'; Flagged = $true }
        @{ Case = 'an empty string'; Value = ''; Flagged = $false }
        @{ Case = 'a string of spaces'; Value = '   '; Flagged = $false }
        @{ Case = 'a string of a tab and a line feed'; Value = "`t`n"; Flagged = $false }
        @{ Case = 'the number 0'; Value = 0; Flagged = $true }
        @{ Case = 'a number'; Value = 123456; Flagged = $true }
        @{ Case = 'the boolean true'; Value = $true; Flagged = $false }
        @{ Case = 'the boolean false'; Value = $false; Flagged = $false }
        @{ Case = 'an empty list'; Value = @(); Flagged = $false }
        @{ Case = 'an empty table'; Value = @{}; Flagged = $false }
        @{ Case = 'a list of one string'; Value = @('x'); Flagged = $true }
        @{ Case = 'a table with one member'; Value = @{ a = 'x' }; Flagged = $true }
    )
    $script:BoundedRow = @(
        @{ Case = 'a plain text that fits'; Text = 'abc'; Max = 10; Expected = 'abc' }
        @{ Case = 'a text of exactly the limit'; Text = '0123456789'; Max = 10; Expected = '0123456789' }
        @{ Case = 'a text one over the limit'; Text = '0123456789'; Max = 9; Expected = '012345678' }
        @{ Case = 'a limit of one'; Text = 'abc'; Max = 1; Expected = 'a' }
        @{ Case = 'an empty text'; Text = ''; Max = 5; Expected = '' }
        @{ Case = 'a line feed inside a word'; Text = "line1`nline2"; Max = 50; Expected = 'line1line2' }
        @{ Case = 'a carriage return and a line feed'; Text = "a`r`nb"; Max = 50; Expected = 'ab' }
        @{ Case = 'a tab'; Text = "a`tb"; Max = 50; Expected = 'ab' }
        @{ Case = 'a NUL'; Text = "a`0b"; Max = 50; Expected = 'ab' }
        @{ Case = 'an escape character'; Text = "a$([char]0x1B)[31mb"; Max = 50; Expected = 'a[31mb' }
        @{ Case = 'DEL'; Text = "a$([char]0x7F)b"; Max = 50; Expected = 'ab' }
        @{ Case = 'a C1 control (next line)'; Text = "a$([char]0x85)b"; Max = 50; Expected = 'ab' }
        @{ Case = 'a zero-width space'; Text = "a$([char]0x200B)b"; Max = 50; Expected = 'ab' }
        @{ Case = 'a soft hyphen'; Text = "a$([char]0xAD)b"; Max = 50; Expected = 'ab' }
        @{ Case = 'a byte order mark'; Text = "$([char]0xFEFF)ab"; Max = 50; Expected = 'ab' }
        @{ Case = 'a letter with an accent'; Text = "caf$([char]0xE9)"; Max = 50; Expected = "caf$([char]0xE9)" }
        @{ Case = 'a question mark that starts no query'; Text = 'Is it done?'; Max = 50; Expected = 'Is it done?' }
        @{ Case = 'a question mark between words'; Text = 'a?b'; Max = 50; Expected = 'a?b' }
        @{ Case = 'a URL with a query string'; Text = 'GET https://host.example/path?api-version=2026-01-01&x=1 returned 404'; Max = 200; Expected = 'GET https://host.example/path returned 404' }
        @{ Case = 'a relative path with a query string'; Text = 'read /subscriptions/s/resourceGroups/g?api-version=2025-04-01 failed'; Max = 200; Expected = 'read /subscriptions/s/resourceGroups/g failed' }
        @{ Case = 'a query that starts with a dollar sign'; Text = 'GET /x?$filter=a%20b done'; Max = 200; Expected = 'GET /x done' }
        @{ Case = 'a query string before a fragment'; Text = 'https://h.example/p?a=b#frag'; Max = 200; Expected = 'https://h.example/p#frag' }
        @{ Case = 'a query string at the end of the text'; Text = 'see /a/b?x=1'; Max = 200; Expected = 'see /a/b' }
        @{ Case = 'two URLs with query strings'; Text = 'https://a.example/p?x=1 and https://b.example/q?y=2'; Max = 200; Expected = 'https://a.example/p and https://b.example/q' }
        @{ Case = 'a password assignment'; Text = 'login failed: password=hunter2 for user'; Max = 200; Expected = 'login failed: password=[redacted] for user' }
        @{ Case = 'a secret in JSON'; Text = '{"clientSecret":"abc123","x":1}'; Max = 200; Expected = '{"clientSecret":"[redacted]","x":1}' }
        @{ Case = 'a passphrase with a colon and a space'; Text = 'passphrase: opensesame'; Max = 200; Expected = 'passphrase: [redacted]' }
        @{ Case = 'a registration token with another spelling'; Text = 'registration-token=abc and more'; Max = 200; Expected = 'registration-token=[redacted] and more' }
        @{ Case = 'a name that only contains a secret word'; Text = 'secretary=bob'; Max = 200; Expected = 'secretary=bob' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'ConnectCommon.psm1'
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')

    # What the file loads, and the exit code it finds, are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $exitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $script:ExitCodeBefore = [pscustomobject]@{ Set = ($null -ne $exitCode); Value = $(if ($null -ne $exitCode) { $exitCode.Value } else { 0 }) }
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive

    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop

    function New-RunText {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][int]$Length)
        $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
        $builder = [System.Text.StringBuilder]::new($Length)
        for ($index = 0; $index -lt $Length; $index++) { [void]$builder.Append($alphabet[$index % 64]) }
        $builder.ToString()
    }

    function New-Hex {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][int]$Length)
        $text = ''
        while ($text.Length -lt $Length) { $text += [guid]::NewGuid().ToString('N') }
        $text.Substring(0, $Length)
    }

    function New-UniqueJwt {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        ('eyJ' + (New-Hex 14)) + '.' + ('eyJ' + (New-Hex 14)) + '.' + (New-Hex 22)
    }

    function New-Sample {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Name)
        $key = [Convert]::ToBase64String([byte[]](1..64))
        $begin = '-----BEGIN '
        $end = '-----END '
        $body = "`n" + (New-RunText 64) + "`n" + (New-RunText 52) + "`n"
        switch -CaseSensitive ($Name) {
            'pem' { return ($begin + 'PRIVATE KEY-----' + $body + $end + 'PRIVATE KEY-----') }
            'pem-rsa' { return ($begin + 'RSA PRIVATE KEY-----' + $body + $end + 'RSA PRIVATE KEY-----') }
            'pem-ec' { return ($begin + 'EC PRIVATE KEY-----' + $body + $end + 'EC PRIVATE KEY-----') }
            'pem-encrypted' { return ($begin + 'ENCRYPTED PRIVATE KEY-----' + $body + $end + 'ENCRYPTED PRIVATE KEY-----') }
            'pem-openssh' { return ($begin + 'OPENSSH PRIVATE KEY-----' + $body + $end + 'OPENSSH PRIVATE KEY-----') }
            'pem-header' { return ($begin + 'PRIVATE KEY-----') }
            'certificate' { return ($begin + 'CERTIFICATE-----' + $body + $end + 'CERTIFICATE-----') }
            'public-key' { return ($begin + 'PUBLIC KEY-----' + $body + $end + 'PUBLIC KEY-----') }
            'prose-private-key' { return 'Generate a private key on the host and keep it there.' }
            'account-key' { return ('DefaultEndpointsProtocol=https;AccountName=acct;' + 'Account' + 'Key=' + $key + ';EndpointSuffix=core.windows.net') }
            'account-key-lower' { return ('accountname=acct;' + 'account' + 'key=' + $key) }
            'account-key-one' { return ('Account' + 'Key=x;') }
            'account-key-empty' { return ('DefaultEndpointsProtocol=https;AccountName=acct;' + 'Account' + 'Key=;EndpointSuffix=core.windows.net') }
            'connection-no-key' { return 'DefaultEndpointsProtocol=https;AccountName=acct;EndpointSuffix=core.windows.net' }
            'sas' { return ('sv=2024-11-04&ss=b&sp=r&se=2027-01-01T00%3A00%3A00Z&' + 'si' + 'g=' + [Uri]::EscapeDataString([Convert]::ToBase64String([byte[]](1..32)))) }
            'sas-escaped' { return ('?sv=2024-11-04&sr=b&' + 'si' + 'g=' + 'AbCdEf%2BGhIj%2FKlMnOpQrStUvWxYz0123456789%3D') }
            'sas-20' { return ('sv=2024-11-04&' + 'si' + 'g=' + ('A' * 20)) }
            'sas-19' { return ('sv=2024-11-04&' + 'si' + 'g=' + ('A' * 19)) }
            'sas-upper' { return ('sv=2024-11-04&' + 'SI' + 'G=' + (New-RunText 44)) }
            'design-word' { return ('de' + 'si' + 'g=' + ('A' * 60)) }
            'jwt' { return (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.') }
            'jwt-bearer' { return ('Authorization: Bearer ' + (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.')) }
            'jwt-payload-5' { return (@('eyJhbGciOiJIUzI1NiJ9', 'abcde', 'c2lnbmF0dXJl') -join '.') }
            'jwt-payload-4' { return (@('eyJhbGciOiJIUzI1NiJ9', 'abcd', 'c2lnbmF0dXJl') -join '.') }
            'jwt-header-5' { return (@('eyJabcde', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.') }
            'jwt-header-4' { return (@('eyJabcd', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.') }
            'jwt-unsigned' { return (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', '') -join '.') }
            'jwt-two-parts' { return (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0') -join '.') }
            'base64-199' { return (New-RunText 199) }
            'base64-200' { return (New-RunText 200) }
            'base64-201' { return (New-RunText 201) }
            'base64-padded' { return ((New-RunText 4000) + '==') }
            'base64-in-text' { return ('the file begins ' + (New-RunText 260) + ' and ends') }
            'base64-two-runs' { return ((New-RunText 199) + ' ' + (New-RunText 199)) }
            'sha256' { return (New-Hex 64) }
            'sha512' { return (New-Hex 128) }
            'xml-199' { $open = '<?xml version="1.0"?><Doc>'; $close = '</Doc>'; return ($open + ('x ' * 200).Substring(0, 199 - $open.Length - $close.Length) + $close) }
            'xml-200' { $open = '<?xml version="1.0"?><Doc>'; $close = '</Doc>'; return ($open + ('x ' * 200).Substring(0, 200 - $open.Length - $close.Length) + $close) }
            'xml-500' { $open = '<?xml version="1.0"?><Doc>'; $close = '</Doc>'; return ($open + ('x ' * 300).Substring(0, 500 - $open.Length - $close.Length) + $close) }
            'marker-vault' { return '<RSAKeyVaultCredentials Id="1">x</RSAKeyVaultCredentials>' }
            'marker-certificate' { return '<ManagementCertificate>abc</ManagementCertificate>' }
            'long-prose' { return (('the quick brown fox jumps over the lazy dog ' * 14).Substring(0, 600)) }
            'resource-id' { return ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-demo/providers/Microsoft.RecoveryServices/vaults/rsv-demo/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-demo;vm-demo/protectedItems/VM;iaasvmcontainerv2;rg-demo;vm-demo') }
            'guid' { return '3f2504e0-4f89-11d3-9a0c-0305e82c3301' }
            'url-plain' { return 'https://learn.microsoft.com/en-us/azure/backup/backup-support-matrix-mars-agent' }
            'empty' { return '' }
            default { throw "no sample named $Name" }
        }
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-FindingPair {
        param([Parameter(Mandatory)]$Result)
        @($Result.findings | ForEach-Object { '{0}|{1}' -f $_.path, $_.kind } | Sort-Object)
    }

    # ---- the stand-in for az, in the scope of ScanEngine.Common, where the real Invoke-ScanAzRest calls it ----
    function Get-AzFailureText {
        param([Parameter(Mandatory)][int]$Status, [Parameter(Mandatory)][string]$Code)
        $phrase = @{ 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 429 = 'Too Many Requests'; 500 = 'Internal Server Error' }[$Status]
        'ERROR: {0}({{"error":{{"code":"{1}","message":"the service answered"}}}})' -f $phrase, $Code
    }

    function Invoke-FakeAz {
        param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string[]]$Argument)
        $State.Calls.Add(($Argument -join ' '))
        $url = ''
        for ($index = 0; $index -lt $Argument.Count - 1; $index++) { if ([string]::Equals($Argument[$index], '--url', [System.StringComparison]::Ordinal)) { $url = $Argument[$index + 1] } }
        foreach ($route in $State.Routes) {
            if ($url -notmatch $route.Pattern) { continue }
            if ($route.ContainsKey('Status')) { $global:LASTEXITCODE = 1; return (Get-AzFailureText -Status $route.Status -Code $route.Code) }
            $global:LASTEXITCODE = 0
            return (ConvertTo-Json -InputObject $route.Body -Depth 12 -Compress)
        }
        $global:LASTEXITCODE = 1
        Get-AzFailureText -Status 404 -Code 'ResourceNotFound'
    }

    $script:Az = [pscustomobject]@{ Calls = [System.Collections.Generic.List[string]]::new(); Routes = [System.Collections.Generic.List[hashtable]]::new() }
    $azState = $script:Az
    $azHandler = ${function:Invoke-FakeAz}
    Mock az -ModuleName ScanEngine.Common -MockWith ({ & $azHandler $azState @($args | ForEach-Object { "$_" }) }.GetNewClosure())

    $script:Sub = '00000000-0000-0000-0000-000000000001'
    $script:Group = 'rg-synthetic'
    $script:GroupId = "/subscriptions/$script:Sub/resourceGroups/$script:Group"
    $script:VaultId = "$script:GroupId/providers/Microsoft.RecoveryServices/vaults/rsv-test-a"
    $script:StorageId = "$script:GroupId/providers/Microsoft.Storage/storageAccounts/sttesta"
    $script:Context = [pscustomobject]@{
        RunId = 'connect-test'
        SubscriptionId = $script:Sub
        SourceCellRg = $script:Group
        DeadlineUtc = [datetime]::UtcNow.AddMinutes(30)
    }
}

AfterAll {
    $global:LASTEXITCODE = $script:ExitCodeBefore.Value
    if (-not $script:ExitCodeBefore.Set) { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
    Exit-NoAzureGuard -Saved $script:NoAzure
    # Only what this file loaded is removed, and the modules that it did not load are made read-only while it happens: removing one module removes the
    # modules that only it imported, and a lib that another file holds must stay.
    $root = [System.IO.Path]::GetFullPath($script:RepoRoot)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try { if ($since.Count -gt 0) { Remove-Module -Name $since -ErrorAction SilentlyContinue } }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
}

Describe 'ConnectCommon.psm1 as a module' {

    It 'exports the public helper functions and nothing else' {
        $module = Get-Module -Name ConnectCommon
        @($module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('Assert-NotProtectedResource', 'ConvertTo-ConnectBoundedText', 'Get-ConnectApiVersion', 'Get-ConnectErrorRecord', 'Get-ConnectKeyVaultUri', 'Get-ConnectProtectedResourceId', 'Initialize-ConnectPrivateDirectory', 'New-ConnectCheck', 'Test-ConnectSecretFree')
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'has the parameters of <Function> that the plan names: <Parameters>' -ForEach @(
        @{ Function = 'Get-ConnectApiVersion'; Parameters = 'Service[String]*' }
        @{ Function = 'Test-ConnectSecretFree'; Parameters = 'InputObject[Object]*' }
        @{ Function = 'ConvertTo-ConnectBoundedText'; Parameters = 'Text[String]*, MaxChars[Int32]*' }
        @{ Function = 'Get-ConnectProtectedResourceId'; Parameters = 'Context[PSObject]*, SourceVaultId[String]*' }
        @{ Function = 'Assert-NotProtectedResource'; Parameters = 'ResourceId[String]*, ProtectedId[String[]]*, Method[String]' }
        @{ Function = 'New-ConnectCheck'; Parameters = 'Id[String], State[String], Reason[String]' }
        @{ Function = 'Get-ConnectErrorRecord'; Parameters = 'Id[String]*, Message[String]*' }
        @{ Function = 'Get-ConnectKeyVaultUri'; Parameters = 'VaultName[String]*, SecretName[String]*, Suffix[String]' }
        @{ Function = 'Initialize-ConnectPrivateDirectory'; Parameters = '' }
    ) {
        $command = Get-Command -Name $Function -Module ConnectCommon
        $common = @([System.Management.Automation.Cmdlet]::CommonParameters) + @([System.Management.Automation.Cmdlet]::OptionalCommonParameters)
        $actual = foreach ($entry in $command.Parameters.GetEnumerator()) {
            if ($entry.Key -cin $common) { continue }
            $mandatory = @($entry.Value.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0
            '{0}[{1}]{2}' -f $entry.Key, $entry.Value.ParameterType.Name, $(if ($mandatory) { '*' } else { '' })
        }
        ($actual -join ', ') | Should -BeExactly $Parameters
    }

    It 'is plain ASCII' {
        [regex]::IsMatch($script:ModuleText, '[^\x00-\x7F]') | Should -BeFalse
    }

    It 'calls no cmdlet that writes: nothing it does can log a token, a query string or an answer' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $writers = @('Write-Host', 'Write-Output', 'Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Warning', 'Write-Error', 'Out-Host', 'Out-File', 'Out-String', 'Set-Content', 'Add-Content', 'Tee-Object', 'Start-Transcript')
        $found = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -and $_ -in $writers })
        $found | Should -Be @()
    }

    It 'defines no class: a typed error is an ErrorRecord that carries a name' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Add-Type' }, $true)).Count | Should -Be 0
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeDefinitionAst] }, $true)).Count | Should -Be 0
    }

    It 'holds no deletion: no Remove-Item and no Delete call (a removal is never this module''s)' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -imatch '^(Remove-Item|Remove-Module|rm|del|rmdir)$' }, $true)).Count | Should -Be 0
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -imatch '^Delete$' }, $true)).Count | Should -Be 0
    }

    It 'imports no Azure wrapper or private environment module' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $imports = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Import-Module' }, $true))
        $imports.Count | Should -Be 0
    }

    It 'holds no concrete GUID, region or source resource name; callers pass every value explicitly' {
        $guid = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
        @([regex]::Matches($script:ModuleText, $guid) | ForEach-Object { $_.Value } | Where-Object { $_ -ne '00000000-0000-0000-0000-000000000000' }).Count | Should -Be 0
        foreach ($pattern in @('rg-forge', 'rsv-forge', 'stforge', 'demo-001', 'rg-demo', '\bwestus\d?\b', '\beastus\d?\b', '\bnortheurope\b', '\bwesteurope\b')) {
            [regex]::IsMatch($script:ModuleText, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) | Should -BeFalse -Because "the module must not hold the pattern $pattern"
        }
    }

    It 'passes the pattern scan of the harness (no Write-Host in a library function, no empty catch, no token written)' {
        { Assert-NoForbiddenPatterns -Path $script:ModulePath } | Should -Not -Throw
    }

    It 'is clean for PSScriptAnalyzer at Error and Warning' {
        $findings = @(Invoke-ScriptAnalyzer -Path $script:ModulePath -Severity Error, Warning -ExcludeRule PSAvoidUsingWriteHost, PSUseBOMForUnicodeEncodedFile)
        ($findings | ForEach-Object { '{0}:{1}' -f $_.RuleName, $_.Line }) | Should -Be @()
    }

    It 'writes nothing to any stream when it is called: a token that it was given never reaches a log' {
        $jwt = New-UniqueJwt
        $streams = & {
            [void](Test-ConnectSecretFree -InputObject @{ password = $jwt; note = $jwt })
            [void](ConvertTo-ConnectBoundedText -Text "failed with $jwt" -MaxChars 100)
            [void](New-ConnectCheck -Id 'canary-check' -State 'fail' -Reason "failed with $jwt")
            [void](Get-Failure { Get-ConnectApiVersion -Service $jwt })
            [void](Get-Failure { Assert-NotProtectedResource -ResourceId $jwt -ProtectedId @($script:VaultId) })
        } 2>&1 3>&1 4>&1 5>&1 6>&1
        @($streams).Count | Should -Be 0
    }
}

Describe 'Get-ConnectApiVersion' {

    It 'returns <Expected> for the service <Service> (Learn: <Quotes>)' -ForEach $script:ApiVersionRow {
        $version = Get-ConnectApiVersion -Service $Service
        $version | Should -BeOfType ([string])
        $version | Should -BeExactly $Expected
    }

    It 'returns a date of the form yyyy-MM-dd, with -preview only where it is written, for <Service>' -ForEach $script:ApiVersionRow {
        (Get-ConnectApiVersion -Service $Service) | Should -MatchExactly '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$'
    }

    It 'raises the typed ConnectConfigError for <Case>, and its message holds neither the word nor a name' -ForEach $script:UnknownServiceRow {
        $word = switch ($Kind) {
            'zwsp' { $Text.Insert(4, [string][char]0x200B) }
            'shy' { $Text + [char]0xAD }
            'kelvin' { [string][char]0x212A + $Text.Substring(1) }
            default { $Text }
        }
        $failure = Get-Failure { Get-ConnectApiVersion -Service $word }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        if ($word.Length -gt 3) { $failure.Exception.Message.Contains($word) | Should -BeFalse }
    }

    It 'raises ConnectConfigError for a service that is not given: a null service is a refusal too' {
        $failure = Get-Failure { Get-ConnectApiVersion -Service ([string]::new('')) }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $nullFailure = Get-Failure { & (Get-Module ConnectCommon) { Get-ConnectApiVersion -Service $args[0] } ([NullString]::Value) }
        $nullFailure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'names the unknown service in no part of the error' {
        $marker = 'distinct-service-marker'
        $failure = Get-Failure { Get-ConnectApiVersion -Service $marker }
        ($failure.Exception.Message + $failure.FullyQualifiedErrorId + $failure.TargetObject) | Should -Not -Match 'distinct-service-marker'
    }

    It 'holds exactly the thirteen services of the public module, and no network service' {
        # ExpressRoute circuits and VPN connections are read through Resource Graph, so no direct-network constant exists.
        $keys = & (Get-Module ConnectCommon) { @($script:ApiVersion.Keys) }
        @($keys | Sort-Object).Count | Should -Be 13
        @($keys | Sort-Object) | Should -Be @('authorization', 'azurelocal', 'compute', 'defenderpricing', 'hybridcompute', 'keyvault', 'keyvaultdata', 'recoveryservices', 'recoveryservicesbackup', 'resources', 'storage', 'storagemover', 'storagesync')
        $keys | Should -Not -Contain 'network'
    }
}

Describe 'Get-ConnectErrorRecord, the typed-error builder that the modules share' {

    It 'returns an ErrorRecord whose FullyQualifiedErrorId is the name that it was given, with the fixed message and an invalid-operation category' {
        $record = Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A fixed message.'
        $record | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $record.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $record.Exception.Message | Should -BeExactly 'A fixed message.'
        $record.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::InvalidOperation)
        $record.TargetObject | Should -BeNullOrEmpty
    }

    It 'is thrown with throw and then raises the error under that name' {
        { throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'A secret was found.') } | Should -Throw -ErrorId 'ConnectSecretError' -ExpectedMessage 'A secret was found.'
    }

    It 'refuses an empty name and an empty message: both are mandatory' {
        { Get-ConnectErrorRecord -Id '' -Message 'x' } | Should -Throw
        { Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message '' } | Should -Throw
    }
}

Describe 'Get-ConnectKeyVaultUri, the builder of a Key Vault secret address' {

    It 'builds the data-plane address of a secret with the api-version of the key keyvaultdata' {
        $version = Get-ConnectApiVersion -Service keyvaultdata
        Get-ConnectKeyVaultUri -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' | Should -BeExactly "https://kv-synthetic.vault.azure.net/secrets/mars-passphrase?api-version=$version"
        $version | Should -BeExactly '2025-07-01'
    }

    It 'puts the suffix between the secret name and the query' {
        Get-ConnectKeyVaultUri -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' -Suffix '/versions' | Should -BeExactly 'https://kv-synthetic.vault.azure.net/secrets/mars-passphrase/versions?api-version=2025-07-01'
    }

    It 'accepts a vault name of 3 and of 24 characters and a secret name of 1 and of 127 characters' {
        Get-ConnectKeyVaultUri -VaultName 'abc' -SecretName 'a' | Should -BeExactly 'https://abc.vault.azure.net/secrets/a?api-version=2025-07-01'
        $vault = 'a' + ('b' * 22) + 'c'
        $secret = 'S' * 127
        Get-ConnectKeyVaultUri -VaultName $vault -SecretName $secret | Should -BeExactly "https://$vault.vault.azure.net/secrets/${secret}?api-version=2025-07-01"
    }

    It 'raises ConnectConfigError for the vault name <Case>, and the message names no value' -ForEach @(
        @{ Case = 'of 2 characters'; Name = 'ab' }
        @{ Case = 'of 25 characters'; Name = ('a' * 25) }
        @{ Case = 'that starts with a digit'; Name = '1vault' }
        @{ Case = 'that starts with a hyphen'; Name = '-vault' }
        @{ Case = 'that ends with a hyphen'; Name = 'vault-' }
        @{ Case = 'that holds a dot (another host)'; Name = 'vault.evil' }
        @{ Case = 'that holds a slash'; Name = 'vault/secrets' }
        @{ Case = 'that holds a space'; Name = 'my vault' }
        @{ Case = 'that holds a query'; Name = 'vault?x=1' }
        @{ Case = 'with a trailing line feed'; Name = "vault-name`n" }
    ) {
        $failure = & { try { [void](Get-ConnectKeyVaultUri -VaultName $Name -SecretName 'a-secret') } catch { $_ } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        if ($Name.Length -gt 3) { $failure.Exception.Message.Contains($Name.Trim()) | Should -BeFalse }
    }

    It 'raises ConnectConfigError for the secret name <Case>' -ForEach @(
        @{ Case = 'of 128 characters'; Name = ('s' * 128) }
        @{ Case = 'that holds a dot'; Name = 'a.b' }
        @{ Case = 'that holds an underscore'; Name = 'a_b' }
        @{ Case = 'that holds a slash'; Name = 'a/b' }
        @{ Case = 'that is a dot segment'; Name = '..' }
        @{ Case = 'that holds a space'; Name = 'a b' }
        @{ Case = 'with a trailing line feed'; Name = "secret`n" }
    ) {
        $failure = & { try { [void](Get-ConnectKeyVaultUri -VaultName 'kv-synthetic' -SecretName $Name) } catch { $_ } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'refuses an empty vault name and an empty secret name at the binder: both are mandatory text' {
        { Get-ConnectKeyVaultUri -VaultName '' -SecretName 'a-secret' } | Should -Throw
        { Get-ConnectKeyVaultUri -VaultName 'kv-synthetic' -SecretName '' } | Should -Throw
    }
}

Describe 'Initialize-ConnectPrivateDirectory, the maker of a directory that only the current user can read' {

    BeforeAll { $script:MadeDirectory = [System.Collections.Generic.List[string]]::new() }
    AfterAll { foreach ($made in $script:MadeDirectory) { Remove-Item -LiteralPath $made -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'creates a new directory under the temp folder with a name that nobody can guess, and a second call makes another one' {
        $first = Initialize-ConnectPrivateDirectory
        $second = Initialize-ConnectPrivateDirectory
        $script:MadeDirectory.Add($first)
        $script:MadeDirectory.Add($second)
        Test-Path -LiteralPath $first -PathType Container | Should -BeTrue
        Test-Path -LiteralPath $second -PathType Container | Should -BeTrue
        $first | Should -Not -BeExactly $second
        (Split-Path -Parent $first) | Should -BeExactly ([System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd([System.IO.Path]::DirectorySeparatorChar))
        (Split-Path -Leaf $first) | Should -MatchExactly '^forge-connect-[0-9a-f]{32}$'
        @(Get-ChildItem -LiteralPath $first -Force).Count | Should -Be 0
    }

    It 'gives the current user alone the access: the ACL with the inheritance cut on Windows, the mode 700 elsewhere' {
        $path = Initialize-ConnectPrivateDirectory
        $script:MadeDirectory.Add($path)
        if ($IsWindows) {
            $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.DirectoryInfo]::new($path))
            $acl.AreAccessRulesProtected | Should -BeTrue
            $rule = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
            $rule.Count | Should -Be 1
            $rule[0].IdentityReference.Value | Should -BeExactly ([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
            $rule[0].AccessControlType | Should -Be ([System.Security.AccessControl.AccessControlType]::Allow)
            ($rule[0].FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) | Should -Be ([System.Security.AccessControl.FileSystemRights]::FullControl)
            $rule[0].InheritanceFlags | Should -Be ([System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit') -Because 'the files that a call writes into the folder inherit the one rule'
            $rule[0].PropagationFlags | Should -Be ([System.Security.AccessControl.PropagationFlags]::None)
        }
        else {
            [System.IO.File]::GetUnixFileMode($path) | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
    }
}

Describe 'New-ConnectCheck' {

    It 'builds a check for the state <State> with the three members id, state and reason, in that order' -ForEach $script:CheckStateRow {
        $check = New-ConnectCheck -Id 'arc-agent' -State $State -Reason 'agent-offline'
        $check | Should -BeOfType ([pscustomobject])
        @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason')
        $check.id | Should -BeExactly 'arc-agent'
        $check.state | Should -BeExactly $State
        $check.reason | Should -BeExactly 'agent-offline'
    }

    It 'gives an empty reason when none is given' {
        $check = New-ConnectCheck -Id 'mars-registered' -State 'pass'
        $check.reason | Should -BeExactly ''
        $check.reason | Should -BeOfType ([string])
    }

    It 'never defaults to pass: a check with no state is refused with ConnectConfigError and no check comes back' {
        $made = @{ Check = $null }
        $failure = Get-Failure { $made.Check = New-ConnectCheck -Id 'arc-agent' }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $made.Check | Should -BeNullOrEmpty
    }

    It 'refuses a check with no id' {
        (Get-Failure { New-ConnectCheck -State 'pass' }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'refuses the state <Case> with ConnectConfigError' -ForEach $script:BadStateRow {
        $word = switch ($Kind) {
            'zwsp' { $Text.Insert(3, [string][char]0x200B) }
            'shy' { $Text.Insert(3, [string][char]0xAD) }
            default { $Text }
        }
        (Get-Failure { New-ConnectCheck -Id 'arc-agent' -State $word }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'refuses the id <Case> with ConnectConfigError' -ForEach $script:BadCheckIdRow {
        (Get-Failure { New-ConnectCheck -Id $Text -State 'pass' }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'accepts an id of 100 characters and the usual forms of an id' {
        (New-ConnectCheck -Id ('a' * 100) -State 'pass').id.Length | Should -Be 100
        foreach ($id in @('arc-agent', 'mars.registered', 'scvmm-onboarding-ended', 'Check:one', 'a')) {
            (New-ConnectCheck -Id $id -State 'unavailable').id | Should -BeExactly $id
        }
    }

    It 'keeps a reason of 200 characters whole and cuts one of 201 or more to 200' {
        (New-ConnectCheck -Id 'x' -State 'fail' -Reason ('word ' * 40)).reason.Length | Should -Be 200
        (New-ConnectCheck -Id 'x' -State 'fail' -Reason (('word ' * 40) + 'w')).reason.Length | Should -Be 200
        (New-ConnectCheck -Id 'x' -State 'fail' -Reason ('word ' * 41)).reason.Length | Should -Be 200
    }

    It 'redacts a token in the reason, strips a query string and drops control characters' {
        $jwt = New-UniqueJwt
        $check = New-ConnectCheck -Id 'x' -State 'fail' -Reason "denied $jwt at /a/b?api-version=1`n"
        $check.reason | Should -BeExactly 'denied [redacted] at /a/b'
    }

    It 'returns one object and not a list' {
        $check = New-ConnectCheck -Id 'x' -State 'pass'
        $check -is [System.Array] | Should -BeFalse
        $check.state | Should -BeOfType ([string])
    }
}

Describe 'Assert-NotProtectedResource' {

    BeforeAll {
        $script:Protected = @($script:GroupId, $script:VaultId, $script:StorageId)
    }

    It 'raises ProtectedResourceWriteError for a <Method> toward <Target>' -ForEach @(
        foreach ($verb in @('PUT', 'PATCH', 'POST', 'DELETE')) {
            @{ Method = $verb; Target = 'the group'; Shape = 'group' }
            @{ Method = $verb; Target = 'the vault'; Shape = 'vault' }
            @{ Method = $verb; Target = 'the storage account'; Shape = 'storage' }
            @{ Method = $verb; Target = 'a child of the vault'; Shape = 'vault-child' }
            @{ Method = $verb; Target = 'a deep child of the storage account'; Shape = 'storage-deep' }
            @{ Method = $verb; Target = 'a resource of the group'; Shape = 'group-resource' }
        }
    ) {
        $resource = switch ($Shape) {
            'group' { $script:GroupId }
            'vault' { $script:VaultId }
            'storage' { $script:StorageId }
            'vault-child' { "$script:VaultId/backupFabrics/Azure" }
            'storage-deep' { "$script:StorageId/blobServices/default/containers/data" }
            'group-resource' { "$script:GroupId/providers/Microsoft.Network/virtualNetworks/vnet-x" }
        }
        $failure = Get-Failure { Assert-NotProtectedResource -ResourceId $resource -ProtectedId $script:Protected -Method $Method }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
    }

    It 'treats a call with no method as a write (the default fails closed)' {
        (Get-Failure { Assert-NotProtectedResource -ResourceId $script:VaultId -ProtectedId $script:Protected }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
    }

    It 'lets a GET through toward <Target>' -ForEach @(
        @{ Target = 'the group'; Shape = 'group' }
        @{ Target = 'the vault'; Shape = 'vault' }
        @{ Target = 'the storage account'; Shape = 'storage' }
        @{ Target = 'a child of the vault'; Shape = 'vault-child' }
    ) {
        $resource = switch ($Shape) {
            'group' { $script:GroupId }
            'vault' { $script:VaultId }
            'storage' { $script:StorageId }
            'vault-child' { "$script:VaultId/backupFabrics/Azure" }
        }
        { Assert-NotProtectedResource -ResourceId $resource -ProtectedId $script:Protected -Method 'GET' } | Should -Not -Throw
        Assert-NotProtectedResource -ResourceId $resource -ProtectedId $script:Protected -Method 'GET' | Should -BeNullOrEmpty
    }

    It 'treats the method <Case> as a write, because only exactly GET is a read' -ForEach @(
        @{ Case = 'get in lower case'; Kind = 'text'; Text = 'get' }
        @{ Case = 'Get'; Kind = 'text'; Text = 'Get' }
        @{ Case = 'GET with a trailing space'; Kind = 'text'; Text = 'GET ' }
        @{ Case = 'GET with a zero-width space'; Kind = 'zwsp'; Text = 'GET' }
        @{ Case = 'GET with a soft hyphen'; Kind = 'shy'; Text = 'GET' }
        @{ Case = 'HEAD'; Kind = 'text'; Text = 'HEAD' }
        @{ Case = 'an empty method'; Kind = 'text'; Text = '' }
        @{ Case = 'OPTIONS'; Kind = 'text'; Text = 'OPTIONS' }
    ) {
        $method = switch ($Kind) {
            'zwsp' { $Text.Insert(1, [string][char]0x200B) }
            'shy' { $Text + [char]0xAD }
            default { $Text }
        }
        (Get-Failure { Assert-NotProtectedResource -ResourceId $script:VaultId -ProtectedId $script:Protected -Method $method }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
    }

    It 'refuses a write toward the same id in another letter case' {
        foreach ($path in @($script:VaultId.ToUpperInvariant(), $script:VaultId.ToLowerInvariant(), $script:VaultId.Replace('resourceGroups', 'RESOURCEGROUPS'), "$($script:VaultId.ToUpperInvariant())/BackupFabrics")) {
            (Get-Failure { Assert-NotProtectedResource -ResourceId $path -ProtectedId $script:Protected -Method 'DELETE' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
        }
    }

    It 'refuses a write toward a protected id given in a protected list of another letter case' {
        (Get-Failure { Assert-NotProtectedResource -ResourceId $script:VaultId -ProtectedId @($script:VaultId.ToUpperInvariant()) -Method 'PUT' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
    }

    It 'lets a write through toward <Case>, which is not the protected id or a child of it' -ForEach @(
        @{ Case = 'a vault whose name starts with the protected name'; Shape = 'sibling-prefix' }
        @{ Case = 'a vault whose name is a prefix of the protected name'; Shape = 'sibling-short' }
        @{ Case = 'a group whose name starts with the protected group'; Shape = 'group-prefix' }
        @{ Case = 'the same group name in another subscription'; Shape = 'other-subscription' }
        @{ Case = 'the subscription itself'; Shape = 'subscription' }
        @{ Case = 'the type collection above the vault'; Shape = 'collection' }
    ) {
        $resource = switch ($Shape) {
            'sibling-prefix' { "$script:GroupId/providers/Microsoft.RecoveryServices/vaults/rsv-test-ax" }
            'sibling-short' { "$script:GroupId/providers/Microsoft.RecoveryServices/vaults/rsv-test" }
            'group-prefix' { "/subscriptions/$script:Sub/resourceGroups/$($script:Group)x/providers/Microsoft.Network/virtualNetworks/v" }
            'other-subscription' { "/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/$script:Group/providers/Microsoft.Network/virtualNetworks/v" }
            'subscription' { "/subscriptions/$script:Sub" }
            'collection' { "$script:GroupId/providers/Microsoft.RecoveryServices/vaults" }
        }
        # the vault and the storage account are protected for the rows about a name, the group alone for the rows about a group, so that the group id does not decide a row that is about a vault
        $protected = @($script:VaultId, $script:StorageId)
        if ($Shape -ceq 'group-prefix' -or $Shape -ceq 'other-subscription') { $protected = @($script:GroupId) }
        { Assert-NotProtectedResource -ResourceId $resource -ProtectedId $protected -Method 'PUT' } | Should -Not -Throw
    }

    It 'passes every write when the protected list is empty' {
        { Assert-NotProtectedResource -ResourceId $script:VaultId -ProtectedId @() -Method 'DELETE' } | Should -Not -Throw
    }

    It 'does not let a blank entry of the list protect everything' {
        { Assert-NotProtectedResource -ResourceId $script:VaultId -ProtectedId @('', '   ') -Method 'PUT' } | Should -Not -Throw
    }

    It 'finds the protected id behind <Case>' -ForEach @(
        @{ Case = 'a query string'; Shape = 'query' }
        @{ Case = 'a trailing slash'; Shape = 'slash' }
        @{ Case = 'a doubled slash'; Shape = 'double' }
        @{ Case = 'a full URL'; Shape = 'url' }
        @{ Case = 'a dot segment that leads back'; Shape = 'dot' }
        @{ Case = 'an escaped dot segment that leads back'; Shape = 'escaped-dot' }
        @{ Case = 'a current-folder segment'; Shape = 'current' }
    ) {
        $resource = switch ($Shape) {
            'query' { "${script:VaultId}?api-version=2026-07-01" }
            'slash' { "$script:VaultId/" }
            'double' { $script:VaultId.Replace('/vaults/', '/vaults//') }
            'url' { "https://management.azure.com$($script:VaultId)?api-version=2026-07-01" }
            'dot' { "/subscriptions/$script:Sub/resourceGroups/rg-other/../$script:Group/providers/Microsoft.RecoveryServices/vaults/rsv-test-a" }
            'escaped-dot' { "/subscriptions/$script:Sub/resourceGroups/rg-other/%2e%2e/$script:Group/providers/Microsoft.RecoveryServices/vaults/rsv-test-a" }
            'current' { "$script:GroupId/./providers/Microsoft.RecoveryServices/vaults/rsv-test-a" }
        }
        (Get-Failure { Assert-NotProtectedResource -ResourceId $resource -ProtectedId @($script:VaultId) -Method 'PUT' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
    }

    It 'does not refuse a read for any of those forms' {
        foreach ($resource in @("${script:VaultId}?api-version=2026-07-01", "$script:VaultId/", "https://management.azure.com$($script:VaultId)")) {
            { Assert-NotProtectedResource -ResourceId $resource -ProtectedId @($script:VaultId) -Method 'GET' } | Should -Not -Throw
        }
    }

    # A write whose id holds a backslash, a percent sign or a character that is not printable ASCII is refused, whatever it is meant to say:
    # ARM and az read such an id another way than the segment split does, so the guard cannot show that it misses the protected ids. A read is never refused.
    It 'refuses a write toward the vault written with <Case>, with any protected list, and lets the same id through for a GET' -ForEach @(
        @{ Case = 'backslashes for slashes'; Shape = 'backslash' }
        @{ Case = 'an encoded backslash (%5c)'; Shape = 'encoded-backslash' }
        @{ Case = 'a double-encoded slash (%252f)'; Shape = 'double-encoded' }
        @{ Case = 'an encoded slash (%2f)'; Shape = 'encoded' }
        @{ Case = 'a double-encoded dot segment (%252e%252e)'; Shape = 'double-dot' }
        @{ Case = 'a percent sign in a name'; Shape = 'percent-name' }
        @{ Case = 'a zero-width space in the name of the vault'; Shape = 'zwsp' }
        @{ Case = 'a soft hyphen in the name of the vault'; Shape = 'shy' }
        @{ Case = 'a letter with an accent in the name of the vault'; Shape = 'accent' }
        @{ Case = 'a control character in the name of the vault'; Shape = 'control' }
        @{ Case = 'a DEL character in the name of the vault'; Shape = 'del' }
    ) {
        $resource = switch ($Shape) {
            'backslash' { $script:VaultId.Replace('/', '\') }
            'encoded-backslash' { $script:VaultId.Replace('/providers/', '%5cproviders%5c') }
            'double-encoded' { $script:VaultId.Replace('/providers/', '%252fproviders%252f') }
            'encoded' { $script:VaultId.Replace('/providers/', '%2fproviders%2f') }
            'double-dot' { "$script:GroupId/%252e%252e/rg-other" }
            'percent-name' { "$script:VaultId%41" }
            'zwsp' { $script:VaultId + [string][char]0x200B }
            'shy' { $script:VaultId + [string][char]0x00AD }
            'accent' { $script:VaultId + [string][char]0x00E9 }
            'control' { $script:VaultId + [string][char]0x01 }
            'del' { $script:VaultId + [string][char]0x7F }
        }
        foreach ($protected in @($script:Protected, @($script:VaultId), @())) {
            (Get-Failure { Assert-NotProtectedResource -ResourceId $resource -ProtectedId $protected -Method 'PUT' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
        }
        { Assert-NotProtectedResource -ResourceId $resource -ProtectedId $script:Protected -Method 'GET' } | Should -Not -Throw
    }

    It 'still lets a write through toward an id of printable ASCII that no protected id covers, and names no id in the refusal of a strange one' {
        { Assert-NotProtectedResource -ResourceId "$script:GroupId-other/providers/Microsoft.Network/virtualNetworks/v1" -ProtectedId $script:Protected -Method 'PUT' } | Should -Not -Throw
        $failure = Get-Failure { Assert-NotProtectedResource -ResourceId ($script:VaultId.Replace('/', '\')) -ProtectedId $script:Protected -Method 'PUT' }
        $failure.Exception.Message | Should -Not -Match 'rsv-test-a'
    }

    # Segments are compared without regard to letter case and culture.
    It 'refuses a write toward a protected id written in capitals under the Turkish culture, as it does under any other' {
        $vault = "$script:GroupId/providers/Microsoft.RecoveryServices/vaults/rsv-ingest-id"
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $failure = Get-Failure { Assert-NotProtectedResource -ResourceId $vault.ToUpperInvariant() -ProtectedId @($vault) -Method 'DELETE' }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
    }

    It 'refuses a write whose resource id holds no path, because it cannot be shown to miss the protected ids: <Case>' -ForEach @(
        @{ Case = 'an empty id'; Text = '' }
        @{ Case = 'a slash'; Text = '/' }
        @{ Case = 'a query only'; Text = '?api-version=1' }
        @{ Case = 'a host only'; Text = 'https://management.azure.com' }
    ) {
        (Get-Failure { Assert-NotProtectedResource -ResourceId $Text -ProtectedId $script:Protected -Method 'PUT' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
        { Assert-NotProtectedResource -ResourceId $Text -ProtectedId $script:Protected -Method 'GET' } | Should -Not -Throw
    }

    It 'names no id in the message of the refusal' {
        $failure = Get-Failure { Assert-NotProtectedResource -ResourceId $script:VaultId -ProtectedId $script:Protected -Method 'PUT' }
        $failure.Exception.Message | Should -Not -Match 'rsv-test-a'
        $failure.Exception.Message | Should -Not -Match '11111111'
        $failure.Exception.Message | Should -Not -Match 'rg-synthetic'
    }

    It 'accepts the protected ids as a list of one and as several' {
        (Get-Failure { Assert-NotProtectedResource -ResourceId $script:StorageId -ProtectedId @($script:StorageId) -Method 'DELETE' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
        (Get-Failure { Assert-NotProtectedResource -ResourceId $script:StorageId -ProtectedId @($script:VaultId, $script:StorageId) -Method 'DELETE' }).FullyQualifiedErrorId | Should -BeExactly 'ProtectedResourceWriteError'
        { Assert-NotProtectedResource -ResourceId $script:StorageId -ProtectedId @($script:VaultId) -Method 'DELETE' } | Should -Not -Throw
    }
}

Describe 'Get-ConnectProtectedResourceId' {

    BeforeEach {
        $script:Az.Calls.Clear()
        $script:Az.Routes.Clear()
    }

    It 'derives the source group and vault ids from Context and SourceVaultId without an Azure call' {
        $result = Get-ConnectProtectedResourceId -Context $script:Context -SourceVaultId $script:VaultId
        $result.Reason | Should -BeExactly ''
        @($result.ResourceId) | Should -Be @($script:GroupId, $script:VaultId)
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'requires SourceVaultId at binding and accepts the public parameter surface only' {
        { Get-ConnectProtectedResourceId -Context $script:Context } | Should -Throw
        $command = Get-Command Get-ConnectProtectedResourceId -Module ConnectCommon
        @($command.Parameters.Keys | Where-Object { $_ -notin @([System.Management.Automation.Cmdlet]::CommonParameters) -and $_ -notin @([System.Management.Automation.Cmdlet]::OptionalCommonParameters) } | Sort-Object) |
            Should -Be @('Context', 'SourceVaultId')
    }

    It 'returns the explicit vault id, including its letter case, when the subscription and group match without case changes' {
        $vault = $script:VaultId.Replace('Microsoft.RecoveryServices', 'microsoft.recoveryservices').Replace('rsv-test-a', 'Rsv-Test-A')
        $result = Get-ConnectProtectedResourceId -Context $script:Context -SourceVaultId $vault
        @($result.ResourceId) | Should -Be @($script:GroupId, $vault)
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'fails closed for a missing or malformed SourceVaultId <Case>' -ForEach @(
        @{ Case = 'that is null'; Value = $null }
        @{ Case = 'that is empty'; Value = '' }
        @{ Case = 'that is a relative name'; Value = 'rsv-test-a' }
        @{ Case = 'with a malformed subscription'; Value = '/subscriptions/not-a-guid/resourceGroups/rg-synthetic/providers/Microsoft.RecoveryServices/vaults/rsv-test-a' }
        @{ Case = 'with a slash in the group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/other/providers/Microsoft.RecoveryServices/vaults/rsv-test-a' }
        @{ Case = 'of another provider'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-synthetic/providers/Microsoft.Storage/storageAccounts/sttesta' }
        @{ Case = 'without a vault name'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-synthetic/providers/Microsoft.RecoveryServices/vaults' }
        @{ Case = 'with a child path'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-synthetic/providers/Microsoft.RecoveryServices/vaults/rsv-test-a/backupFabrics/Azure' }
        @{ Case = 'with a query string'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-synthetic/providers/Microsoft.RecoveryServices/vaults/rsv-test-a?api-version=2026-07-01' }
        @{ Case = 'with a line feed'; Value = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-synthetic/providers/Microsoft.RecoveryServices/vaults/rsv-test-a`n" }
    ) {
        $failure = Get-Failure { Get-ConnectProtectedResourceId -Context $script:Context -SourceVaultId $Value }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'fails closed when the vault belongs to another <Case>' -ForEach @(
        @{ Case = 'subscription'; Value = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-synthetic/providers/Microsoft.RecoveryServices/vaults/rsv-test-a' }
        @{ Case = 'source group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-other/providers/Microsoft.RecoveryServices/vaults/rsv-test-a' }
    ) {
        $failure = Get-Failure { Get-ConnectProtectedResourceId -Context $script:Context -SourceVaultId $Value }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'fails closed for an invalid source subscription in Context <Case>' -ForEach @(
        @{ Case = 'when missing'; Value = $null; Remove = $true }
        @{ Case = 'when text'; Value = 'not-a-guid' }
        @{ Case = 'when all zero'; Value = '00000000-0000-0000-0000-000000000000' }
        @{ Case = 'with a line feed'; Value = "00000000-0000-0000-0000-000000000001`n" }
    ) {
        $context = [pscustomobject]@{ SubscriptionId = $Value; SourceCellRg = $script:Group }
        if ((Test-Path variable:Remove) -and $Remove) { $context.PSObject.Properties.Remove('SubscriptionId') }
        $failure = Get-Failure { Get-ConnectProtectedResourceId -Context $context -SourceVaultId $script:VaultId }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'fails closed for an invalid source group in Context <Case>' -ForEach @(
        @{ Case = 'when missing'; Value = $null; Remove = $true }
        @{ Case = 'that is empty'; Value = '' }
        @{ Case = 'that is dots only'; Value = '..' }
        @{ Case = 'with a slash'; Value = 'rg/other' }
        @{ Case = 'with a query'; Value = 'rg?x=1' }
        @{ Case = 'with a line feed'; Value = "rg-test`n" }
    ) {
        $context = [pscustomobject]@{ SubscriptionId = $script:Sub; SourceCellRg = $Value }
        if ((Test-Path variable:Remove) -and $Remove) { $context.PSObject.Properties.Remove('SourceCellRg') }
        $failure = Get-Failure { Get-ConnectProtectedResourceId -Context $context -SourceVaultId $script:VaultId }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $script:Az.Calls.Count | Should -Be 0
    }
}
Describe 'ConvertTo-ConnectBoundedText' {

    It 'gives <Expected> for <Case>' -ForEach $script:BoundedRow {
        ConvertTo-ConnectBoundedText -Text $Text -MaxChars $Max | Should -BeExactly $Expected
    }

    It 'returns an empty string for no text' {
        ConvertTo-ConnectBoundedText -Text ([NullString]::Value) -MaxChars 10 | Should -BeExactly ''
        ConvertTo-ConnectBoundedText -Text "`0`n`t" -MaxChars 10 | Should -BeExactly ''
    }

    It 'refuses a limit that is not a positive number of at most 100000' -ForEach @(
        @{ Max = 0 }
        @{ Max = -1 }
        @{ Max = 100001 }
    ) {
        { ConvertTo-ConnectBoundedText -Text 'abc' -MaxChars $Max } | Should -Throw
    }

    It 'accepts the largest limit' {
        (ConvertTo-ConnectBoundedText -Text ('word ' * 20002) -MaxChars 100000).Length | Should -Be 100000
    }

    It 'never returns more characters than the limit, whatever the text' {
        $texts = @(('plain text ' * 30), ('x' * 500), (New-UniqueJwt) + ' ' + (New-UniqueJwt), (New-Sample 'pem'), (New-Sample 'sas'), ("ab$([char]::ConvertFromUtf32(0x1F600))cd" * 20), ("a`nb`tc" * 40))
        foreach ($text in $texts) {
            foreach ($limit in @(1, 2, 3, 5, 8, 13, 21, 34, 55, 89, 144)) {
                (ConvertTo-ConnectBoundedText -Text $text -MaxChars $limit).Length | Should -BeLessOrEqual $limit
            }
        }
    }

    It 'returns a prefix of what it returns with a larger limit, so the cut is the only change' {
        $text = "see /a/b?x=1 and password=hunter2 then $(New-UniqueJwt) end"
        $full = ConvertTo-ConnectBoundedText -Text $text -MaxChars 1000
        foreach ($limit in @(1, 7, 20, 33, ($full.Length - 1), $full.Length)) {
            $cut = ConvertTo-ConnectBoundedText -Text $text -MaxChars $limit
            $full.StartsWith($cut, [System.StringComparison]::Ordinal) | Should -BeTrue
            $cut.Length | Should -Be ([math]::Min($limit, $full.Length))
        }
    }

    It 'does not split a surrogate pair at the cut' {
        $text = 'ab' + [char]::ConvertFromUtf32(0x1F600) + 'cd'
        $cut = ConvertTo-ConnectBoundedText -Text $text -MaxChars 3
        $cut | Should -BeExactly 'ab'
        [char]::IsHighSurrogate($cut[$cut.Length - 1]) | Should -BeFalse
        ConvertTo-ConnectBoundedText -Text $text -MaxChars 4 | Should -BeExactly ('ab' + [char]::ConvertFromUtf32(0x1F600))
    }

    It 'redacts <Name> to [redacted] and leaves no part of it' -ForEach @(
        @{ Name = 'a private key block (the end line too)'; Sample = 'pem' }
        @{ Name = 'an RSA private key block'; Sample = 'pem-rsa' }
        @{ Name = 'a JWT'; Sample = 'jwt' }
        @{ Name = 'a base64 run of 200 characters'; Sample = 'base64-200' }
        @{ Name = 'a base64 run of 4000 characters and its padding'; Sample = 'base64-padded' }
    ) {
        $secret = New-Sample $Sample
        $text = ConvertTo-ConnectBoundedText -Text ('before ' + $secret + ' after') -MaxChars 500
        $text | Should -BeExactly 'before [redacted] after'
    }

    It 'redacts a private key block that has no end line to the end of the text' {
        ConvertTo-ConnectBoundedText -Text ('before ' + (New-Sample 'pem-header') + ' ' + (New-RunText 64) + ' tail') -MaxChars 500 | Should -BeExactly 'before [redacted]'
    }

    It 'leaves a base64 run of 199 characters, which is no blob' {
        $run = New-RunText 199
        ConvertTo-ConnectBoundedText -Text "x $run y" -MaxChars 500 | Should -BeExactly "x $run y"
    }

    It 'redacts the value of an account key and of a signature and keeps the rest of the text' {
        $key = [Convert]::ToBase64String([byte[]](1..64))
        $connection = 'DefaultEndpointsProtocol=https;AccountName=acct;' + 'Account' + 'Key=' + $key + ';EndpointSuffix=core.windows.net'
        ConvertTo-ConnectBoundedText -Text $connection -MaxChars 500 | Should -BeExactly 'DefaultEndpointsProtocol=https;AccountName=acct;AccountKey=[redacted];EndpointSuffix=core.windows.net'
        $sas = 'sv=2024-11-04&sp=r&' + 'si' + 'g=' + [Uri]::EscapeDataString([Convert]::ToBase64String([byte[]](1..32))) + '&se=2027-01-01'
        ConvertTo-ConnectBoundedText -Text $sas -MaxChars 500 | Should -BeExactly 'sv=2024-11-04&sp=r&sig=[redacted]&se=2027-01-01'
    }

    It 'redacts a vault credential element to the end of the text' {
        ConvertTo-ConnectBoundedText -Text 'file: <RSAKeyVaultCredentials Id="1">abc</RSAKeyVaultCredentials> tail' -MaxChars 500 | Should -BeExactly 'file: [redacted]'
    }

    It 'redacts a secret that a line break split, because control characters go first' {
        $jwt = New-UniqueJwt
        $split = $jwt.Insert(12, "`r`n")
        ConvertTo-ConnectBoundedText -Text "token $split end" -MaxChars 500 | Should -BeExactly 'token [redacted] end'
        $hidden = $jwt.Insert(12, [string][char]0x200B)
        ConvertTo-ConnectBoundedText -Text "token $hidden end" -MaxChars 500 | Should -BeExactly 'token [redacted] end'
    }

    It 'redacts before it cuts, so a secret that crosses the limit leaves no prefix' {
        $jwt = New-UniqueJwt
        $text = 'abc ' + $jwt
        foreach ($limit in @(5, 8, 12, 20)) {
            $cut = ConvertTo-ConnectBoundedText -Text $text -MaxChars $limit
            $cut | Should -Not -Match 'eyJ'
            $cut.Contains($jwt.Substring(0, 6)) | Should -BeFalse
        }
        ConvertTo-ConnectBoundedText -Text $text -MaxChars 500 | Should -BeExactly 'abc [redacted]'
    }

    It 'is idempotent' {
        $text = "GET https://h.example/p?x=1`n failed password=hunter2 $(New-UniqueJwt) /a/b?api-version=1"
        $once = ConvertTo-ConnectBoundedText -Text $text -MaxChars 80
        ConvertTo-ConnectBoundedText -Text $once -MaxChars 80 | Should -BeExactly $once
    }

    It 'does not throw for a very long text' {
        $long = ('word ' * 200000)
        (ConvertTo-ConnectBoundedText -Text $long -MaxChars 40).Length | Should -Be 40
        (ConvertTo-ConnectBoundedText -Text (New-RunText 300000) -MaxChars 40) | Should -BeExactly '[redacted]'
    }
}

Describe 'Test-ConnectSecretFree' {

    # The shortest text that the scan looks at is 12 characters long, and AccountKey=x is one.
    It 'flags a text of exactly 12 characters that holds a secret: AccountKey=x' {
        'AccountKey=x'.Length | Should -Be 12
        $found = Test-ConnectSecretFree -InputObject 'AccountKey=x'
        $found.clean | Should -BeFalse
        @($found.findings).Count | Should -BeGreaterThan 0
    }

    It 'flags <Name> as <Kind> at the root' -ForEach $script:SecretPositiveRow {
        $result = Test-ConnectSecretFree -InputObject (New-Sample $Sample)
        $result.clean | Should -BeFalse
        Get-FindingPair $result | Should -Contain ('$|' + $Kind)
    }

    It 'finds nothing in <Name>' -ForEach $script:SecretCleanRow {
        $result = Test-ConnectSecretFree -InputObject (New-Sample $Sample)
        $result.clean | Should -BeTrue
        $result.findings -is [System.Array] | Should -BeTrue
        @($result.findings).Count | Should -Be 0
    }

    It 'returns clean and an empty list for no input, a number, a boolean and a date' {
        foreach ($value in @(1, 0, $true, $false, [datetime]::UtcNow, [guid]::NewGuid(), [timespan]::FromSeconds(3), 3.5)) {
            $result = Test-ConnectSecretFree -InputObject $value
            $result.clean | Should -BeTrue
            @($result.findings).Count | Should -Be 0
        }
        (Test-ConnectSecretFree -InputObject ([NullString]::Value)).clean | Should -BeTrue
        (Test-ConnectSecretFree -InputObject @()).clean | Should -BeTrue
        (Test-ConnectSecretFree -InputObject @{}).clean | Should -BeTrue
    }

    It 'returns one result with the two members clean and findings' {
        $result = Test-ConnectSecretFree -InputObject (New-Sample 'jwt')
        $result -is [System.Array] | Should -BeFalse
        @($result.PSObject.Properties.Name) | Should -Be @('clean', 'findings')
        $result.clean | Should -BeOfType ([bool])
        @($result.findings[0].PSObject.Properties.Name) | Should -Be @('path', 'kind')
    }

    It 'lists each kind of a text once, and every kind that it holds' {
        $text = (New-Sample 'jwt') + ' ' + (New-Sample 'sas') + ' ' + (New-Sample 'jwt')
        $result = Test-ConnectSecretFree -InputObject $text
        Get-FindingPair $result | Should -Be @('$|jwt', '$|sas')
    }

    It 'reports the exact path of a secret in nested values: <Case>' -ForEach @(
        @{ Case = 'a hashtable'; Shape = 'hashtable'; Path = '$.note' }
        @{ Case = 'an ordered table'; Shape = 'ordered'; Path = '$.note' }
        @{ Case = 'a custom object'; Shape = 'object'; Path = '$.note' }
        @{ Case = 'a list in a table'; Shape = 'list-in-table'; Path = '$.items[1]' }
        @{ Case = 'a list of lists'; Shape = 'list-of-lists'; Path = '$[0][1]' }
        @{ Case = 'a table in a list in an object'; Shape = 'deep'; Path = '$.a.b[2].c' }
        @{ Case = 'a generic list'; Shape = 'generic-list'; Path = '$[1]' }
        @{ Case = 'an array list'; Shape = 'array-list'; Path = '$[1]' }
        @{ Case = 'a generic dictionary'; Shape = 'dictionary'; Path = '$.note' }
    ) {
        $jwt = New-UniqueJwt
        $value = $null
        switch ($Shape) {
            'hashtable' { $value = @{ note = $jwt } }
            'ordered' { $value = [ordered]@{ first = 'x'; note = $jwt } }
            'object' { $value = [pscustomobject]@{ first = 'x'; note = $jwt } }
            'list-in-table' { $value = @{ items = @('x', $jwt, 'y') } }
            'list-of-lists' { $value = @(, @('x', $jwt)) }
            'deep' { $value = [pscustomobject]@{ a = @{ b = @('x', 'y', [ordered]@{ c = $jwt }) } } }
            'generic-list' { $list = [System.Collections.Generic.List[object]]::new(); $list.Add('x'); $list.Add($jwt); $value = $list }
            'array-list' { $list = [System.Collections.ArrayList]::new(); [void]$list.Add('x'); [void]$list.Add($jwt); $value = $list }
            'dictionary' { $dictionary = [System.Collections.Generic.Dictionary[string, string]]::new(); $dictionary['note'] = $jwt; $value = $dictionary }
        }
        $result = Test-ConnectSecretFree -InputObject $value
        $result.clean | Should -BeFalse
        Get-FindingPair $result | Should -Be @("$Path|jwt")
    }

    It 'reports a secret that two paths reach at both paths' {
        $shared = @{ t = (New-Sample 'jwt') }
        $result = Test-ConnectSecretFree -InputObject ([ordered]@{ a = $shared; b = $shared })
        Get-FindingPair $result | Should -Be @('$.a.t|jwt', '$.b.t|jwt')
    }

    It 'finishes on a value that holds itself and reports its secret once' {
        $loop = [pscustomobject]@{ name = 'x'; jwt = (New-Sample 'jwt') }
        Add-Member -InputObject $loop -NotePropertyName self -NotePropertyValue $loop
        $result = Test-ConnectSecretFree -InputObject $loop
        Get-FindingPair $result | Should -Be @('$.jwt|jwt')
        $clean = [pscustomobject]@{ name = 'x' }
        Add-Member -InputObject $clean -NotePropertyName self -NotePropertyValue $clean
        (Test-ConnectSecretFree -InputObject $clean).clean | Should -BeTrue
    }

    It 'walks 32 levels and reports a value that lies deeper as too-deep, which is never clean' {
        $nest = { param([int]$Levels, $Leaf) $value = $Leaf; for ($level = 0; $level -lt $Levels; $level++) { $value = @{ n = $value } }; $value }
        $found = Test-ConnectSecretFree -InputObject (& $nest 32 (New-Sample 'jwt'))
        Get-FindingPair $found | Should -Be @(('$' + ('.n' * 32) + '|jwt'))
        $deep = Test-ConnectSecretFree -InputObject (& $nest 33 'harmless')
        $deep.clean | Should -BeFalse
        Get-FindingPair $deep | Should -Be @(('$' + ('.n' * 33) + '|too-deep'))
        $deepContainer = Test-ConnectSecretFree -InputObject (& $nest 34 @{})
        $deepContainer.clean | Should -BeFalse
        (Test-ConnectSecretFree -InputObject (& $nest 32 'harmless')).clean | Should -BeTrue
    }

    It 'flags the name <Name> with a value as secret-property' -ForEach $script:SecretNameRow {
        $result = Test-ConnectSecretFree -InputObject @{ $Name = 'value-that-is-not-shaped-like-a-secret' }
        $result.clean | Should -BeFalse
        Get-FindingPair $result | Should -Be @("`$.$Name|secret-property")
    }

    It 'flags the name <Name> on a custom object too' -ForEach $script:SecretNameRow {
        $object = [pscustomobject]@{}
        Add-Member -InputObject $object -NotePropertyName $Name -NotePropertyValue 'plain'
        Get-FindingPair (Test-ConnectSecretFree -InputObject $object) | Should -Be @("`$.$Name|secret-property")
    }

    It 'does not flag the name <Name>, which only refers to a secret' -ForEach $script:SecretNameCleanRow {
        (Test-ConnectSecretFree -InputObject @{ $Name = 'some-reference-value' }).clean | Should -BeTrue
    }

    It 'flags a secret name that holds an invisible character or the Kelvin sign' {
        foreach ($name in @(('pass' + [char]0x200B + 'word'), ('pass' + [char]0xAD + 'phrase'), ('api' + [char]0x212A + 'ey'), 'Client Secret', 'client.secret', 'CLIENT_SECRET')) {
            $result = Test-ConnectSecretFree -InputObject @{ $name = 'plain' }
            $result.clean | Should -BeFalse -Because "the name '$name' is a secret name"
            @($result.findings).Count | Should -Be 1
            $result.findings[0].kind | Should -BeExactly 'secret-property'
        }
    }

    It 'judges the value of a secret property: <Case>' -ForEach $script:SecretValueRow {
        $result = Test-ConnectSecretFree -InputObject @{ password = $Value }
        $result.clean | Should -Be (-not $Flagged)
    }

    It 'flags a secure string and a credential, whatever their names' {
        $secure = [System.Security.SecureString]::new()
        foreach ($char in 'ab'.ToCharArray()) { $secure.AppendChar($char) }
        $secure.MakeReadOnly()
        $result = Test-ConnectSecretFree -InputObject @{ anything = $secure }
        Get-FindingPair $result | Should -Be @('$.anything|secret-property')
        $credential = [pscredential]::new('user', $secure)
        (Test-ConnectSecretFree -InputObject $credential).clean | Should -BeFalse
    }

    It 'flags a byte array of 150 bytes, which is a base64 run of 200 characters, and not one of 149' {
        $found = Test-ConnectSecretFree -InputObject @{ content = [byte[]](1..150 | ForEach-Object { $_ % 250 + 1 }) }
        Get-FindingPair $found | Should -Be @('$.content|credential-blob')
        (Test-ConnectSecretFree -InputObject @{ content = [byte[]](1..149 | ForEach-Object { $_ % 250 + 1 }) }).clean | Should -BeTrue
    }

    It 'reads a secret in a string that hides it behind an invisible character' {
        $jwt = New-UniqueJwt
        foreach ($hidden in @($jwt.Insert(12, [string][char]0x200B), $jwt.Insert(2, [string][char]0xAD), $jwt.Insert(40, [string][char]0xFEFF))) {
            Get-FindingPair (Test-ConnectSecretFree -InputObject $hidden) | Should -Contain '$|jwt'
        }
        $sas = New-Sample 'sas'
        Get-FindingPair (Test-ConnectSecretFree -InputObject $sas.Insert($sas.IndexOf('sig=') + 6, [string][char]0x200B)) | Should -Contain '$|sas'
        $header = '-----BEGIN PRIVATE' + [char]0x200B + ' KEY-----'
        Get-FindingPair (Test-ConnectSecretFree -InputObject $header) | Should -Contain '$|private-key'
    }

    It 'never puts a value into its answer: <Name>' -ForEach $script:SecretPositiveRow {
        $secret = New-Sample $Sample
        $result = Test-ConnectSecretFree -InputObject @{ field = $secret; list = @($secret) }
        $json = ConvertTo-Json -InputObject $result -Depth 8
        $needle = $secret.Substring([math]::Min(8, $secret.Length - 1), [math]::Min(24, $secret.Length - 9))
        $json.Contains($needle) | Should -BeFalse
        ($result | Out-String).Contains($needle) | Should -BeFalse
    }

    It 'never puts a key that holds a token into the path: it shows a star instead' {
        $jwt = New-UniqueJwt
        $result = Test-ConnectSecretFree -InputObject @{ $jwt = (New-Sample 'jwt') }
        Get-FindingPair $result | Should -Be @('$.*|jwt')
        (ConvertTo-Json -InputObject $result -Depth 6).Contains($jwt.Substring(0, 12)) | Should -BeFalse
    }

    It 'shows a key of 64 characters and hides one of 65, and hides a key with a character that is not a letter, a digit, an underscore or a hyphen' {
        $secret = New-Sample 'jwt'
        Get-FindingPair (Test-ConnectSecretFree -InputObject @{ ('k' * 64) = $secret }) | Should -Be @(('$.' + ('k' * 64) + '|jwt'))
        Get-FindingPair (Test-ConnectSecretFree -InputObject @{ ('k' * 65) = $secret }) | Should -Be @('$.*|jwt')
        foreach ($key in @('my key', 'a.b', 'a/b', 'a:b', 'a[0]', ('caf' + [char]0xE9))) {
            Get-FindingPair (Test-ConnectSecretFree -InputObject @{ $key = $secret }) | Should -Be @('$.*|jwt')
        }
        Get-FindingPair (Test-ConnectSecretFree -InputObject @{ 'a_b-C9' = $secret }) | Should -Be @('$.a_b-C9|jwt')
    }

    It 'reads every leaf of a large list' {
        $list = [System.Collections.Generic.List[object]]::new()
        for ($index = 0; $index -lt 3000; $index++) { $list.Add("value $index") }
        $list.Add((New-Sample 'jwt'))
        Get-FindingPair (Test-ConnectSecretFree -InputObject $list) | Should -Be @('$[3000]|jwt')
    }

    It 'scans a long text with no run of base64 in it without a finding' {
        (Test-ConnectSecretFree -InputObject ('word ' * 400000)).clean | Should -BeTrue
        (Test-ConnectSecretFree -InputObject (New-RunText 2000000)).clean | Should -BeFalse
    }

    It 'does not join the lines of a text: four SHA-256 digests on four lines are no blob' {
        $lines = 1..4 | ForEach-Object { New-Hex 64 }
        (Test-ConnectSecretFree -InputObject ($lines -join "`n")).clean | Should -BeTrue
        (Test-ConnectSecretFree -InputObject ($lines -join "`r`n")).clean | Should -BeTrue
    }

    It 'joins what only invisible characters split: a run of 300 characters with a zero-width space and a soft hyphen in it is a blob' {
        $run = New-RunText 300
        $split = $run.Insert(100, [string][char]0x200B).Insert(200, [string][char]0xAD)
        Get-FindingPair (Test-ConnectSecretFree -InputObject $split) | Should -Be @('$|credential-blob')
    }

    It 'does not flag words that only name a secret, in code or in prose: <Text>' -ForEach @(
        @{ Text = '$passphrase = Read-Host -AsSecureString' }
        @{ Text = 'param([string]$Token, [securestring]$SecurityPin)' }
        @{ Text = 'Set-OBMachineSetting -EncryptionPassPhrase $passphrase -SecurityPin $pin' }
        @{ Text = 'The password is read from Key Vault by the host.' }
    ) {
        (Test-ConnectSecretFree -InputObject $Text).clean | Should -BeTrue
    }

    It 'does not flag text that was redacted before: <Case>' -ForEach @(
        @{ Case = 'an account key'; Text = 'AccountKey=[redacted];EndpointSuffix=core.windows.net' }
        @{ Case = 'a signature'; Text = 'sv=2024-11-04&sig=[redacted]&se=2027-01-01' }
        @{ Case = 'the start of a redaction that a cut left'; Text = 'AccountName=a;AccountKey=[reda' }
    ) {
        (Test-ConnectSecretFree -InputObject $Text).clean | Should -BeTrue
    }

    It 'reads the text of a URI and of an XML node' {
        $uri = [uri]('https://h.example/p?' + (New-Sample 'sas'))
        Get-FindingPair (Test-ConnectSecretFree -InputObject @{ link = $uri }) | Should -Be @('$.link|sas')
        $xml = [xml]('<a>' + ('<b>x</b>' * 40) + '</a>')
        Get-FindingPair (Test-ConnectSecretFree -InputObject @{ doc = $xml }) | Should -Be @('$.doc|credential-blob')
    }
}

Describe 'ConvertTo-ConnectBoundedText and Test-ConnectSecretFree together' {

    It 'returns text that the checker finds clean, for <Name>' -ForEach $script:SecretPositiveRow {
        $text = 'before ' + (New-Sample $Sample) + ' after password=hunter2 and /a/b?api-version=2026-01-01'
        foreach ($limit in @(5, 40, 400, 100000)) {
            $bounded = ConvertTo-ConnectBoundedText -Text $text -MaxChars $limit
            $result = Test-ConnectSecretFree -InputObject $bounded
            $result.clean | Should -BeTrue -Because "the text cut at $limit holds $(@($result.findings | ForEach-Object { $_.kind }) -join ', ')"
        }
    }

    It 'stays clean for the checker at every cut length of a text that holds several secrets' {
        $text = "token=$(New-UniqueJwt) AccountKey=abc123 sig=$('A' * 30) password: hunter2 clientSecret=zzz <ManagementCertificate>abc</ManagementCertificate>"
        $full = ConvertTo-ConnectBoundedText -Text $text -MaxChars 1000
        for ($limit = 1; $limit -le $full.Length; $limit++) {
            $cut = ConvertTo-ConnectBoundedText -Text $text -MaxChars $limit
            (Test-ConnectSecretFree -InputObject $cut).clean | Should -BeTrue -Because "the text cut at $limit is $cut"
            ConvertTo-ConnectBoundedText -Text $cut -MaxChars $limit | Should -BeExactly $cut
        }
    }
}
