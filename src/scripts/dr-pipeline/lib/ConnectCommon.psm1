#Requires -Version 7.4

<#
.SYNOPSIS
    The shared Forge Connect module: API-version constants, typed errors and safety checks.

.DESCRIPTION
    Nine exported functions:

      Get-ConnectApiVersion           one named constant per service; ConnectConfigError for any other word
      New-ConnectCheck                a check row { id, state, reason }; the state is never defaulted
      Assert-NotProtectedResource     ProtectedResourceWriteError for a write toward a protected id or a child of it; only a GET passes
      Get-ConnectProtectedResourceId  the source resource group and source vault ids derived from the stage context and SourceVaultId
      ConvertTo-ConnectBoundedText    redacts secrets, strips query strings and control characters, then cuts to a limit
      Test-ConnectSecretFree          { clean, findings[{ path, kind }] } for any value; it never echoes a value
      Get-ConnectErrorRecord          the typed-error builder (an ErrorRecord whose FullyQualifiedErrorId is the name)
      Get-ConnectKeyVaultUri          the data-plane address of a secret of a named vault, the names validated
      Initialize-ConnectPrivateDirectory  a new directory under the temp folder that only the current user can read

    A typed error is a terminating ErrorRecord whose FullyQualifiedErrorId is its name, thrown with throw. No message
    holds an id, a host name, a path or a secret. The module writes to no stream, deletes nothing and performs no Azure request. The secret rules live in one table that both the checker
    and the redactor read, so text that ConvertTo-ConnectBoundedText returns is clean for Test-ConnectSecretFree.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Ordinal = [System.StringComparison]::Ordinal
$script:OrdinalIgnoreCase = [System.StringComparison]::OrdinalIgnoreCase
$script:CaseSensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:CaseInsensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

# One named constant per service. Stable documented versions are kept together here so callers do not choose their own version.
$script:ApiVersion = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
# Microsoft.HybridCompute (machines, extensions and gateways).
$script:ApiVersion['hybridcompute'] = '2026-07-15'
# Microsoft.RecoveryServices/vaults.
$script:ApiVersion['recoveryservices'] = '2026-07-01'
# Microsoft.RecoveryServices backup management surface.
$script:ApiVersion['recoveryservicesbackup'] = '2026-10-01'
# Microsoft.Storage.
$script:ApiVersion['storage'] = '2026-04-01'
# Microsoft.StorageMover.
$script:ApiVersion['storagemover'] = '2024-07-01'
# Microsoft.StorageSync.
$script:ApiVersion['storagesync'] = '2022-09-01'
# Microsoft.KeyVault (the control plane): the only version that Learn lists for Vaults - Get; the specification repository has newer stable folders, and the rule follows Learn.
$script:ApiVersion['keyvault'] = '2024-11-01'
# Microsoft.Authorization (role assignments): the version the repository's code uses; the only one that Learn lists.
$script:ApiVersion['authorization'] = '2022-04-01'
# Microsoft.Security/pricings (Defender plans): the version the repository's templates use; the only one that Learn lists.
$script:ApiVersion['defenderpricing'] = '2024-01-01'
# Microsoft.AzureStackHCI (Azure Local): listed on Learn, the newest stable there.
$script:ApiVersion['azurelocal'] = '2024-04-01'
# Microsoft.Resources provider registrations.
$script:ApiVersion['resources'] = '2025-04-01'
# Microsoft.Compute (a virtual machine read and the Run Command action of an Azure VM restore host).
$script:ApiVersion['compute'] = '2026-04-01'
# The Key Vault data plane (the secret versions list and the secret itself).
$script:ApiVersion['keyvaultdata'] = '2025-07-01'
$script:KeyVaultDnsSuffix = 'vault.azure.net'

$script:CheckState = [System.Collections.Generic.HashSet[string]]::new([string[]]@('pass', 'fail', 'unavailable', 'not-applicable'), [System.StringComparer]::Ordinal)
$script:CheckIdPattern = [regex]::new('^[A-Za-z0-9][A-Za-z0-9._:-]{0,99}\z', $script:CaseSensitive)
$script:GuidPattern = [regex]::new('^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', $script:CaseSensitive)
$script:GroupNamePattern = [regex]::new('^[A-Za-z0-9._-]{1,90}\z', $script:CaseSensitive)
$script:VaultNamePattern = [regex]::new('^[A-Za-z][A-Za-z0-9-]{1,49}\z', $script:CaseSensitive)
$script:DotsOnlyPattern = [regex]::new('^\.+\z', $script:CaseSensitive)
$script:SchemeHostPattern = [regex]::new('^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*', $script:CaseSensitive)
$script:QueryOrFragment = [char[]]@('?', '#')

