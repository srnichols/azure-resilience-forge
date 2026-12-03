#Requires -Version 7.4

# Shared helpers of the offline tests that guard fixtures, and of the scripts that write them. Dot-source this file; it is not a module. It defines
# functions only: nothing else runs when it is loaded.
#
#   Enter-NoAzureGuard         puts a shim az first on the PATH that exits 9, and an empty Azure configuration folder.
#   Exit-NoAzureGuard          undoes it.
#   ConvertTo-RedactedFixture  text in, text out: replaces what must never reach a fixture and throws if any of it remains.
#   Get-FixtureLeak            the leak check on its own: the classes of value a text still holds. The tests run it over every committed fixture.
#   The other Fixture helpers  (Get-FixtureRule, Get-FixturePlaceholder, Get-FixtureKnownName, Get-FixtureKnownForm,
#                              ConvertTo-FixtureIpKey, Get-FixtureUrlReplacement, ConvertFrom-FixtureEscape) belong to the two
#                              functions above.

Set-StrictMode -Version Latest

function Enter-NoAzureGuard {
    <#
    .SYNOPSIS
        Makes every az call of this process fail with exit code 9, and gives az an empty configuration folder.

    .DESCRIPTION
        Writes a shim az (az.cmd on Windows, a shell script elsewhere) under <Root>/az-shim that prints the arguments it
        was given and exits 9, puts that folder first on the PATH and points AZURE_CONFIG_DIR at an empty folder under
        <Root>. A test that loads ScanQuery.psm1 or an engine calls this in BeforeAll and registers
        Mock az -ModuleName ScanEngine.Common afterwards: a mock that does not apply then fails with exit 9 and does not
        reach Azure. Never wrap it around a Pester run that needs the real az, az bicep build included.

    .PARAMETER Root
        A folder the caller owns, normally $TestDrive.

    .OUTPUTS
        A hashtable with the saved PATH and AZURE_CONFIG_DIR (Path, Config; Config is $null when it was not set). Pass
        it to Exit-NoAzureGuard.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Root)

    $shim = Join-Path $Root 'az-shim'
    $null = New-Item -ItemType Directory -Force -Path $shim
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    if ($IsWindows) {
        [System.IO.File]::WriteAllText((Join-Path $shim 'az.cmd'), "@echo off`r`necho unmocked az call: %* 1>&2`r`nexit /b 9`r`n", $utf8)
    }
    else {
        $script = Join-Path $shim 'az'
        [System.IO.File]::WriteAllText($script, "#!/bin/sh`necho `"unmocked az call: `$*`" >&2`nexit 9`n", $utf8)
        [System.IO.File]::SetUnixFileMode($script, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
    }
    $saved = @{ Path = $env:PATH; Config = $env:AZURE_CONFIG_DIR }
    $env:AZURE_CONFIG_DIR = Join-Path $Root 'no-azure-login'
    $env:PATH = $shim + [System.IO.Path]::PathSeparator + $env:PATH
    $saved
}

function Exit-NoAzureGuard {
    <#
    .SYNOPSIS
        Restores the PATH and AZURE_CONFIG_DIR that Enter-NoAzureGuard saved.

    .PARAMETER Saved
        What Enter-NoAzureGuard returned.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Saved)

    $env:PATH = $Saved.Path
    # An unset variable stays unset: assigning $null would leave a defined, empty one behind on some hosts.
    if ($null -eq $Saved.Config) { Remove-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -ErrorAction SilentlyContinue }
    else { $env:AZURE_CONFIG_DIR = $Saved.Config }
}

