#Requires -Version 7.4

<#
.SYNOPSIS
    Shared builders, the legacy adapter and the one Azure door of the Scan station.

.DESCRIPTION
    New-ScanFinding and New-ScanEngineResult build objects that obey the scan-result contract, so an engine never writes the
    shape by hand. Get-DerivedEngineScore and Get-CoverageFactor are the two scoring inputs of the scan-scoring contract and the scan-result contract.
    ConvertTo-ScanEngineResultFromLegacy adapts a v1 plug-in result and never raises its coverage above what it shows.

    Invoke-ScanAzRest is the only place a scan module calls Azure. It is a thin wrapper over az rest and is mocked in
    every test, so this phase never reaches Azure:

        Invoke-ScanAzRest -Context <pscustomobject> -Uri <string>
            [-Method <GET, PUT, POST, PATCH or DELETE>, default GET]
            [-Body <object>] [-UriParameter <hashtable>] [-Headers <hashtable>] [-Resource <string>]

    It returns the parsed JSON body only ($null when the body is empty): az rest prints neither the status code nor a
    header. The body, the headers and the query parameters reach az only as one-line temporary JSON files that are removed
    in a finally block. -Uri is checked for the characters that the Windows az.cmd shim damages. A plan preflight context
    also applies a read-request policy: GET and the known query POST endpoints are allowed, and every other request is
    refused before az starts. A run context is not subject to that plan policy. The help of Invoke-ScanAzRest says what the wrapper
    enforces and what it leaves to the caller. A context without DeadlineUtc has no deadline.
    It throws only these typed errors (throw <ErrorRecord>, so the FullyQualifiedErrorId is the name), each with a
    fixed-template message that holds no text of the service answer and no identity:

        ScanDeadlineExceeded   the deadline has passed; nothing was sent
        ScanAzRestRefused      -Uri or -Resource holds a character the Windows az.cmd shim damages, a header holds a line
                               break, -Body is a string, -Method is not exactly one of the five verbs, or a plan
                               preflight tries a request that is not a read; the message names the parameter or verb,
                               never the URI or its value
        ScanAzRestFailed       a non-zero exit or output that is not JSON; the exception has ExitCode, StatusCode,
                               ServiceErrorCode and InnerErrorCodes. An offline process (a plan made with a placeholder
                               subscription, see AzureOffline.psm1) gets exit code 1 and no status, which is what a CLI
                               that is not signed in gives, and az is not started

    Get-ScanCleanupContext gives a cleanup that must run after a deadline a copy of the context with a fresh deadline.
    Get-ScanDeadline gives the deadline of one module: its start plus options.timeoutMinutes when that is a usable number, else 15 minutes.
    ConvertTo-ScanDouble reads a value as a finite number when its type is a number type, and is the one place where the deadline, the legacy
    adapter and the table of the orchestrator decide what a number is.
    New-PlanPreflightContext makes the shallow module copy that carries DeadlineUtc, PriorResults and the plan marker
    without changing the caller-owned context. Real-run contexts do not gain a contract member; only an explicit plan marker
    changes the request policy.
    ConvertTo-ScanRedactedMessage is the one redaction of the orchestrator and Get-ScanPlan.ps1 for the text they keep of a module.

    The module is pure apart from Invoke-ScanAzRest, uses no module-level state that a caller can change, and is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: the orchestrator and ScanProfile load the same JSON module, and a second load would replace the one they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')

# Typed errors: one exception class for each name, thrown inside an ErrorRecord whose id is exactly the name. The
# constructor takes object for the optional members, because a string parameter would turn $null into ''.
if (-not ('ScanAzRestFailed' -as [type])) {
    Add-Type -TypeDefinition @'
public class ScanDeadlineExceeded : System.Exception { public ScanDeadlineExceeded(string message) : base(message) { } }
public class ScanAzRestRefused : System.Exception { public ScanAzRestRefused(string message) : base(message) { } }
public class ScanAzRestFailed : System.Exception {
    public int ExitCode { get; private set; }
    public object StatusCode { get; private set; }
    public string ServiceErrorCode { get; private set; }
    public string[] InnerErrorCodes { get; private set; }
    public ScanAzRestFailed(int exitCode, object statusCode, object serviceErrorCode, string[] innerErrorCodes, string message) : base(message) {
        ExitCode = exitCode; StatusCode = statusCode; ServiceErrorCode = serviceErrorCode as string; InnerErrorCodes = innerErrorCodes;
    }
}
'@
}

function New-ScanHashSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param([Parameter(Mandatory)][string[]]$Value)

    [System.Collections.Generic.HashSet[string]]::new($Value, [System.StringComparer]::Ordinal)
}

$script:States = New-ScanHashSet -Value @('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')
$script:Modes = New-ScanHashSet -Value @('gate', 'advisory')
$script:Severities = New-ScanHashSet -Value @('critical', 'high', 'medium', 'low', 'info')
$script:Methods = New-ScanHashSet -Value @('GET', 'PUT', 'POST', 'PATCH', 'DELETE')
$script:Categories = New-ScanHashSet -Value @('malware', 'posture', 'threat-intel', 'classification', 'isolation', 'vulnerability', 'secret', 'anomaly', 'policy', 'ai-safety', 'advisory')
$script:SeverityScore = @{ critical = 0.0; high = 0.25; medium = 0.6; low = 0.85; info = 1.0 }
$script:TokenPattern = '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])'
$script:DefaultTimeoutMinutes = 15.0
# The variable that Enter-AzureOffline of AzureOffline.psm1 sets. It is read here and not imported from there: many tests copy this module into a tree of their own, and a new import would break each of them.
$script:OfflineVariable = 'FORGE_AZURE_OFFLINE'
$script:PlanReadPostUriPattern = @(
    '\Ahttps://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources\z'
    '\Ahttps://api\.loganalytics\.io/v1/workspaces/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/query\z'
    '\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/.+/backupInstances/[^/]+/findRestorableTimeRanges\z'
)
$script:HttpPhrases = @{
    'Bad Request' = 400; 'Unauthorized' = 401; 'Forbidden' = 403; 'Not Found' = 404; 'Method Not Allowed' = 405; 'Request Timeout' = 408
    'Conflict' = 409; 'Gone' = 410; 'Precondition Failed' = 412; 'Unprocessable Entity' = 422; 'Too Many Requests' = 429
    'Internal Server Error' = 500; 'Bad Gateway' = 502; 'Service Unavailable' = 503; 'Gateway Timeout' = 504
}

function New-ScanResultError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Get-ScanMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Format-ScanTimestamp {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-ScanDouble {
    <#
    .SYNOPSIS
        A finite number from a value whose type is a number type, or $null.

    .DESCRIPTION
        A number type is byte, sbyte, short, ushort, int, uint, long, ulong, single, double, decimal or big integer (the type that ConvertFrom-Json
        gives an integer above [long]::MaxValue). Text, a boolean, a character, a date, a time span, a list and null are not numbers here,
        although PowerShell would convert some of them: a result or an option that a module wrote is not trusted to be one. NaN, an infinity and
        a big integer that no double holds (it converts to an infinity) give $null as well. A value above the range of a [long] is still a
        number and comes back as a double, so a caller that needs a whole count compares and clamps it instead of casting the value, which throws.

    .PARAMETER Value
        The value to read.

    .EXAMPLE
        $minutes = ConvertTo-ScanDouble -Value $options['timeoutMinutes']
    #>
    [CmdletBinding()]
    [OutputType([System.Nullable[double]])]
    param([AllowNull()][object]$Value)

    $isNumber = $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or
        $Value -is [int64] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [System.Numerics.BigInteger]
    if (-not $isNumber) { return $null }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $null }
    $number
}