# What may be cut or removed from a text: control, format and line or paragraph separator characters. The compact form keeps tab, carriage return and line feed.
$script:InvisibleAllPattern = [regex]::new('[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', $script:CaseSensitive)
$script:InvisibleCompactPattern = [regex]::new('[\p{Cc}\p{Cf}\p{Zl}\p{Zp}-[\t\r\n]]', $script:CaseSensitive)
$script:QueryStringPattern = [regex]::new('\?[A-Za-z$][A-Za-z0-9_.$%-]*=[^\s"''<>#]*', $script:CaseSensitive)
$script:SafeKeyPattern = [regex]::new('^[A-Za-z0-9_-]{1,64}\z', $script:CaseSensitive)
$script:NonAlphanumericPattern = [regex]::new('[^a-z0-9]', $script:CaseSensitive)
$script:BlobPattern = [regex]::new('[A-Za-z0-9+/]{200,}={0,2}', $script:CaseSensitive)

$script:RedactedText = '[redacted]'
$script:MaxWalkDepth = 32
$script:XmlRunMinLength = 200
$script:ShortestSecretLength = 12

# A value that an earlier redaction left ([redacted], or the start of it that a cut left behind) is not redacted again, so the text stays stable.
$script:RedactedValueClass = '[^\s"'',;&}\]]'
$redactedNested = ''
for ($position = $script:RedactedText.Length - 1; $position -ge 1; $position--) {
    $redactedNested = '(?:' + [regex]::Escape([string]$script:RedactedText[$position]) + $redactedNested + ')?'
}
$script:RedactedGuard = '(?!' + [regex]::Escape([string]$script:RedactedText[0]) + $redactedNested + '(?!' + $script:RedactedValueClass + '))'

# Names that carry a secret, written as patterns; [_-]? allows a separator between two words. A property named like one of them, with a value, is a finding.
$script:SecretNameWord = @(
    'password', 'passwd', 'pwd', 'passphrase', 'secret', 'token',
    'client[_-]?secret', 'registration[_-]?token', 'access[_-]?token', 'refresh[_-]?token', 'id[_-]?token', 'bearer[_-]?token',
    'api[_-]?key', 'account[_-]?key', 'shared[_-]?access[_-]?key', 'primary[_-]?key', 'secondary[_-]?key', 'sas[_-]?token',
    'connection[_-]?string', 'security[_-]?pin', 'private[_-]?key'
)
$script:SecretName = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($secretWord in $script:SecretNameWord) { [void]$script:SecretName.Add($secretWord.Replace('[_-]?', '')) }
$script:SecretNameAssignment = '(?<![A-Za-z0-9])(?<name>' + ($script:SecretNameWord -join '|') + ')(?<sep>["'']?[ \t]*[:=][ \t]*["'']?)(?<value>' + $script:RedactedGuard + $script:RedactedValueClass + '+)'