function Get-FixtureRule {
    <#
    .SYNOPSIS
        The patterns of the redactor and of its leak check, in one place.

    .DESCRIPTION
        A function and not a set of variables, so that loading this file defines no state. The replacement patterns are
        exact on purpose (hex digits around a GUID, the octet limits of an IPv4 address, whole host names); the leak
        patterns are looser, so that a value the replacement missed can still be found. LearnHost is the one host that
        may stay in a fixture: the documented Microsoft Learn links are allowed and nothing else.

        A value that directly follows a percent escape (a percent sign and two hex digits, as in the URL-encoded resource
        id %2f<guid>%2f) is not glued to anything: the escape is not part of the value. The GUID, IPv4 and host patterns
        accept the value there and leave the escape in place, and the host pattern does not start inside an escape. A
        value glued to any other hex digit or letter is still left in the text, and the leak check refuses it.

        An image digest after an at sign (repository@sha256:<64 hex digits>, and sha384 and sha512 with 96 and 128 digits,
        in either letter case, not glued to further digits or letters) is a value of its own: Digest matches the
        algorithm and the digits, and the at sign and what is before it stay. The Email pattern needs a domain and never
        matches such a reference, but EmailLeak reads repository@sha256 as an address, so the digest is replaced first
        and <name-n> follows the at sign, which EmailLeak does not match. The leak patterns are not extended: a bare
        digest without an at sign (sha256:<hex digits>) is no leak class and stays as it is.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $suffix = 'windows\.net|azure\.com|azure\.net|microsoft\.com|onmicrosoft\.com|microsoftonline\.com|microsoftonline-p\.com|windowsazure\.com|windowsazure\.cn|chinacloudapi\.cn|usgovcloudapi\.net|azurecr\.io|azurewebsites\.net|azure-api\.net|azure-automation\.net|azureedge\.net|azurefd\.net|cloudapp\.net|trafficmanager\.net|loganalytics\.io|applicationinsights\.io|azmk8s\.io|sharepoint\.com|office\.com|office365\.com|live\.com'
    $octet = '(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
    $guid = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
    $stop = '\s"''<>\\'
    $afterEscape = '(?<=%[0-9A-Fa-f]{2})'

    @{
        LearnHost       = 'learn.microsoft.com'
        Placeholder     = '<(?:name|guid|host|ip|email)-[0-9]+>'
        Url             = '(?<scheme>[A-Za-z][A-Za-z0-9+.-]{1,15})://(?<authority><(?:host|ip)-[0-9]+>|[A-Za-z0-9._~%!$&*+=:@\[\]-]+)(?<path>/[^?#' + $stop + ']*)?(?:\?(?<query>[^#' + $stop + ']*))?(?:#[^' + $stop + ']*)?'
        Digest          = '(?<=@)(?:sha256:[0-9A-Fa-f]{64}|sha384:[0-9A-Fa-f]{96}|sha512:[0-9A-Fa-f]{128})(?![0-9A-Za-z])'
        Email           = '(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}(?![A-Za-z0-9-])'
        Host            = '(?:(?<![A-Za-z0-9.-])(?!(?<=%)[0-9A-Fa-f]{2}[A-Za-z0-9-])|' + $afterEscape + ')(?:[A-Za-z0-9-]+\.)*(?:' + $suffix + ')(?:\.[A-Za-z0-9-]+)*(?![A-Za-z0-9-])'
        Guid            = '(?:(?<![0-9A-Fa-f])|' + $afterEscape + ')' + $guid + '(?![0-9A-Fa-f])'
        Ipv4            = '(?:(?<![0-9A-Za-z.])|' + $afterEscape + ')(?:' + $octet + '\.){3}' + $octet + '(?![0-9A-Za-z]|\.[0-9])'
        Ipv4Text        = '\A(?:' + $octet + '\.){3}' + $octet + '\z'
        Ipv6Candidate   = '(?<![0-9A-Za-z:.])(?=[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:)[0-9A-Fa-f:]{2,45}(?![0-9A-Za-z:])'
        GuidLeak        = $guid
        Ipv4Leak        = '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
        HostLeak        = '[A-Za-z0-9-]+\.(?:' + $suffix + ')(?![A-Za-z0-9-])'
        LearnStandalone = '(?<![A-Za-z0-9.-])learn\.microsoft\.com(?![A-Za-z0-9-]|\.[A-Za-z0-9-])'
        EmailLeak       = '(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+'
        UrlLeak         = '[A-Za-z][A-Za-z0-9+.-]{1,15}://(?!<(?:host|ip)-[0-9]+>|learn\.microsoft\.com(?![A-Za-z0-9_@%~-]|\.[A-Za-z0-9-])|/)'
        Secret          = @(
            'eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*'
            '(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{20,}'
            '(?i)\b(?:sig|signature|token|access_token|refresh_token|id_token|client_secret|secret|password|pwd|accountkey|sharedaccesskey|sharedaccesssignature|apikey|api-key|key)=[^&\s"'']+'
            '-----BEGIN [A-Z0-9 ]+-----'
            '(?i)"(?:password|passwd|pwd|secret|clientsecret|client_secret|apikey|api_key|accesskey|primarykey|secondarykey|sharedaccesskey|saskey|sastoken|accesstoken|refreshtoken|idtoken|token|connectionstring)"\s*:\s*"[^"]+"'
            '[A-Za-z0-9+/]{86}=='
            '(?i)\bDefaultEndpointsProtocol='
        )
    }
}