# The rules of ConvertTo-ScanRedactedMessage, in the order they run. Single-quoted patterns: a doubled quote inside is a single quote.
# A rule keeps the name and the separator it matched (group 1) and replaces the value. The name rule, the last one, names a credential by words
# that may sit anywhere in a name (AccountKey, client_secret, x-api-key), and sig only as a whole segment of a name, so design= is left alone.
# In the Authorization rule and the name rule a value in quotes also takes the text glued to its closing quote, up to the next delimiter, as a
# value without quotes does: if it did not, the text left behind would be read as the value of the name on a second pass.
# The Cookie rule runs before the Authorization rule, because it takes the rest of the message: an Authorization rule that ran first would take
# the Cookie label as a part of its text and stop at the first semicolon, and the cookies after the first would stay.
# Neither of these two rules has a word boundary before its label, so that a label that has word characters before it (HTTP_AUTHORIZATION=,
# xcookie:) is taken whole. With a boundary the last rule read such a label as a name and took its first word only, and a credential or a second
# cookie after that word stayed (a mutant that removed the boundary survived the tests, and it redacted more, not less).
# The Authorization rule stops at a quote, because the quote closes the text that holds the header (a JSON string, a logfmt value), except a quote
# that opens the value of a credential name: Authorization: Basic abc api_key="V" is taken whole. Without that exception the rule would swallow
# the name api_key and stop at the quote, and the name rule would never see the value. The name that the exception looks for is the one the
# name rule reads, so both are built from one definition, RedactCredentialName, and a name that the name rule does not know (user="bob") still
# ends the header. A quote after such a name is read from the character right after it: white space, a comma, a semicolon, a closing bracket, a
# greater-than sign, the same quote again or the end of the text mean that it closes the string that holds the header (after the padding of a
# base64 credential or an empty parameter, as the next key follows it), and any other character is the first one of a value. The text after
# the closing quote cannot tell the two apart: it is the quote of the outer string when a value sits inside a string of the other quote kind.
# A quoted text that a colon or an equals sign follows is a name and not a value, so it does not open one either. Both quote kinds are
# made from one template, so that they cannot come to differ.
# The cap is the number of characters that are looked at. The output is cut at 300, and the patterns take time that grows with the square of the
# length on a message of one repeated word, so the cap is what bounds the cost: the slowest shape measured (pwd repeated) took about 575 ms at
# 8192 characters and takes about 45 ms at 2048.
$script:MaxRedactInput = 2048
$script:RedactFormatCharacter = [regex]::new('\p{Cf}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:RedactControlCharacter = [regex]::new('[\p{C}\p{Zl}\p{Zp}]', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$redactQuoted = '(?:"(?:[^"\\\r\n]|\\.)*"?|''(?:[^''\\\r\n]|\\.)*''?)'
$redactCredentialName = '(?:[\w.\-]*(?:token|key|secret|password|passwd|pwd|signature|credential|authorization|cookie)[\w.\-]*|(?:[\w.\-]*[._\-])?sig(?:[._\-][\w.\-]*)?)'
$redactHeaderValue = '(?:' + ((@('"', '''') | ForEach-Object {
            $quote = $_
            $quote + '(?![\s,;)\]}>' + $quote + ']|\z)(?:[^' + $quote + '\\\r\n]|\\.)*(?:' + $quote + '(?!\s*[:=])|\z)'
        }) -join '|') + ')'
$redactHeaderText = '(?:[^,;)\]}"''\r\n]|(?<=(?<![\w.\-])' + $redactCredentialName + '\s*[:=]\s*)' + $redactHeaderValue + ')'
$script:RedactRule = @(
    @{ Pattern = '(?i)bearer\s+[A-Za-z0-9\-\._~\+/]+=*'; Replacement = 'bearer <redacted>' }
    @{ Pattern = 'eyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]*'; Replacement = '<token-redacted>' }
    @{ Pattern = '(?i)\b([a-z][a-z0-9+.\-]*://)[^\s/?#@"'']+@'; Replacement = '$1<redacted>@' }
    @{ Pattern = '(https?://[^\s?"'']+)\?[^\s"'']*'; Replacement = '$1?<redacted>' }
    @{ Pattern = '(?i)((?:set-)?cookie\s*:\s*)[^\r\n]+'; Replacement = '$1<redacted>' }
    @{ Pattern = '(?i)((?:proxy-)?authorization\s*[:=](?>\s*))(?!bearer <redacted>)(?:' + $redactQuoted + $redactHeaderText + '*|' + $redactHeaderText + '+)'; Replacement = '$1<redacted>' }
    @{
        Pattern     = '(?i)(?<![\w.\-])((?:"|'')?' + $redactCredentialName + '(?:"|'')?\s*[:=](?>\s*))(?!bearer <redacted>)(?:' + $redactQuoted + '[^&\s"'',;)\]}]*|[^&\s"'',;)\]}]+)'
        Replacement = '$1<redacted>'
    }
) | ForEach-Object { [pscustomobject]@{ Regex = [regex]::new($_.Pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant); Replacement = $_.Replacement } }

function ConvertTo-ScanRedactedMessage {
    <#
    .SYNOPSIS
        Makes the text a module wrote fit to keep in a diagnostic or to print in a plan.

    .DESCRIPTION
        The one redaction of the orchestrator and Get-ScanPlan.ps1. It works in this order. It looks at the first 2048 characters of a message
        and no more. It removes every format character of the Basic Multilingual Plane (Unicode category Cf: a soft hyphen, a zero-width space
        or joiner, a byte order mark), so that one of them inside a name does not hide it. It turns every other control character (a line break
        is one), every private-use or unassigned code point, every half of a surrogate pair and the line and paragraph separators (U+2028,
        U+2029) into a space. An emoji is two halves, so it becomes two spaces, and so does a format character beyond that plane (U+E0001).
        A space splits a name, as the list at the end says.
        Then it replaces: a bearer token (bearer <redacted>), a JWT (<token-redacted>), the user name and password in the authority of a URL,
        the query string of an http or https URL, the value of a Cookie or Set-Cookie header, the value of an Authorization or
        Proxy-Authorization header, and the value of name=value, name: value and "name": "value" when the name holds token, key, secret, password,
        passwd, pwd, signature, credential, authorization or cookie (access_token, AccountKey, client_secret, x-api-key) or has sig as a whole
        segment (sig, x-sig). The value is replaced by <redacted>, and the name stays. A value in quotes runs on to the next delimiter like
        a value without quotes, so text that is glued to the closing quote goes with it. Last, the text is cut at 300 characters with ...
        added. A message that holds none of this and has 300 characters or fewer is returned as it was.

        Line breaks are spaces before the patterns run, so a Cookie or Set-Cookie header takes the rest of the message, and an Authorization or
        Proxy-Authorization header takes the text up to the next comma, semicolon, quote or closing bracket, not only the rest of its line.
        The Cookie rule runs before the Authorization rule, so a Cookie header that follows an Authorization header is taken whole, and the
        Authorization header does not end at the first semicolon of the cookies: Authorization: Basic abc Cookie: sid=V1; other=V2 becomes
        Authorization: <redacted>.
        The label of such a header may have other letters before it: HTTP_AUTHORIZATION=Basic abc becomes HTTP_AUTHORIZATION=<redacted>, and
        xcookie: sid=V1; other=V2 becomes xcookie: <redacted>.

        A quote that opens the value of a credential name does not end the text of an Authorization or Proxy-Authorization header:
        Authorization: Basic abc api_key="V" becomes Authorization: <redacted>, and so do a value in single quotes, a value after a colon and a name that
        follows an ampersand in place of the space. The text after such a value goes with it, up to the next comma, semicolon, closing bracket or quote.
        A quote after a credential name is told from the quote that closes the string that holds the header by the character right after it. A quote
        that is followed by white space, a comma, a semicolon, a closing bracket, a greater-than sign, the same quote again or the end of the text
        closes that string, as the quote after the base64 padding does in {"h":"Authorization: Basic bGdiNrPWdYp=","password":"V"}, where the base64
        text holds the word pwd: the header ends there, and the key that follows stays visible to the last rule. A quote that is followed by any other
        character opens a value, and what follows the closing quote of the value does not matter, so a value in single quotes inside a JSON string
        ({"msg":"Authorization: Basic abc api_key='V'"}) goes with the header. A quoted text that a colon or an equals sign follows, with or without
        white space before the sign, is a name and not a value, and it does not open one either.
        A credential name is a name that the last rule reads as one, and a quote after any other name still ends the text: Authorization: Basic abc
        user="bob" becomes Authorization: <redacted>"bob". A credential that follows after a comma or a semicolon, one whose value is not in quotes and one
        whose name is in quotes ("api_key":"V") are cleaned as well: the header stops before them or takes their value, and the last rule reads the rest.
        The exception is a quoted name that directly follows the separator of the header: Authorization: "api_key":"V" becomes
        Authorization: <redacted>"V".

        Redacting a result again changes nothing for the shapes that the rules cover, with two rare exceptions. The first is a result that was
        cut: it can end inside a replacement or right after it (bearer <re..., <redacted>...), and a second pass then reads that end as a value.
        The second is a URL with a credential name in it: the URL rules run before the header and name rules, and they do not match while a
        space, a slash, a question mark, a number sign or a quote stands between the :// and the @ or ?, so when a later rule takes a value that
        held such a character, a second pass lets a URL rule take more (s://Key:/;@ becomes s://Key:<redacted>;@ and then s://<redacted>@, and
        http://Authorization:c }? becomes http://Authorization:<redacted>}? and then http://Authorization:<redacted>}?<redacted>). In a message
        that was not cut, a second pass only ever adds redaction and never gives back text that the first pass took, and a third pass changed
        nothing in any case measured. The second exception did not occur in 340,000 messages built from the shapes of the rules, and it
        occurred in 6 of 300,000 random strings of 3 to 12 pieces of URL, header and delimiter text.

        The cap bounds the cost: on a message of one repeated word the patterns take time that grows with the square of the length, and the
        slowest shape measured (pwd repeated) took about 575 ms at 8192 characters and takes about 45 ms at 2048, on one machine.

        This is a best-effort cleaning of the shapes it knows, not a promise that no secret is left: a module should not put one in a
        message. It covers the text the orchestrator and the plan keep of a module (the exception text, the preflight rows). The warnings
        and the host text a module writes pass through as the module wrote them. These are known and are not covered:
          - A Digest Authorization value is cleaned only up to its first quote.
          - A flag whose value follows after a space (-p secret, --password secret, -Password secret) is not read, because it has no equals sign or colon.
          - A value that holds a comma, a space or a line break is cut at that character, and the rest of it stays.
          - A fullwidth equals sign or colon (U+FF1D, U+FF1A) is not read as a separator.
          - Look-alike letters in a name (a Cyrillic a for a Latin a) hide the name.
          - A JWT that a line break or a space splits is not recognised whole, so a part of it can stay.
          - Some redaction loses meaning: AuthorizationPermissionMismatch: ..., tokenCount=5 and keyVaultName=kv lose their values.
          - A quote that a backslash escapes is not read as the start or the end of a value, so a JSON text inside a JSON string is not cleaned: in
            api_key=\"V\" the value is the backslash, and api_key=\"V\" becomes api_key=<redacted>"V\"; the name in {\"password\":\"V\"} is not found,
            and that text stays as it was.
          - Other spellings of a quote are not read either: a JSON escape (\u0022), an HTML entity (&quot;) or a percent escape (%22) around a name
            or a value; a doubled quote inside a value (password="a""V" and password='a''V' keep "V" and 'V'); a backtick or a typographic quote
            around a name; and more than one backslash before a quote ({\\\"password\\\":\\\"V\\\"}). A name that is followed by a closing bracket
            or an index is not read: [api_key]="V", (api_key)="V" and api_key[0]="V" keep their values, and Authorization: Basic abc [api_key]="V"
            becomes Authorization: <redacted>]="V".
          - A quote that opens a value after an Authorization header is not read as one when the value starts with white space, a comma, a
            semicolon, a closing bracket or a greater-than sign: in Authorization: Basic abc api_key=",V" the header takes api_key= and stops at the
            quote, so ",V" stays.
          - A quoted text that a colon or an equals sign follows is a name and not a value, so a value that one follows stays after an Authorization
            header: in Authorization: Basic abc api_key="V" :tail the header takes api_key= and stops at the quote, so "V" :tail stays.
          - A quote that closes the string that holds the header but is followed by another character (a vertical bar, a slash, a letter) is read as
            the start of a value, and a key that the text up to the next quote holds can stay visible: in
            {"h":"Authorization: Basic bGdiNrPWdYp="|"password":"V"} the quote before password closes the value, the word password goes with the
            header, and V stays.
          - A character inside the word that names a credential hides the name when it is not removed. A control character, a private-use or
            unassigned code point, a half of a surrogate pair or a line or paragraph separator becomes a space and splits the word:
            pass<BEL>word=V becomes pass word=V and keeps its value (BEL is U+0007; NUL, ESC, DEL, NEL, a tab, an emoji and U+E0001 do the same).
          - A mark or a letter that shows nothing and is not a format character (U+034F, U+FE0F, U+0301, U+3164, U+115F, U+FFFC) stays in the
            text, so a name that holds one is not found.
          - An @ inside the user name or the password of a URL ends what is taken at the first @, so the rest stays: https://user:pa@V@host/db
            becomes https://<redacted>@V@host/db.
          - A separator that is not an equals sign or a colon is not read: in password => V the > is taken as the value, in password := V the =,
            and V stays in both, and password -> V and password(V) are left as they are.
          - An XML element (<password>V</password>) is not read. Of a pair of attributes (<add key="password" value="V"/>) only the word password
            is taken, and V stays. An attribute that is named like a credential (password="V") is read.
          - A Basic credential that no Authorization header holds (Basic and a base64 text) is not recognised.
          - A PEM block (a private key between its BEGIN and END lines) is not recognised, so its body stays.
          - A token that is known by its prefix (ghp_ for a GitHub token, AKIA for an AWS access key id) is not recognised unless a name that the
            last rule knows stands before it.
          - A JWT with one dot only (a header and a payload) is not recognised, because the pattern needs the second dot; the signature after it
            may be empty.

    .PARAMETER Text
        The message. Null and empty give an empty string.

    .EXAMPLE
        ConvertTo-ScanRedactedMessage -Text 'GET /x?access_token=abc123 failed'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][AllowNull()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $redacted = if ($Text.Length -gt $script:MaxRedactInput) { $Text.Substring(0, $script:MaxRedactInput) } else { $Text }
    # The format characters go first, so that one of them inside a name does not hide it, and the other control characters become spaces before the
    # patterns run, so that a header takes the rest of the message. A space splits a name, and a second pass can still redact more: the help lists both.
    $redacted = $script:RedactFormatCharacter.Replace($redacted, '')
    $redacted = $script:RedactControlCharacter.Replace($redacted, ' ')
    foreach ($rule in $script:RedactRule) { $redacted = $rule.Regex.Replace($redacted, $rule.Replacement) }
    if ($redacted.Length -gt 300) { $redacted = $redacted.Substring(0, 300) + '...' }
    $redacted
}

function New-ScanFinding {
    <#
    .SYNOPSIS
        Builds one scan-result finding.

    .DESCRIPTION
        severity is critical, high, medium, low or info (lowercase); category is one of the scan-result categories. The category
        advisory is reserved for ai-triage summaries and is always info. Only the optional members that are given are set.

    .EXAMPLE
        New-ScanFinding -Id 'f-001' -Severity high -Category malware -Title 'Malicious file detected' -ResourceRef 'restored/invoice.zip'
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Id,
        [Parameter(Mandatory)][ValidateSet('critical', 'high', 'medium', 'low', 'info', IgnoreCase = $false)][string]$Severity,
        [Parameter(Mandatory)][ValidateSet('malware', 'posture', 'threat-intel', 'classification', 'isolation', 'vulnerability', 'secret', 'anomaly', 'policy', 'ai-safety', 'advisory', IgnoreCase = $false)][string]$Category,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Title,
        [ValidateNotNullOrEmpty()][string]$ResourceRef,
        [ValidateNotNullOrEmpty()][string]$EvidenceRef,
        [ValidateNotNullOrEmpty()][string]$Remediation,
        [ValidateRange(0.0, 1.0)][double]$Confidence
    )

    # ValidateSet compares with the culture, so a value with an ignorable character can pass it: check again, ordinally.
    if (-not $script:Severities.Contains($Severity)) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'The finding severity is not one of critical, high, medium, low or info.') }
    if (-not $script:Categories.Contains($Category)) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'The finding category is not a scan-result category.') }
    if ([string]::Equals($Category, 'advisory', [System.StringComparison]::Ordinal) -and -not [string]::Equals($Severity, 'info', [System.StringComparison]::Ordinal)) {
        throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A finding of category advisory is always severity info.')
    }

    $finding = [ordered]@{ id = $Id; severity = $Severity; category = $Category; title = $Title }
    foreach ($name in @('ResourceRef', 'EvidenceRef', 'Remediation')) {
        if ($PSBoundParameters.ContainsKey($name)) { $finding[$name.Substring(0, 1).ToLowerInvariant() + $name.Substring(1)] = $PSBoundParameters[$name] }
    }
    if ($PSBoundParameters.ContainsKey('Confidence')) { $finding['confidence'] = $Confidence }
    [pscustomobject]$finding
}

function Get-DerivedEngineScore {
    <#
    .SYNOPSIS
        The module score derived from findings: the minimum of the severity table, 1.0 with none.

    .DESCRIPTION
        critical 0.0, high 0.25, medium 0.6, low 0.85, info 1.0. A finding with no severity, or one the table does not
        name, throws ScanResultInvalid: an unknown severity is never read as harmless. Give -Finding (the findings) or
        -Result (a scan-result object, whose findings are used).

    .EXAMPLE
        Get-DerivedEngineScore -Finding $result.findings
    #>
    [CmdletBinding(DefaultParameterSetName = 'Finding')]
    [OutputType([double])]
    param(
        [Parameter(ParameterSetName = 'Finding')][AllowNull()][AllowEmptyCollection()][object[]]$Finding = @(),
        [Parameter(Mandatory, ParameterSetName = 'Result')][object]$Result
    )

    $items = if ($PSCmdlet.ParameterSetName -eq 'Result') { @(Get-ScanMember -InputObject $Result -Name 'findings') } else { @($Finding) }
    $score = 1.0
    foreach ($item in $items) {
        if ($null -eq $item) { continue }
        $severity = Get-ScanMember -InputObject $item -Name 'severity'
        if ($severity -isnot [string] -or -not $script:Severities.Contains($severity)) {
            throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A finding has no severity or one the severity table does not name.')
        }
        $value = [double]$script:SeverityScore[$severity]
        if ($value -lt $score) { $score = $value }
    }
    $score
}

function Get-CoverageFactor {
    <#
    .SYNOPSIS
        The coverage factor of a module: complete 1, partial its fraction, skipped and unavailable 0.

    .DESCRIPTION
        not-applicable also gives 0, but such a module is outside the score, so a caller removes it before it weights.
        Give -Coverage (the coverage object of a scan result) or -Result (the whole result). An unknown state throws
        ScanResultInvalid, so a result is never read as covered by mistake.

    .EXAMPLE
        Get-CoverageFactor -Result $result
    #>
    [CmdletBinding(DefaultParameterSetName = 'Coverage')]
    [OutputType([double])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Coverage')][object]$Coverage,
        [Parameter(Mandatory, ParameterSetName = 'Result')][object]$Result
    )

    $coverageObject = if ($PSCmdlet.ParameterSetName -eq 'Result') { Get-ScanMember -InputObject $Result -Name 'coverage' } else { $Coverage }
    $state = Get-ScanMember -InputObject $coverageObject -Name 'state'
    if ($state -isnot [string] -or -not $script:States.Contains($state)) {
        throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'The coverage has no state or one that the scan-result contract does not name.')
    }
    switch ($state) {
        'complete' { return 1.0 }
        'partial' {
            $fraction = Get-ScanMember -InputObject $coverageObject -Name 'fraction'
            if ($null -eq $fraction -or $fraction -isnot [ValueType] -or $fraction -is [bool]) {
                throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A partial coverage has no numeric fraction.')
            }
            return [System.Math]::Min(1.0, [System.Math]::Max(0.0, [double]$fraction))
        }
        default { return 0.0 }
    }
}

function New-ScanEngineResult {
    <#
    .SYNOPSIS
        Builds one scan result that is valid by construction.

    .DESCRIPTION
        An engine knows neither its mode nor whether it is required: the profile decides, and the orchestrator stamps both
        on the result it keeps, so they default to advisory and false. The builder enforces the scan-result rules a schema
        cannot: a state other than complete needs a reason; complete and partial need a scope; complete needs
        inspected equal to total and a fraction of 1; a partial result with no fraction gets inspected over total;
        startedAt is not after completedAt. A violation throws ScanResultInvalid.

    .PARAMETER Scope
        A hashtable or object with unit, total, inspected, skipped, timedOut and failed.

    .EXAMPLE
        New-ScanEngineResult -EngineId 'defender-posture' -CoverageState complete -Scope @{ unit = 'resources'; total = 12; inspected = 12; skipped = 0; timedOut = 0; failed = 0 }
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])', Options = 'None')][string]$EngineId,
        [ValidateNotNullOrEmpty()][string]$EngineVersion = '1.0.0',
        [string[]]$Source = @(),
        [ValidateSet('gate', 'advisory', IgnoreCase = $false)][string]$Mode = 'advisory',
        [bool]$Required = $false,
        [datetime]$StartedAt = [datetime]::UtcNow,
        [datetime]$CompletedAt = [datetime]::UtcNow,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'skipped', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$CoverageState,
        [string]$Reason,
        [object]$Scope,
        [ValidateRange(0.0, 1.0)][double]$Fraction,
        [AllowNull()][AllowEmptyCollection()][object[]]$Finding = @(),
        [ValidateRange(0.0, 1.0)][double]$SecurityScore,
        [string]$ArtifactPath,
        [string[]]$QueryId = @(),
        [ValidateRange(0.0, [double]::MaxValue)][double]$EstimatedUsd,
        [ValidateRange(0.0, [double]::MaxValue)][double]$MeteredUnits,
        [string]$CostUnit
    )

    if (-not $script:States.Contains($CoverageState)) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'The coverage state is not one the scan-result contract names.') }
    if (-not $script:Modes.Contains($Mode)) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'The mode is not gate or advisory.') }
    if ($StartedAt.ToUniversalTime() -gt $CompletedAt.ToUniversalTime()) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'startedAt is after completedAt.') }

    $isComplete = [string]::Equals($CoverageState, 'complete', [System.StringComparison]::Ordinal)
    $isPartial = [string]::Equals($CoverageState, 'partial', [System.StringComparison]::Ordinal)
    if (-not $isComplete -and [string]::IsNullOrEmpty($Reason)) {
        throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message "A coverage state of '$CoverageState' needs a reason.")
    }

    $coverage = [ordered]@{ state = $CoverageState }
    if (-not [string]::IsNullOrEmpty($Reason)) { $coverage['reason'] = $Reason }
    $derivedFraction = 0.0
    if ($isComplete -or $isPartial) {
        if ($null -eq $Scope) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message "A coverage state of '$CoverageState' needs a scope.") }
        $scopeOut = [ordered]@{}
        foreach ($name in @('unit', 'total', 'inspected', 'skipped', 'timedOut', 'failed')) {
            $value = Get-ScanMember -InputObject $Scope -Name $name
            if ($null -eq $value) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message "The scope has no '$name'.") }
            if ([string]::Equals($name, 'unit', [System.StringComparison]::Ordinal)) {
                if ($value -isnot [string] -or $value.Length -eq 0) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'The scope unit must be a non-empty string.') }
                $scopeOut[$name] = $value
            }
            else {
                $number = 0L
                if (-not [long]::TryParse([string]$value, [ref]$number) -or $number -lt 0) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message "The scope '$name' must be a non-negative whole number.") }
                $scopeOut[$name] = $number
            }
        }
        $coverage['scope'] = [pscustomobject]$scopeOut
        if ($isComplete) {
            if ($scopeOut['inspected'] -ne $scopeOut['total']) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A complete result inspected everything: inspected must equal total.') }
            $derivedFraction = 1.0
        }
        elseif ($scopeOut['total'] -gt 0) {
            $derivedFraction = [System.Math]::Min(1.0, [double]$scopeOut['inspected'] / [double]$scopeOut['total'])
        }
    }
    $finalFraction = $derivedFraction
    if ($PSBoundParameters.ContainsKey('Fraction')) { $finalFraction = $Fraction }
    if ($isComplete -and $finalFraction -ne 1.0) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A complete result has a fraction of 1.') }
    $coverage['fraction'] = $finalFraction

    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Finding)) {
        if ($null -eq $item) { continue }
        $severity = Get-ScanMember -InputObject $item -Name 'severity'
        $category = Get-ScanMember -InputObject $item -Name 'category'
        foreach ($name in @('id', 'title')) {
            $text = Get-ScanMember -InputObject $item -Name $name
            if ($text -isnot [string] -or $text.Length -eq 0) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message "A finding has no '$name'.") }
        }
        if ($severity -isnot [string] -or -not $script:Severities.Contains($severity)) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A finding has no severity or one the severity table does not name.') }
        if ($category -isnot [string] -or -not $script:Categories.Contains($category)) { throw (New-ScanResultError -ErrorId 'ScanResultInvalid' -Message 'A finding has no category or one that the scan-result contract does not name.') }
        $findings.Add($item)
    }

    $result = [ordered]@{
        schemaVersion = '1.0'
        engine        = [pscustomobject][ordered]@{ id = $EngineId; version = $EngineVersion; sources = [string[]]@($Source) }
        mode          = $Mode
        required      = $Required
        startedAt     = Format-ScanTimestamp -Value $StartedAt
        completedAt   = Format-ScanTimestamp -Value $CompletedAt
        durationMs    = [long][System.Math]::Round(($CompletedAt.ToUniversalTime() - $StartedAt.ToUniversalTime()).TotalMilliseconds)
        coverage      = [pscustomobject]$coverage
        findings      = $findings.ToArray()
    }
    if ($PSBoundParameters.ContainsKey('SecurityScore')) { $result['scores'] = [pscustomobject]@{ securityScore = $SecurityScore } }
    if (-not [string]::IsNullOrEmpty($ArtifactPath) -or @($QueryId).Count -gt 0) {
        $evidence = [ordered]@{}
        if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $evidence['artifactPath'] = $ArtifactPath }
        if (@($QueryId).Count -gt 0) { $evidence['queryIds'] = [string[]]@($QueryId) }
        $result['evidence'] = [pscustomobject]$evidence
    }
    $cost = [ordered]@{}
    if ($PSBoundParameters.ContainsKey('EstimatedUsd')) { $cost['estimatedUsd'] = $EstimatedUsd }
    if ($PSBoundParameters.ContainsKey('MeteredUnits')) { $cost['meteredUnits'] = $MeteredUnits }
    if (-not [string]::IsNullOrEmpty($CostUnit)) { $cost['unit'] = $CostUnit }
    if ($cost.Count -gt 0) { $result['cost'] = [pscustomobject]$cost }
    [pscustomobject]$result
}

function ConvertTo-ScanEngineResultFromLegacy {
    <#
    .SYNOPSIS
        Adapts a v1 plug-in dispatcher result to a scan result, failing closed.

    .DESCRIPTION
        Never raises coverage above what the v1 result shows:
          - a missing result, a status other than success, counts that are missing or inconsistent, a result that
            processed and checked nothing, or a finding with no or an unknown severity gives unavailable(engine-error);
          - checksPassed below checksRun gives partial with the reason checks-failed and the scope unit checks;
          - anything else gives complete with the same scope fields.
        Finding severities are lowercased; the description becomes the title. The adapted result is mode gate and required
        by default, as the legacy stage fails on a high finding or a failed check.

    .PARAMETER LegacyResult
        What the dispatcher returned (stage, status, timestamp, durationMs, data{checksRun, checksPassed, itemsProcessed,
        itemsFailed, details, findings[]}).

    .EXAMPLE
        ConvertTo-ScanEngineResultFromLegacy -LegacyResult $scanResult -EngineId 'partner-scan'
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$LegacyResult,
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])', Options = 'None')][string]$EngineId = 'partner-scan',
        [ValidateSet('gate', 'advisory', IgnoreCase = $false)][string]$Mode = 'gate',
        [bool]$Required = $true,
        [ValidateSet('malware', 'posture', 'threat-intel', 'classification', 'isolation', 'vulnerability', 'secret', 'anomaly', 'policy', 'ai-safety', IgnoreCase = $false)][string]$Category = 'posture'
    )

    $now = [datetime]::UtcNow
    $completedAt = $now
    $startedAt = $now
    $stamp = Get-ScanMember -InputObject $LegacyResult -Name 'timestamp'
    $parsed = [datetimeoffset]::MinValue
    if ($stamp -is [datetime]) { $completedAt = $stamp.ToUniversalTime() }
    elseif ($stamp -is [string] -and [datetimeoffset]::TryParse($stamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { $completedAt = $parsed.UtcDateTime }
    $duration = ConvertTo-ScanDouble -Value (Get-ScanMember -InputObject $LegacyResult -Name 'durationMs')
    if ($null -ne $duration -and $duration -gt 0) {
        # A duration that reaches back before the year 1 is not a duration: the start stays at the end, as it does for any other value.
        try { $startedAt = $completedAt.AddMilliseconds(-$duration) } catch [System.ArgumentOutOfRangeException] { $startedAt = $completedAt }
    }
    else { $startedAt = $completedAt }

    $unavailable = {
        New-ScanEngineResult -EngineId $EngineId -EngineVersion 'v1' -Mode $Mode -Required $Required -StartedAt $startedAt -CompletedAt $completedAt -CoverageState unavailable -Reason 'engine-error'
    }

    if ($null -eq $LegacyResult) { return (& $unavailable) }
    $status = Get-ScanMember -InputObject $LegacyResult -Name 'status'
    if ($status -isnot [string] -or -not [string]::Equals($status, 'success', [System.StringComparison]::Ordinal)) { return (& $unavailable) }
    $data = Get-ScanMember -InputObject $LegacyResult -Name 'data'
    $counts = @{}
    foreach ($name in @('checksRun', 'checksPassed')) {
        $raw = Get-ScanMember -InputObject $data -Name $name
        $number = 0L
        if ($null -eq $raw -or $raw -is [bool] -or -not [long]::TryParse([string]$raw, [ref]$number) -or $number -lt 0) { return (& $unavailable) }
        $counts[$name] = $number
    }
    $itemsRaw = Get-ScanMember -InputObject $data -Name 'itemsProcessed'
    $items = 0L
    if ($null -ne $itemsRaw -and -not [long]::TryParse([string]$itemsRaw, [ref]$items)) { return (& $unavailable) }
    if ($counts['checksPassed'] -gt $counts['checksRun']) { return (& $unavailable) }
    if ($counts['checksRun'] -le 0 -and $items -le 0) { return (& $unavailable) }

    $findings = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($item in @(Get-ScanMember -InputObject $data -Name 'findings')) {
        if ($null -eq $item) { continue }
        $index++
        $severity = Get-ScanMember -InputObject $item -Name 'severity'
        if ($severity -isnot [string] -or $severity.Length -eq 0) { return (& $unavailable) }
        $severity = $severity.ToLowerInvariant()
        if (-not $script:Severities.Contains($severity)) { return (& $unavailable) }
        $findingId = Get-ScanMember -InputObject $item -Name 'id'
        if ($findingId -isnot [string] -or $findingId.Length -eq 0) { $findingId = "f-$index" }
        $title = Get-ScanMember -InputObject $item -Name 'description'
        if ($title -isnot [string] -or $title.Length -eq 0) { $title = $findingId }
        $arguments = @{ Id = $findingId; Severity = $severity; Category = $Category; Title = $title }
        $remediation = Get-ScanMember -InputObject $item -Name 'remediation'
        if ($remediation -is [string] -and $remediation.Length -gt 0) { $arguments['Remediation'] = $remediation }
        $findings.Add((New-ScanFinding @arguments))
    }

    $run = $counts['checksRun']
    $passed = $counts['checksPassed']
    $scope = @{ unit = 'checks'; total = $run; inspected = $passed; skipped = 0; timedOut = 0; failed = ($run - $passed) }
    if ($passed -lt $run) {
        return (New-ScanEngineResult -EngineId $EngineId -EngineVersion 'v1' -Mode $Mode -Required $Required -StartedAt $startedAt -CompletedAt $completedAt -CoverageState partial -Reason 'checks-failed' -Scope $scope -Finding $findings.ToArray())
    }
    New-ScanEngineResult -EngineId $EngineId -EngineVersion 'v1' -Mode $Mode -Required $Required -StartedAt $startedAt -CompletedAt $completedAt -CoverageState complete -Scope $scope -Finding $findings.ToArray()
}

function New-ScanAzError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][System.Exception]$Exception,
        [Parameter(Mandatory)][string]$Id
    )

    [System.Management.Automation.ErrorRecord]::new($Exception, $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Get-ScanAzErrorDetail {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text)

    $firstError = @($Text -split '\r?\n' | Where-Object { $_ -match '^\s*ERROR:' } | Select-Object -First 1)
    $body = if ($firstError.Count -gt 0) { [regex]::Replace($firstError[0], '^\s*ERROR:\s*', '') } else { '' }
    $status = $null
    $leading = [regex]::Match($body, '\A([0-9]{3})\b')
    if ($leading.Success) {
        $status = [int]$leading.Groups[1].Value
    }
    else {
        foreach ($phrase in $script:HttpPhrases.Keys) {
            if ([regex]::IsMatch($body, '\A' + [regex]::Escape($phrase) + '(?=[\s(]|\z)', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $status = $script:HttpPhrases[$phrase] }
        }
    }
    $codes = @([regex]::Matches($Text, '"code"\s*:\s*"([A-Za-z0-9_.\-]+)"') | ForEach-Object { $_.Groups[1].Value })
    [pscustomobject]@{
        StatusCode       = $status
        ServiceErrorCode = if ($codes.Count -gt 0) { $codes[0] } else { $null }
        InnerErrorCodes  = [string[]]@(if ($codes.Count -gt 1) { $codes[1..($codes.Count - 1)] })
    }
}

function Write-ScanAzTempFile {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Value)

    $file = New-TemporaryFile
    [System.IO.File]::WriteAllText($file.FullName, (ConvertTo-ScanJson -InputObject $Value -Depth 20 -Compress), [System.Text.UTF8Encoding]::new($false))
    $file.FullName
}

function Test-ScanAzOffline {
    # Whether the process is offline for Azure: between Enter-AzureOffline and Exit-AzureOffline of AzureOffline.psm1. An environment variable, so that every copy of this module and every child process sees it.
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    [System.Environment]::GetEnvironmentVariable($script:OfflineVariable) -ceq '1'
}

function Test-ScanAzPlanContext {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Context)

    [string]::Equals([string](Get-ScanMember -InputObject $Context -Name 'PreflightMode'), 'plan', [System.StringComparison]::Ordinal)
}

function New-PlanPreflightContext {
    <#
    .SYNOPSIS
        Makes the shallow context copy for one module preflight and labels the copy as a plan.

    .DESCRIPTION
        DeadlineUtc and PriorResults are copied only when their parameters are given. The caller-owned context is not
        changed, and nested members remain the same objects. A real-run context needs no marker.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][object]$DeadlineUtc,
        [AllowEmptyCollection()][object[]]$PriorResults = @()
    )

    $copy = $Context.PSObject.Copy()
    Add-Member -InputObject $copy -NotePropertyName 'PreflightMode' -NotePropertyValue 'plan' -Force
    if ($PSBoundParameters.ContainsKey('DeadlineUtc')) {
        Add-Member -InputObject $copy -NotePropertyName 'DeadlineUtc' -NotePropertyValue $DeadlineUtc -Force
    }
    if ($PSBoundParameters.ContainsKey('PriorResults')) {
        Add-Member -InputObject $copy -NotePropertyName 'PriorResults' -NotePropertyValue ([object[]]$PriorResults) -Force
    }
    $copy
}

function Test-ScanAzPlanRead {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri
    )

    if ([string]::Equals($Method, 'GET', [System.StringComparison]::Ordinal)) { return $true }
    if (-not [string]::Equals($Method, 'POST', [System.StringComparison]::Ordinal)) { return $false }
    $path = ($Uri -split '\?', 2)[0]
    foreach ($pattern in $script:PlanReadPostUriPattern) {
        if ([regex]::IsMatch($path, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return $true }
    }
    $false
}

function New-ScanAzRestFailure {
    # The one ScanAzRestFailed of the door, with the one fixed-template message: the az call failed, or az was never started because the process is offline.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][pscustomobject]$Detail
    )

    $status = if ($null -ne $Detail.StatusCode) { [string]$Detail.StatusCode } else { 'unknown' }
    $service = if ($Detail.ServiceErrorCode) { $Detail.ServiceErrorCode } else { 'none' }
    $message = 'az rest {0} failed: exit code {1}, status {2}, service code {3}.' -f $Method, $ExitCode, $status, $service
    New-ScanAzError -Exception ([ScanAzRestFailed]::new($ExitCode, $Detail.StatusCode, $Detail.ServiceErrorCode, $Detail.InnerErrorCodes, $message)) -Id 'ScanAzRestFailed'
}

function Invoke-ScanAzRest {
    <#
    .SYNOPSIS
        The one Azure door of a scan module: a thin wrapper over az rest.

    .DESCRIPTION
        See the module help for the contract. The call is az rest --method <verb> --url <uri> plus --resource when
        -Resource is given, --body, --headers and --uri-parameters as @file, and --only-show-errors -o json.

        What the wrapper enforces: the deadline, exactly one of the five verbs, none of & % ^ | < > ( ) " or a line break in -Uri
        and -Resource, no line break in a header and a body that is not a string. While the process is offline (Enter-AzureOffline of
        AzureOffline.psm1, which a plan script calls when its subscription is a placeholder), the wrapper does these checks and then throws
        ScanAzRestFailed with exit code 1 and no status, as a CLI that is not signed in does, and starts nothing. Because & is refused, -Uri holds one query
        parameter at most, but nothing checks that it is api-version (?$filter=x passes); other query parameters go in -UriParameter.
        A plan preflight is the caller that sets Context.PreflightMode to plan. For that caller, GET and the three known read-query
        POST shapes are allowed: the Azure Resource Graph resources endpoint, a Log Analytics workspace /query endpoint and a
        findRestorableTimeRanges action. Every other verb and path is refused before a body file is made or az starts. The real
        orchestrator leaves PreflightMode absent, so its preflights and run bodies keep the full five-verb grammar.

        What it does not enforce outside a plan context: the host and the path of -Uri, and the verb beyond the list, so PUT, PATCH
        and DELETE are allowed and so is any host that az rest accepts. That a scan module never changes restored data and that it
        reaches only the hosts its descriptor declares in egress are design rules, and the run side does not check
        them yet. -WhatIf is not looked at either: the cmdlets that the wrapper calls inherit it, so under -WhatIf a call with
        -Body, -Headers or -UriParameter fails, because New-TemporaryFile then makes no file. The core-security group, which builds the first modules
        that call Azure, revisits all of this.

    .PARAMETER Context
        The ScanContext. DeadlineUtc, when it has one, stops the call before az is started.

    .PARAMETER Uri
        An Azure resource id or URL. It must not hold & % ^ | < > ( ) " or a line break, the characters that the Windows az.cmd shim
        damages. A plan context also checks the path to the allow-list of read operations; other contexts do no path check.
        Because & is refused, a URI holds one query parameter at most, and it is not checked to be ?api-version=<value>. Other query
        parameters go in -UriParameter.

    .PARAMETER Body
        An object that is sent as JSON. A string is refused.

    .PARAMETER UriParameter
        Query parameters other than api-version, sent as a JSON file.

    .PARAMETER Headers
        Request headers such as If-Match, sent as a JSON file and never logged.

    .PARAMETER Resource
        The audience of the token when it is not the Azure Resource Manager endpoint, for example for Log Analytics.

    .EXAMPLE
        Invoke-ScanAzRest -Context $context -Uri "/subscriptions/$sub/resourceGroups/$rg?api-version=2021-04-01"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Uri,
        [ValidateSet('GET', 'PUT', 'POST', 'PATCH', 'DELETE', IgnoreCase = $false)][string]$Method = 'GET',
        [object]$Body,
        [hashtable]$UriParameter,
        [hashtable]$Headers,
        [string]$Resource
    )

    $deadline = Get-ScanMember -InputObject $Context -Name 'DeadlineUtc'
    if ($null -ne $deadline -and [datetime]::UtcNow -ge ([datetime]$deadline).ToUniversalTime()) {
        throw (New-ScanAzError -Exception ([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.')) -Id 'ScanDeadlineExceeded')
    }

    # The az.cmd shim damages these characters. The message names the parameter, never the value.
    $unsafe = '[&%^|<>()"\r\n]'
    $refused = [System.Collections.Generic.List[string]]::new()
    # ValidateSet compares with the culture, so a verb with an ignorable character can pass it: check again, ordinally.
    if (-not $script:Methods.Contains($Method)) { $refused.Add('-Method') }
    if ([regex]::IsMatch($Uri, $unsafe)) { $refused.Add('-Uri') }
    if ($PSBoundParameters.ContainsKey('Resource') -and [regex]::IsMatch($Resource, $unsafe)) { $refused.Add('-Resource') }
    if ($PSBoundParameters.ContainsKey('Body') -and $Body -is [string]) { $refused.Add('-Body') }
    if ($PSBoundParameters.ContainsKey('Headers')) {
        foreach ($name in $Headers.Keys) {
            if ([regex]::IsMatch([string]$name + [string]$Headers[$name], '[\r\n]')) { $refused.Add('-Headers') }
        }
    }
    if ($refused.Count -gt 0) {
        throw (New-ScanAzError -Exception ([ScanAzRestRefused]::new("The parameter $($refused[0]) cannot be passed to az safely.")) -Id 'ScanAzRestRefused')
    }

    if ((Test-ScanAzPlanContext -Context $Context) -and -not (Test-ScanAzPlanRead -Method $Method -Uri $Uri)) {
        throw (New-ScanAzError -Exception ([ScanAzRestRefused]::new("A plan preflight cannot send a non-read request with -Method $Method.")) -Id 'ScanAzRestRefused')
    }

    # An offline process (a plan made with a placeholder subscription, see AzureOffline.psm1) gets the error that a CLI which is not signed in gives, and az is not started.
    if (Test-ScanAzOffline) {
        throw (New-ScanAzRestFailure -Method $Method -ExitCode 1 -Detail ([pscustomobject]@{ StatusCode = $null; ServiceErrorCode = $null; InnerErrorCodes = [string[]]@() }))
    }

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.AddRange([string[]]@('rest', '--method', $Method.ToLowerInvariant(), '--url', $Uri))
    if ($PSBoundParameters.ContainsKey('Resource') -and $Resource.Length -gt 0) { $arguments.AddRange([string[]]@('--resource', $Resource)) }
    $files = [System.Collections.Generic.List[string]]::new()
    try {
        if ($PSBoundParameters.ContainsKey('Body')) {
            $file = Write-ScanAzTempFile -Value $Body
            $files.Add($file)
            $arguments.AddRange([string[]]@('--body', "@$file"))
        }
        if ($PSBoundParameters.ContainsKey('Headers') -and $Headers.Count -gt 0) {
            $file = Write-ScanAzTempFile -Value $Headers
            $files.Add($file)
            $arguments.AddRange([string[]]@('--headers', "@$file"))
        }
        if ($PSBoundParameters.ContainsKey('UriParameter') -and $UriParameter.Count -gt 0) {
            $file = Write-ScanAzTempFile -Value $UriParameter
            $files.Add($file)
            $arguments.AddRange([string[]]@('--uri-parameters', "@$file"))
        }
        $PSNativeCommandUseErrorActionPreference = $false
        $output = @(& az @arguments --only-show-errors -o json 2>&1)
        $exitVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
        $exit = if ($null -ne $exitVariable -and $null -ne $exitVariable.Value) { [int]$exitVariable.Value } else { 0 }
        if ($exit -ne 0) {
            $detail = Get-ScanAzErrorDetail -Text (($output | ForEach-Object { "$_" }) -join "`n")
            throw (New-ScanAzRestFailure -Method $Method -ExitCode $exit -Detail $detail)
        }
        $json = (@($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n").Trim()
        if ($json.Length -eq 0) { return $null }
        try {
            ConvertFrom-Json -InputObject $json
        }
        catch {
            throw (New-ScanAzError -Exception ([ScanAzRestFailed]::new(0, $null, $null, [string[]]@(), 'az rest returned output that is not JSON.')) -Id 'ScanAzRestFailed')
        }
    }
    finally {
        foreach ($file in $files) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ScanDeadline {
    <#
    .SYNOPSIS
        The deadline of one scan module: its start plus options.timeoutMinutes, or plus 15 minutes.

    .DESCRIPTION
        options.timeoutMinutes counts when it has a number type (byte, short, int, long, their unsigned forms, single, double, decimal or big integer),
        is finite and is above zero. Text, a boolean, a character, a date, a time span, null, zero, a negative number, NaN and an infinity
        leave the 15 minutes: ConvertFrom-Json turns a text that looks like a date into a date, and an entry that was built by hand can
        hold anything, so a value that cannot be read as minutes must never stop a run. A number too large for a date gives the latest
        date there is, which is no deadline in practice. The result has the kind of -Start. The orchestrator and Get-ScanPlan.ps1 both
        call this function, so that the deadline a plan shows is the one a run uses. The options are not changed.

    .PARAMETER Start
        The moment the module starts.

    .PARAMETER Option
        The options of the entry. Anything that is not a dictionary, and a dictionary with no timeoutMinutes key, leave the 15 minutes.

    .EXAMPLE
        $deadline = Get-ScanDeadline -Start ([datetime]::UtcNow) -Option $entry.options
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param(
        [Parameter(Mandatory)][datetime]$Start,
        [AllowNull()][object]$Option
    )

    $minutes = $script:DefaultTimeoutMinutes
    if ($Option -is [System.Collections.IDictionary] -and $Option.Contains('timeoutMinutes')) {
        $configured = ConvertTo-ScanDouble -Value $Option['timeoutMinutes']
        if ($null -ne $configured -and $configured -gt 0) { $minutes = $configured }
    }
    try { $Start.AddMinutes($minutes) }
    catch [System.ArgumentOutOfRangeException] { [datetime]::SpecifyKind([datetime]::MaxValue, $Start.Kind) }
}

function Get-ScanCleanupContext {
    <#
    .SYNOPSIS
        A copy of a context with a fresh deadline, for a cleanup that must run after the module deadline.

    .DESCRIPTION
        Keeps every other member and sets DeadlineUtc to now (UTC) plus the budget; the original is unchanged. A cleanup
        calls Invoke-ScanAzRest with this copy and proves a delete by a read that raises ScanAzRestFailed with status 404.
        There is no other way to run past a deadline: the wrapper has no switch that skips it.

    .PARAMETER BudgetSeconds
        1 to 3600, default 600.

    .EXAMPLE
        $cleanup = Get-ScanCleanupContext -Context $context -BudgetSeconds 300
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [ValidateRange(1, 3600)][int]$BudgetSeconds = 600
    )

    $copy = $Context.PSObject.Copy()
    Add-Member -InputObject $copy -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddSeconds($BudgetSeconds)) -Force
    $copy
}

Export-ModuleMember -Function New-ScanFinding, New-ScanEngineResult, Get-DerivedEngineScore, Get-CoverageFactor, ConvertTo-ScanEngineResultFromLegacy, Invoke-ScanAzRest, New-PlanPreflightContext, Get-ScanCleanupContext, Get-ScanDeadline, ConvertTo-ScanRedactedMessage, ConvertTo-ScanDouble