# One table for both directions. Detect: Test-ConnectSecretFree reports the kind. Every rule redacts in ConvertTo-ConnectBoundedText, in this order.
# MinLength: a match shorter than this is left alone (an XML run is a credential blob only from 200 characters).
$script:SecretRule = @(
    [pscustomobject]@{ Kind = 'private-key'; Detect = $true; MinLength = 0; Replacement = $script:RedactedText
        Regex = [regex]::new('-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?:[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----|[\s\S]*)', $script:CaseSensitive)
    }
    [pscustomobject]@{ Kind = 'credential-blob'; Detect = $true; MinLength = 0; Replacement = $script:RedactedText
        Regex = [regex]::new('<(?:RSAKeyVaultCredentials|ManagementCertificate)\b[\s\S]*', $script:CaseSensitive)
    }
    [pscustomobject]@{ Kind = 'credential-blob'; Detect = $true; MinLength = $script:XmlRunMinLength; Replacement = $script:RedactedText
        Regex = [regex]::new('<[A-Za-z?!/][^<>]*>(?:[^<>]*<[^<>]+>)*[^<>]*', $script:CaseSensitive)
    }
    [pscustomobject]@{ Kind = 'jwt'; Detect = $true; MinLength = 0; Replacement = $script:RedactedText
        Regex = [regex]::new('eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*', $script:CaseSensitive)
    }
    [pscustomobject]@{ Kind = 'sas'; Detect = $true; MinLength = 0; Replacement = '${1}[redacted]'
        Regex = [regex]::new('(?<![A-Za-z0-9])(sig=)[A-Za-z0-9%+/_-]{20,}', $script:CaseInsensitive)
    }
    [pscustomobject]@{ Kind = 'account-key'; Detect = $true; MinLength = 0; Replacement = '${1}[redacted]'
        Regex = [regex]::new('(AccountKey=)' + $script:RedactedGuard + '[^;\s]+', $script:CaseInsensitive)
    }
    [pscustomobject]@{ Kind = 'secret-property'; Detect = $false; MinLength = 0; Replacement = '${name}${sep}[redacted]'
        Regex = [regex]::new($script:SecretNameAssignment, $script:CaseInsensitive)
    }
    [pscustomobject]@{ Kind = 'credential-blob'; Detect = $true; MinLength = 0; Replacement = $script:RedactedText
        Regex = $script:BlobPattern
    }
)

function Get-ConnectErrorRecord {
    <#
    .SYNOPSIS
        A terminating ErrorRecord whose FullyQualifiedErrorId is the given typed-error name. The message is fixed text.
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Get-ConnectApiVersion {
    <#
    .SYNOPSIS
        The API version that this group uses for one service.

    .DESCRIPTION
        The service word is compared ordinally and is never trimmed or folded: an unknown word, another letter case, a trailing space,
        an invisible character or an empty value raises ConnectConfigError. The message does not name the word.

    .PARAMETER Service
        One of hybridcompute, recoveryservices, recoveryservicesbackup, storage, storagemover, storagesync, keyvault, authorization,
        defenderpricing, azurelocal, resources, compute, keyvaultdata.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Service)

    $version = $null
    if (-not [string]::IsNullOrEmpty($Service) -and $script:ApiVersion.TryGetValue($Service, [ref]$version)) { return $version }
    throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'No API version is held for the requested service.')
}

function Get-ConnectKeyVaultUri {
    <#
    .SYNOPSIS
        The data-plane address of a secret of a named vault. The vault name was validated by the plan; this checks it once more and never builds a path from anything else.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName,
        [string]$Suffix = ''
    )

    if ($VaultName -cnotmatch '^[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9]\z' -or $SecretName -cnotmatch '^[A-Za-z0-9-]{1,127}\z') {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A Key Vault name or a secret name is not valid.')
    }
    'https://{0}.{1}/secrets/{2}{3}?api-version={4}' -f $VaultName, $script:KeyVaultDnsSuffix, $SecretName, $Suffix, (Get-ConnectApiVersion -Service keyvaultdata)
}