function Get-FixturePlaceholder {
    <#
    .SYNOPSIS
        The placeholder of a value, such as <guid-1>: the same value always gets the same one.

    .DESCRIPTION
        The registry maps "<kind>|<value in lower case>" to the placeholder and holds one counter per kind, under
        "#<kind>". It holds the real values, in memory only: never write it to a file or to the console.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Registry,
        [Parameter(Mandatory)][ValidateSet('name', 'guid', 'host', 'ip', 'email')][string]$Kind,
        [Parameter(Mandatory)][string]$Value
    )

    $key = '{0}|{1}' -f $Kind, $Value.ToLowerInvariant()
    if (-not $Registry.ContainsKey($key)) {
        $counter = '#' + $Kind
        $next = if ($Registry.ContainsKey($counter)) { [int]$Registry[$counter] + 1 } else { 1 }
        $Registry[$counter] = $next
        $Registry[$key] = '<{0}-{1}>' -f $Kind, $next
    }
    [string]$Registry[$key]
}

function Get-FixtureKnownName {
    <#
    .SYNOPSIS
        The names to replace: trimmed, without blanks and duplicates, the longest first.

    .DESCRIPTION
        A name of fewer than three characters is refused (ArgumentException, without the name in the message): it would
        rewrite ordinary words. Longest first, so that a name that contains another is replaced whole.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string[]]$KnownName = @())

    $unique = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $KnownName) {
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $trimmed = $name.Trim()
        if ($trimmed.Length -lt 3) {
            throw [System.ArgumentException]::new('A known name needs at least three characters, because a shorter one would rewrite ordinary text; list the longer form of the name.', 'KnownName')
        }
        $unique[$trimmed] = $trimmed
    }
    @($unique.Values | Sort-Object -Property @{ Expression = { $_.Length }; Descending = $true }, @{ Expression = { $_ }; Descending = $false })
}

function Get-FixtureKnownForm {
    <#
    .SYNOPSIS
        The spellings of the known names that the redactor replaces: each name as written, and its percent-encoded form when
        that differs, the longest first.

    .DESCRIPTION
        A name reaches an answer twice: as written, and inside a URL-encoded resource id or a portal link, where a character
        outside A-Za-z0-9-._~ is a percent escape (a colon is %3A, a space %20, a slash %2F). The encoded form is what
        [System.Uri]::EscapeDataString writes for the name, and it is listed only when it differs from the name. Every form
        comes with the name it stands for (Text and Name), so that both spellings of a name get one placeholder. The longest
        form comes first: an encoded form is longer than its literal, and a name that starts another must not take its place.
        A form that two names would share (the encoded form of one is the other as written) belongs to the name written that
        way. The caller matches the forms in either letter case, because the hex digits of an escape come in both. No other
        encoding is added: a name written with a JSON \uXXXX escape or an HTML entity stays in the text, and the leak check,
        which reads those escapes, refuses it (a known limit). A name of fewer than three characters is refused, as
        Get-FixtureKnownName refuses it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string[]]$KnownName = @())

    $names = @(Get-FixtureKnownName -KnownName $KnownName)
    $forms = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $names) { $forms[$name] = $name }
    foreach ($name in $names) {
        $encoded = [System.Uri]::EscapeDataString($name)
        if ($encoded -cne $name -and -not $forms.ContainsKey($encoded)) { $forms[$encoded] = $name }
    }
    @($forms.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Text = $_.Key; Name = $_.Value } } |
            Sort-Object -Property @{ Expression = { $_.Text.Length }; Descending = $true }, @{ Expression = { $_.Text }; Descending = $false })
}