function Initialize-ConnectPrivateDirectory {
    <#
    .SYNOPSIS
        Creates a new directory under the user temp folder that only the current user can read: an ACL with the one rule of the user (inheritance cut) on Windows,
        mode 700 elsewhere. The path is a name that nobody can guess.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('forge-connect-' + [guid]::NewGuid().ToString('N'))
    if ($IsWindows) {
        $null = [System.IO.Directory]::CreateDirectory($path)
        $directory = [System.IO.DirectoryInfo]::new($path)
        $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl($directory)
        $acl.SetAccessRuleProtection($true, $false)
        $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($user, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
        [System.IO.FileSystemAclExtensions]::SetAccessControl($directory, $acl)
    }
    else {
        $null = [System.IO.Directory]::CreateDirectory($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    }
    $path
}

function New-ConnectCheck {
    <#
    .SYNOPSIS
        One check row { id, state, reason }. The state must be named: there is no default, and a missing or unknown state is ConnectConfigError.

    .PARAMETER Id
        1 to 100 characters: a letter or digit first, then letters, digits, dots, colons and hyphens.

    .PARAMETER State
        pass, fail, unavailable or not-applicable, compared ordinally.

    .PARAMETER Reason
        Free text; it goes through ConvertTo-ConnectBoundedText with 200 characters.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Id,
        [AllowNull()][AllowEmptyString()][string]$State,
        [AllowNull()][AllowEmptyString()][string]$Reason
    )

    if (-not $script:CheckIdPattern.IsMatch([string]$Id)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A check needs an id of 1 to 100 letters, digits, dots, colons or hyphens.')
    }
    if (-not $script:CheckState.Contains([string]$State)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A check needs an explicit state: pass, fail, unavailable or not-applicable.')
    }
    [pscustomobject][ordered]@{ id = $Id; state = $State; reason = (ConvertTo-ConnectBoundedText -Text $Reason -MaxChars 200) }
}

function Get-ConnectResourceSegment {
    <#
    .SYNOPSIS
        The path segments of a resource id or URL: scheme and host, query and fragment removed, one percent-decoding, empty segments dropped.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $text = $script:SchemeHostPattern.Replace([string]$ResourceId, '')
    $cut = $text.IndexOfAny($script:QueryOrFragment)
    if ($cut -ge 0) { $text = $text.Substring(0, $cut) }
    $segments = [System.Collections.Generic.List[string]]::new()
    foreach ($part in [System.Uri]::UnescapeDataString($text).Split('/')) {
        if ($part.Length -gt 0) { $segments.Add($part) }
    }
    , $segments.ToArray()
}

function Test-ConnectSegmentPrefix {
    <#
    .SYNOPSIS
        Whether the segments equal the prefix or lie below it, segment by segment and without regard to letter case.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string[]]$Segment,
        [Parameter(Mandatory)][string[]]$Prefix
    )

    if ($Segment.Count -lt $Prefix.Count) { return $false }
    for ($index = 0; $index -lt $Prefix.Count; $index++) {
        if (-not [string]::Equals($Segment[$index], $Prefix[$index], $script:OrdinalIgnoreCase)) { return $false }
    }
    $true
}

function Assert-NotProtectedResource {
    <#
    .SYNOPSIS
        Raises ProtectedResourceWriteError for a write toward a protected resource id or any path below it.

    .DESCRIPTION
        Only exactly GET passes, so a call that names no method, or another spelling or verb, is a write. A match is the same id or a
        child at a segment boundary, in any letter case, behind a full URL, a query, a fragment and a trailing or doubled slash. A write
        whose path holds a dot segment, or none at all, or a backslash, a percent sign or a character that is not printable ASCII (a
        zero-width space, a soft hyphen, a letter with an accent) cannot be shown to miss the protected resources and is refused: ARM and az
        read such an id another way than the segment split of this function does, whether it is encoded once, twice or not at all. A blank
        entry of the protected list protects nothing. The message names no id.

    .PARAMETER ResourceId
        The id or URL that the call addresses.

    .PARAMETER ProtectedId
        The protected ids, normally the source resource group and source vault.

    .PARAMETER Method
        The HTTP method of the call; the default is PUT.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$ResourceId,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$ProtectedId,
        [string]$Method = 'PUT'
    )

    if ([string]::Equals($Method, 'GET', $script:Ordinal)) { return }
    if ([regex]::IsMatch($ResourceId, '[\\%\x00-\x1F\x7F-\uFFFF]')) {
        throw (Get-ConnectErrorRecord -Id 'ProtectedResourceWriteError' -Message 'The resource id cannot be shown to miss the protected resources, so the write was refused.')
    }
    $segment = Get-ConnectResourceSegment -ResourceId $ResourceId
    if ($segment.Count -eq 0 -or $segment -contains '.' -or $segment -contains '..') {
        throw (Get-ConnectErrorRecord -Id 'ProtectedResourceWriteError' -Message 'The resource id cannot be shown to miss the protected resources, so the write was refused.')
    }
    foreach ($protected in $ProtectedId) {
        $prefix = Get-ConnectResourceSegment -ResourceId $protected
        if ($prefix.Count -gt 0 -and (Test-ConnectSegmentPrefix -Segment $segment -Prefix $prefix)) {
            throw (Get-ConnectErrorRecord -Id 'ProtectedResourceWriteError' -Message 'The write is toward a protected resource and was refused.')
        }
    }
}

function Get-ConnectProtectedResourceId {
    <#
    .SYNOPSIS
        The source resource group and Recovery Services vault ids that a restore must never write to.

    .DESCRIPTION
        Validates the subscription and source resource group from Context and an explicit Recovery Services SourceVaultId in that
        subscription and group. It performs no Azure read and returns { ResourceId = [string[]] (group, vault), Reason = '' }.
        A missing, malformed or mismatched value raises ConnectConfigError.

    .PARAMETER Context
        The stage context that supplies SubscriptionId and SourceCellRg.

    .PARAMETER SourceVaultId
        The Recovery Services vault resource id under the exact subscription and source resource group.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$SourceVaultId
    )

    $subscriptionProperty = $Context.PSObject.Properties['SubscriptionId']
    $groupProperty = $Context.PSObject.Properties['SourceCellRg']
    $subscription = if ($null -ne $subscriptionProperty -and $subscriptionProperty.Value -is [string]) { $subscriptionProperty.Value } else { '' }
    $group = if ($null -ne $groupProperty -and $groupProperty.Value -is [string]) { $groupProperty.Value } else { '' }
    $allZero = '00000000-0000-0000-0000-000000000000'
    if (-not $script:GuidPattern.IsMatch($subscription) -or [string]::Equals($subscription, $allZero, $script:Ordinal)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The source subscription id is not a usable GUID.')
    }
    if (-not $script:GroupNamePattern.IsMatch($group) -or $script:DotsOnlyPattern.IsMatch($group)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The source resource group name is not valid.')
    }

    $groupId = "/subscriptions/$subscription/resourceGroups/$group"
    $sourcePattern = [regex]::new('\A/subscriptions/(?<subscription>[0-9A-Fa-f-]{36})/resourceGroups/(?<group>[^/]+)/providers/Microsoft\.RecoveryServices/vaults/(?<vault>[^/]+)\z', $script:CaseInsensitive)
    $match = $sourcePattern.Match([string]$SourceVaultId)
    if (-not $match.Success -or
        -not $script:GuidPattern.IsMatch($match.Groups['subscription'].Value) -or
        -not $script:GroupNamePattern.IsMatch($match.Groups['group'].Value) -or
        $script:DotsOnlyPattern.IsMatch($match.Groups['group'].Value) -or
        -not $script:VaultNamePattern.IsMatch($match.Groups['vault'].Value) -or
        -not [string]::Equals($match.Groups['subscription'].Value, $subscription, $script:OrdinalIgnoreCase) -or
        -not [string]::Equals($match.Groups['group'].Value, $group, $script:OrdinalIgnoreCase)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The source vault id is not a valid Recovery Services vault id under the source subscription and resource group.')
    }

    [pscustomobject][ordered]@{
        ResourceId = [string[]]@($groupId, $SourceVaultId)
        Reason     = ''
    }
}

function Invoke-ConnectRedaction {
    <#
    .SYNOPSIS
        One rule of the secret table applied to a text: every match, or every match of at least MinLength characters, becomes the replacement.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Rule,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    if ($Rule.MinLength -le 0) { return $Rule.Regex.Replace($Text, $Rule.Replacement) }
    $builder = [System.Text.StringBuilder]::new()
    $last = 0
    foreach ($match in $Rule.Regex.Matches($Text)) {
        if ($match.Length -lt $Rule.MinLength) { continue }
        [void]$builder.Append($Text, $last, $match.Index - $last).Append($script:RedactedText)
        $last = $match.Index + $match.Length
    }
    [void]$builder.Append($Text, $last, $Text.Length - $last)
    $builder.ToString()
}

function ConvertTo-ConnectBoundedText {
    <#
    .SYNOPSIS
        Text that is safe to put into a report, a check reason or an error message: control characters removed, secrets redacted, query strings stripped, then cut.

    .DESCRIPTION
        In this order: control, format and separator characters are removed (so a secret that a line break or an invisible character splits
        is whole again); every rule of the secret table redacts to [redacted]; URL query strings are removed; the text is cut to MaxChars
        without splitting a surrogate pair. Redaction comes before the cut, so a secret that crosses the limit leaves no prefix. Applying
        the function twice gives the same text, and the result is clean for Test-ConnectSecretFree.

    .PARAMETER Text
        Any text; $null is the empty string.

    .PARAMETER MaxChars
        1 to 100000.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][ValidateRange(1, 100000)][int]$MaxChars
    )

    $clean = $script:InvisibleAllPattern.Replace([string]$Text, '')
    foreach ($rule in $script:SecretRule) { $clean = Invoke-ConnectRedaction -Rule $rule -Text $clean }
    $clean = $script:QueryStringPattern.Replace($clean, '')
    if ($clean.Length -le $MaxChars) { return $clean }
    $cut = $clean.Substring(0, $MaxChars)
    if ([char]::IsHighSurrogate($cut[$cut.Length - 1])) { $cut = $cut.Substring(0, $cut.Length - 1) }
    $cut
}