function ConvertTo-FixtureIpKey {
    <#
    .SYNOPSIS
        The text an address is registered under, or $null when the text is not an address.

    .DESCRIPTION
        An IPv6 address in its canonical form (so that two spellings of one address share a placeholder); an IPv4
        address as it was written. A text with colons counts only when .NET parses it as IPv6, which keeps clock times and
        hardware addresses out.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Value,
        [hashtable]$Rule
    )

    $address = $null
    if ($Value.Contains(':') -and $Value.Split(':').Count -ge 3 -and [System.Net.IPAddress]::TryParse($Value, [ref]$address)) {
        return $address.ToString()
    }
    if ($null -eq $Rule) { $Rule = Get-FixtureRule }
    if ([regex]::IsMatch($Value, $Rule.Ipv4Text)) { return $Value }
    $null
}

function Get-FixtureUrlReplacement {
    <#
    .SYNOPSIS
        The replacement text of one URL match: the host as a placeholder, the path kept, the query reduced to api-version.

    .DESCRIPTION
        Credentials, the port and the fragment are dropped. The host is replaced by <host-n> (<ip-n> for an address), except
        the Microsoft Learn host. A query string keeps only its api-version parameters, because a SAS token, a skip token or
        a key must never survive and the api-version is what the tests compare.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Text.RegularExpressions.Match]$Match,
        [Parameter(Mandatory)][hashtable]$Registry,
        [hashtable]$Rule
    )

    if ($null -eq $Rule) { $Rule = Get-FixtureRule }
    $authority = $Match.Groups['authority'].Value
    if ([regex]::IsMatch($authority, '\A<(?:host|ip)-[0-9]+>\z')) {
        $replacement = $authority
    }
    else {
        $hostText = $authority.Substring($authority.LastIndexOf('@') + 1)
        $hostName = if ($hostText.StartsWith('[')) { $hostText.TrimStart('[').Split(']')[0] } else { $hostText.Split(':')[0] }
        $addressKey = if ($hostName.Length -gt 0) { ConvertTo-FixtureIpKey -Value $hostName -Rule $Rule } else { $null }
        if ($hostName.Length -eq 0) { $replacement = '' }
        elseif ($hostName -ieq $Rule.LearnHost) { $replacement = $hostName }
        elseif ($null -ne $addressKey) { $replacement = Get-FixturePlaceholder -Registry $Registry -Kind 'ip' -Value $addressKey }
        else { $replacement = Get-FixturePlaceholder -Registry $Registry -Kind 'host' -Value $hostName }
    }
    $kept = @(($Match.Groups['query'].Value -split '&') | Where-Object { $_ -match '\Aapi-version=[A-Za-z0-9.-]{1,40}\z' })
    $query = if ($kept.Count -gt 0) { '?' + ($kept -join '&') } else { '' }
    $Match.Groups['scheme'].Value + '://' + $replacement + $Match.Groups['path'].Value + $query
}