function Test-ConnectRuleMatch {
    <#
    .SYNOPSIS
        Whether a rule of the secret table finds a match (of at least its MinLength) in the text.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Rule,
        [Parameter(Mandatory)][string]$Text
    )

    if ($Rule.MinLength -le 0) { return $Rule.Regex.IsMatch($Text) }
    foreach ($match in $Rule.Regex.Matches($Text)) {
        if ($match.Length -ge $Rule.MinLength) { return $true }
    }
    $false
}

function Get-ConnectSecretKind {
    <#
    .SYNOPSIS
        The secret kinds that a text holds, each once. The text is read as it is and with its invisible characters removed.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ($Text.Length -lt $script:ShortestSecretLength) { return }
    $views = [System.Collections.Generic.List[string]]::new()
    $views.Add($Text)
    $compact = $script:InvisibleCompactPattern.Replace($Text, '')
    if (-not [string]::Equals($compact, $Text, $script:Ordinal)) { $views.Add($compact) }
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($view in $views) {
        foreach ($rule in $script:SecretRule) {
            if ($rule.Detect -and (Test-ConnectRuleMatch -Rule $rule -Text $view) -and $found.Add($rule.Kind)) { $rule.Kind }
        }
    }
}

function Add-ConnectFinding {
    <#
    .SYNOPSIS
        Records one finding (a path and a kind) once.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Kind
    )

    if ($State.Seen.Add("$Path|$Kind")) { $State.Findings.Add([pscustomobject][ordered]@{ path = $Path; kind = $Kind }) }
}

function Add-ConnectTextFinding {
    <#
    .SYNOPSIS
        Records every secret kind that a text holds, at the given path.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][AllowEmptyString()][string]$Text
    )

    foreach ($kind in Get-ConnectSecretKind -Text $Text) { Add-ConnectFinding -State $State -Path $Path -Kind $kind }
}

function ConvertTo-ConnectSecretName {
    <#
    .SYNOPSIS
        A property name reduced to lower-case letters and digits, so that client_secret, Client Secret and an invisible character inside the name are one word.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    $script:NonAlphanumericPattern.Replace(([string]$Name).ToLowerInvariant(), '')
}

function Test-ConnectSecretValue {
    <#
    .SYNOPSIS
        Whether a value under a secret name counts as a value: a string that is not blank, a number (not a boolean), a secure string, a non-empty array or collection, or any other object.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [string]) { return (-not [string]::IsNullOrWhiteSpace($Value)) }
    if ($Value -is [System.Security.SecureString]) { return ($Value.Length -gt 0) }
    if ($Value -is [System.ValueType]) {
        $code = [int][System.Type]::GetTypeCode($Value.GetType())
        return ($code -ge [int][System.TypeCode]::SByte -and $code -le [int][System.TypeCode]::Decimal)
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $enumerator = $Value.GetEnumerator()
        return $enumerator.MoveNext()
    }
    $true
}

function Get-ConnectKeyPath {
    <#
    .SYNOPSIS
        The path of a named child. A name that is not 1 to 64 letters, digits, underscores or hyphens, or that holds a secret itself, shows as a star.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Key
    )

    if (-not $script:SafeKeyPattern.IsMatch($Key)) { return "$Path.*" }
    if (@(Get-ConnectSecretKind -Text $Key).Count -gt 0) { return "$Path.*" }
    "$Path.$Key"
}

function Get-ConnectChildEntry {
    <#
    .SYNOPSIS
        The children of a container as { Key, Value, IsIndex }: the entries of a dictionary, the items of a list, or the readable properties of an object.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Value)

    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($entry in $Value.GetEnumerator()) { [pscustomobject]@{ Key = [string]$entry.Key; Value = $entry.Value; IsIndex = $false } }
        return
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $index = 0
        foreach ($item in $Value) {
            [pscustomobject]@{ Key = [string]$index; Value = $item; IsIndex = $true }
            $index++
        }
        return
    }
    foreach ($property in $Value.PSObject.Properties) {
        try { $propertyValue = $property.Value }
        catch { continue }
        [pscustomobject]@{ Key = $property.Name; Value = $propertyValue; IsIndex = $false }
    }
}

function Invoke-ConnectSecretWalk {
    <#
    .SYNOPSIS
        Walks one value, records the findings at their paths, and calls itself for every child, up to a depth of 32 (a deeper node is a too-deep finding).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int]$Depth,
        [Parameter(Mandatory)][pscustomobject]$State
    )

    if ($null -eq $Value) { return }
    if ($Depth -gt $script:MaxWalkDepth) { Add-ConnectFinding -State $State -Path $Path -Kind 'too-deep'; return }
    # A custom object is its own wrapper: every one shares the same base object. Never assign these from an if expression, which unrolls an array.
    $plain = $Value.PSObject.BaseObject
    $identity = $plain
    if ($plain -is [System.Management.Automation.PSCustomObject]) {
        $plain = $Value
        $identity = $Value
    }
    if ($plain -is [string]) { Add-ConnectTextFinding -State $State -Path $Path -Text $plain; return }
    if ($plain -is [System.Security.SecureString]) {
        if ($plain.Length -gt 0) { Add-ConnectFinding -State $State -Path $Path -Kind 'secret-property' }
        return
    }
    if ($plain -is [System.ValueType]) { return }
    if ($plain -is [uri]) { Add-ConnectTextFinding -State $State -Path $Path -Text $plain.OriginalString; return }
    if ($plain -is [System.Xml.XmlNode]) { Add-ConnectTextFinding -State $State -Path $Path -Text $plain.OuterXml; return }
    if ($plain -is [byte[]]) {
        if ($script:BlobPattern.IsMatch([System.Convert]::ToBase64String($plain))) { Add-ConnectFinding -State $State -Path $Path -Kind 'credential-blob' }
        return
    }

    if (-not $State.Active.Add($identity)) { return }
    try {
        foreach ($child in Get-ConnectChildEntry -Value $plain) {
            if ($child.IsIndex) { $childPath = '{0}[{1}]' -f $Path, $child.Key }
            else {
                $childPath = Get-ConnectKeyPath -Path $Path -Key $child.Key
                Add-ConnectTextFinding -State $State -Path $childPath -Text $child.Key
                if ($script:SecretName.Contains((ConvertTo-ConnectSecretName -Name $child.Key)) -and (Test-ConnectSecretValue -Value $child.Value)) {
                    Add-ConnectFinding -State $State -Path $childPath -Kind 'secret-property'
                }
            }
            Invoke-ConnectSecretWalk -Value $child.Value -Path $childPath -Depth ($Depth + 1) -State $State
        }
    }
    finally { [void]$State.Active.Remove($identity) }
}

function Test-ConnectSecretFree {
    <#
    .SYNOPSIS
        Whether a value holds no secret: { clean, findings[{ path, kind }] }.

    .DESCRIPTION
        Walks strings, dictionaries, lists, objects and byte arrays (depth 32; a value that holds itself is walked once). The kinds are
        private-key, account-key, sas, jwt, credential-blob (a base64 run or an XML run of 200 characters or more, a vault credential file),
        secret-property (a property or key named like a secret, password, passphrase, clientSecret, registrationToken and so on, that has a
        value, and any secure string) and too-deep. A path is $, .name and [index]; a name that is not 1 to 64 letters, digits, underscores
        or hyphens, or that is itself a secret, shows as a star. The answer never holds a value.

    .PARAMETER InputObject
        Any value, including $null, an empty string and an empty collection.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$InputObject)

    $state = [pscustomobject]@{
        Findings = [System.Collections.Generic.List[object]]::new()
        Seen     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Active   = [System.Collections.Generic.HashSet[object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
    }
    Invoke-ConnectSecretWalk -Value $InputObject -Path '$' -Depth 0 -State $state
    [pscustomobject][ordered]@{ clean = ($state.Findings.Count -eq 0); findings = [object[]]$state.Findings.ToArray() }
}

Export-ModuleMember -Function Get-ConnectApiVersion, New-ConnectCheck, Assert-NotProtectedResource, Get-ConnectProtectedResourceId, ConvertTo-ConnectBoundedText, Test-ConnectSecretFree, Get-ConnectErrorRecord, Get-ConnectKeyVaultUri, Initialize-ConnectPrivateDirectory