function ConvertFrom-FixtureEscape {
    <#
    .SYNOPSIS
        Undoes the usual escapes of JSON text, URLs and HTML, so that the leak check can read what an escape hides.

    .DESCRIPTION
        \uXXXX, \/, percent escapes and HTML entities, each once. The result is only read by the leak check.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $decoded = [regex]::Replace($Text, '\\u([0-9A-Fa-f]{4})', { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
    $decoded = $decoded.Replace('\/', '/')
    [System.Net.WebUtility]::HtmlDecode([System.Uri]::UnescapeDataString($decoded))
}

function Get-FixtureLeak {
    <#
    .SYNOPSIS
        The classes of value that a text still holds and that must never reach a committed fixture.

    .DESCRIPTION
        Looser than the replacement on purpose, and applied to the text and to a copy with its escapes undone: a value the
        replacement missed (glued to hex digits, written with escapes, a five-part dotted number) is found here. A
        placeholder is never a leak. Classes, in this fixed order: GUID, IPv4 address, IPv6 address, Azure or Microsoft host
        (the Microsoft Learn host excepted), email address, URL (any host that is neither a placeholder nor the Learn host),
        known name, secret (a token, a key, a signature, a password). It returns the class names and never a value; it
        does not throw. ConvertTo-RedactedFixture throws for the first class, and the fixture tests run this over every
        committed fixture.

    .PARAMETER Text
        The text to inspect.

    .PARAMETER KnownName
        The names that must not remain (the same list that was given to ConvertTo-RedactedFixture).

    .OUTPUTS
        The class names found, once each; nothing when the text is clean. Wrap the call in @() to count them.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [string[]]$KnownName = @()
    )

    $rule = Get-FixtureRule
    $names = @(Get-FixtureKnownName -KnownName $KnownName)
    $subjects = [System.Collections.Generic.List[string]]::new()
    $subjects.Add($Text)
    $decoded = ConvertFrom-FixtureEscape -Text $Text
    if ($decoded -cne $Text) { $subjects.Add($decoded) }

    $order = @('GUID', 'IPv4 address', 'IPv6 address', 'Azure or Microsoft host', 'email address', 'URL', 'known name', 'secret')
    $found = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($subject in $subjects) {
        $withoutPlaceholders = [regex]::Replace($subject, $rule.Placeholder, ' ')
        $withoutLearn = [regex]::Replace($subject, $rule.LearnStandalone, ' ', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ([regex]::IsMatch($subject, $rule.GuidLeak)) { [void]$found.Add('GUID') }
        if ([regex]::IsMatch($subject, $rule.Ipv4Leak)) { [void]$found.Add('IPv4 address') }
        foreach ($candidate in [regex]::Matches($subject, $rule.Ipv6Candidate)) {
            if ($null -ne (ConvertTo-FixtureIpKey -Value $candidate.Value -Rule $rule)) { [void]$found.Add('IPv6 address') }
        }
        if ([regex]::IsMatch($withoutLearn, $rule.HostLeak, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { [void]$found.Add('Azure or Microsoft host') }
        if ([regex]::IsMatch($subject, $rule.EmailLeak)) { [void]$found.Add('email address') }
        if ([regex]::IsMatch($subject, $rule.UrlLeak, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { [void]$found.Add('URL') }
        foreach ($name in $names) {
            if ($withoutPlaceholders.IndexOf($name, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { [void]$found.Add('known name') }
        }
        foreach ($pattern in $rule.Secret) {
            if ([regex]::IsMatch($subject, $pattern)) { [void]$found.Add('secret') }
        }
    }
    $order | Where-Object { $found.Contains($_) }
}

function ConvertTo-RedactedFixture {
    <#
    .SYNOPSIS
        Text in, text out: replaces what must never reach a committed fixture with stable placeholders, and throws if any of
        it remains.

    .DESCRIPTION
        Replaced, in this order: URLs (the host becomes <host-n> or <ip-n> except the Microsoft Learn host; credentials, port,
        fragment and every query parameter except api-version are dropped), image digests after an at sign (the algorithm and
        the hex digits become <name-n>: repository@<name-n>; a bare digest with no at sign stays as it is), email addresses
        (<email-n>), Azure and Microsoft host names such as *.windows.net, *.azure.com, *.azure.net, *.microsoft.com
        (<host-n>; the Learn host stays), the names in -KnownName (<name-n>; as written and percent-encoded, see below), GUIDs
        (<guid-n>: subscription, tenant and workspace ids among them), IPv4 and IPv6 addresses (<ip-n>; a prefix length stays).
        The same value always gets the same placeholder, in any letter case, and the output of a call is accepted again
        unchanged. A placeholder is a bracketed token, so it never looks like what the leak check hunts. A digest and a listed
        name share the <name-n> counter, and the digests are numbered first.

        A listed name is replaced in two spellings, with one placeholder for both: as written, and as [System.Uri]::EscapeDataString
        writes it (a colon is %3A, a space %20, a slash %2F; Get-FixtureKnownForm), the hex digits of an escape in either letter
        case, because a URL-encoded resource id or a portal link spells a name that way. No other encoding is replaced: a name
        written with a JSON \uXXXX escape or an HTML entity stays in the text, and the leak check, which reads those escapes,
        refuses it (a known limit).

        Afterwards Get-FixtureLeak looks again with looser patterns, on the text and on a copy with its escapes undone. If
        a class remains, the function throws an InvalidOperationException whose message names the class and never the value
        ("Redaction left a GUID in the fixture."); fix the redactor, never the fixture. Secrets (tokens, keys, signatures,
        passwords) are never replaced, only refused. The function does not strip a response body: capture only the fields
        a fixture needs.

    .PARAMETER Text
        The text to redact (normally JSON).

    .PARAMETER KnownName
        Names the patterns cannot know: the resource group, storage account, vault, workspace and similar names, taken from
        the deployment outputs at run time, never typed into code. Replaced in any letter case,
        as written and percent-encoded, the longest spelling first. A name of fewer than three characters is refused.

    .PARAMETER Registry
        A hashtable that several calls share, so that one value has one placeholder in every fixture of a run and the
        numbering continues. Without it each call numbers from one. It holds the real values, in memory only: never write
        it to disk or to the console.

    .OUTPUTS
        The redacted text.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [string[]]$KnownName = @(),
        [hashtable]$Registry
    )

    $rule = Get-FixtureRule
    $names = @(Get-FixtureKnownName -KnownName $KnownName)
    if ($null -eq $Registry) { $Registry = @{} }
    $ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $exact = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant

    $result = [regex]::Replace($Text, $rule.Url, { param($m) Get-FixtureUrlReplacement -Match $m -Registry $Registry -Rule $rule }, $ignoreCase)
    $result = [regex]::Replace($result, $rule.Digest, { param($m) Get-FixturePlaceholder -Registry $Registry -Kind 'name' -Value $m.Value }, $ignoreCase)
    $result = [regex]::Replace($result, $rule.Email, { param($m) Get-FixturePlaceholder -Registry $Registry -Kind 'email' -Value $m.Value }, $exact)
    $result = [regex]::Replace($result, $rule.Host, {
            param($m)
            if ($m.Value -ieq $rule.LearnHost) { return $m.Value }
            Get-FixturePlaceholder -Registry $Registry -Kind 'host' -Value $m.Value
        }, $ignoreCase)
    $forms = @(Get-FixtureKnownForm -KnownName $names)
    if ($forms.Count -gt 0) {
        $formName = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($form in $forms) { $formName[$form.Text] = $form.Name }
        # Existing placeholders are matched first and handed back, so a name that is part of a placeholder's word
        # (host, name) cannot damage one, and the output of a call can be redacted again. A name is one alternative as
        # written and one percent-encoded, the longest first, and both map back to the name: one placeholder for both.
        $namePattern = '(?<placeholder>' + $rule.Placeholder + ')|(?<known>' + (($forms | ForEach-Object { [regex]::Escape($_.Text) }) -join '|') + ')'
        $result = [regex]::Replace($result, $namePattern, {
                param($m)
                if (-not $m.Groups['known'].Success) { return $m.Value }
                $name = if ($formName.ContainsKey($m.Value)) { $formName[$m.Value] } else { $m.Value }
                Get-FixturePlaceholder -Registry $Registry -Kind 'name' -Value $name
            }, $ignoreCase)
    }
    $result = [regex]::Replace($result, $rule.Guid, { param($m) Get-FixturePlaceholder -Registry $Registry -Kind 'guid' -Value $m.Value }, $exact)
    $result = [regex]::Replace($result, $rule.Ipv4, { param($m) Get-FixturePlaceholder -Registry $Registry -Kind 'ip' -Value $m.Value }, $exact)
    $result = [regex]::Replace($result, $rule.Ipv6Candidate, {
            param($m)
            $key = ConvertTo-FixtureIpKey -Value $m.Value -Rule $rule
            if ($null -eq $key) { return $m.Value }
            Get-FixturePlaceholder -Registry $Registry -Kind 'ip' -Value $key
        }, $exact)

    $leaks = @(Get-FixtureLeak -Text $result -KnownName $names)
    if ($leaks.Count -gt 0) {
        throw [System.InvalidOperationException]::new("Redaction left a $($leaks[0]) in the fixture.")
    }
    $result
}
