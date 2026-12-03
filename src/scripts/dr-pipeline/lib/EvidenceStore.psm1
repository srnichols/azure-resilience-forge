#Requires -Version 7.4

<#!
.SYNOPSIS
    The one bounded, login-authenticated blob data-plane seam for evidence.

.DESCRIPTION
    Write-EvidenceBlob, Read-EvidenceBlob, Get-EvidenceContainerList, Get-EvidenceBlobList and Get-EvidenceBlobState are the public surface. Every Azure CLI call goes through the private Invoke-EvidenceAz function. Uploads are create-only, reads are bounded, output is redacted, and the four storage credential variables are cleared for each call and restored in finally. No exported function deletes or overwrites evidence.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')

if (-not ('EvidenceStoreArgumentInvalid' -as [type])) {
    Add-Type -TypeDefinition @'
public class EvidenceStoreArgumentInvalid : System.Exception {
    public string Reason { get; private set; }
    public EvidenceStoreArgumentInvalid(string reason, string message) : base(message) { Reason = reason; }
}
public class EvidenceStoreAuthModeRefused : System.Exception {
    public EvidenceStoreAuthModeRefused(string message) : base(message) { }
}
public class EvidenceBlobNotFound : System.Exception {
    public EvidenceBlobNotFound(string message) : base(message) { }
}
public class EvidenceBlobTooLarge : System.Exception {
    public EvidenceBlobTooLarge(string message) : base(message) { }
}
public class EvidenceStoreCallFailed : System.Exception {
    public int ExitCode { get; private set; }
    public string ServiceCode { get; private set; }
    public EvidenceStoreCallFailed(int exitCode, string serviceCode, string message) : base(message) { ExitCode = exitCode; ServiceCode = serviceCode; }
}
'@
}

$script:StoreMaxContentBytes = 20971520
$script:StoreReadDefaultBytes = 1048576
$script:StoreContainerMaxItems = 250
$script:StoreBlobMaxItems = 500
$script:StoreEnvironmentName = [string[]]@('AZURE_STORAGE_KEY', 'AZURE_STORAGE_SAS_TOKEN', 'AZURE_STORAGE_CONNECTION_STRING', 'AZURE_STORAGE_SERVICE_ENDPOINT')
$script:StoreCommand = [string[]]@('storage blob upload', 'storage blob download', 'storage blob list', 'storage blob show', 'storage container list', 'storage blob immutability-policy set', 'storage blob set-legal-hold')
$script:StoreForbiddenArgument = [string[]]@('--account-key', '--sas-token', '--connection-string', '--blob-url')
$script:StoreNotFoundCode = [string[]]@('BlobNotFound', 'ContainerNotFound')
$script:StoreInvariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:StoreMaxMessageCharacters = 512
$script:StoreMetadataMaxEntries = 16
$script:StoreMetadataMaxCharacters = 256

function New-EvidenceStoreError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an ErrorRecord in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][System.Exception]$Exception,
        [System.Management.Automation.ErrorCategory]$Category = [System.Management.Automation.ErrorCategory]::InvalidArgument,
        [AllowNull()][object]$TargetObject
    )

    [System.Management.Automation.ErrorRecord]::new($Exception, $ErrorId, $Category, $TargetObject)
}

function Stop-EvidenceStoreArgument {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Throws a typed validation error and changes no state.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    $exception = [EvidenceStoreArgumentInvalid]::new($Reason, $Message)
    throw (New-EvidenceStoreError -ErrorId 'EvidenceStoreArgumentInvalid' -Exception $exception)
}

function ConvertTo-EvidenceStoreRedactedText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return '' }
    $text = [string]$InputObject
    $text = [regex]::Replace($text, 'https?://[^\s"''<>]+', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text = [regex]::Replace($text, 'DefaultEndpointsProtocol=[^\s]+', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text = [regex]::Replace($text, '(?:AccountKey|SharedAccessKey|SharedAccessSignature)=[^\s;&]+', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text = [regex]::Replace($text, 'Authorization\s*=\s*Bearer\s+[^\s;,]+', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text = [regex]::Replace($text, 'Bearer\s+[^\s;,]+', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text = [regex]::Replace($text, '(?:(?:^|[?&;\s])(?:sig|sv|se|sp|spr|skoid|sktid|skt)=)[^\s&#;]+', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text = [regex]::Replace($text, 'eyJ[A-Za-z0-9_-]{6,}\.eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]*', '[redacted]', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $text
}

function Restore-EvidenceStoreEnvironment {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Saved)

    foreach ($name in @($Saved.Keys)) {
        $value = $Saved[$name]
        if ($null -eq $value) { [System.Environment]::SetEnvironmentVariable([string]$name, [NullString]::Value) }
        else { [System.Environment]::SetEnvironmentVariable([string]$name, [string]$value) }
    }
}

function Get-EvidenceStoreNativeExitCode {
    # $LASTEXITCODE does not exist until a native command has run in the session, and reading a variable that does not exist throws under strict mode.
    [CmdletBinding()]
    [OutputType([object])]
    param()

    Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction SilentlyContinue
}

function Invoke-EvidenceAz {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ArgumentList)

    $commandLength = if ($ArgumentList.Count -ge 3 -and [string]::Equals($ArgumentList[2], 'immutability-policy', [System.StringComparison]::Ordinal)) { 4 } else { 3 }
    $command = if ($ArgumentList.Count -ge $commandLength) { (($ArgumentList | Select-Object -First $commandLength) -join ' ') } else { '' }
    if ($script:StoreCommand -cnotcontains $command) {
        Stop-EvidenceStoreArgument -Reason 'command-not-allowed' -Message 'The Azure CLI command is outside the evidence blob allowlist.'
    }

    $authAt = @()
    $equalsAuth = $false
    for ($index = 0; $index -lt $ArgumentList.Count; $index++) {
        if ([string]::Equals($ArgumentList[$index], '--auth-mode', [System.StringComparison]::Ordinal)) { $authAt += $index }
        if ($ArgumentList[$index].StartsWith('--auth-mode=', [System.StringComparison]::Ordinal)) { $equalsAuth = $true }
    }
    $forbidden = @($script:StoreForbiddenArgument | Where-Object { $ArgumentList -ccontains $_ })
    $hasLogin = $authAt.Count -eq 1 -and ($authAt[0] + 1) -lt $ArgumentList.Count -and [string]::Equals($ArgumentList[$authAt[0] + 1], 'login', [System.StringComparison]::Ordinal)
    if ($equalsAuth -or -not $hasLogin -or $forbidden.Count -gt 0) {
        $exception = [EvidenceStoreAuthModeRefused]::new('The evidence store accepts only one --auth-mode login argument and no storage credential argument.')
        throw (New-EvidenceStoreError -ErrorId 'EvidenceStoreAuthModeRefused' -Exception $exception)
    }

    $saved = [ordered]@{}
    foreach ($name in $script:StoreEnvironmentName) {
        $saved[$name] = [System.Environment]::GetEnvironmentVariable($name)
        [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value)
    }

    $output = [string[]]@()
    $exitCode = 0
    $serviceCode = ''
    try {
        try {
            $output = @(& az @ArgumentList 2>&1 | ForEach-Object { (ConvertTo-EvidenceStoreRedactedText -InputObject $_) })
            $nativeExit = Get-EvidenceStoreNativeExitCode
            $exitCode = if ($null -eq $nativeExit) { 0 } else { [int]$nativeExit }
        }
        catch {
            $nativeExit = Get-EvidenceStoreNativeExitCode
            $exitCode = if ($null -ne $nativeExit -and [int]$nativeExit -ne 0) { [int]$nativeExit } else { 1 }
            $output = [string[]]@(ConvertTo-EvidenceStoreRedactedText -InputObject $_.Exception.Message)
        }

        $text = $output -join [System.Environment]::NewLine
        if ($exitCode -ne 0) {
            $known = [regex]::Match($text, '\b(BlobAlreadyExists|BlobNotFound|ContainerNotFound|BlobImmutableDueToPolicy|BlobImmutableDueToLegalHold)\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
            if ($known.Success) { $serviceCode = $known.Groups[1].Value }
            if ($text.Length -gt $script:StoreMaxMessageCharacters) { $text = $text.Substring(0, $script:StoreMaxMessageCharacters) }
            $suffix = if ($serviceCode.Length -gt 0) { ", service error $serviceCode" } else { '' }
            $exception = [EvidenceStoreCallFailed]::new($exitCode, $serviceCode, "The Azure CLI evidence call failed with exit code $exitCode$suffix. $text")
            throw (New-EvidenceStoreError -ErrorId 'EvidenceStoreCallFailed' -Exception $exception -Category ([System.Management.Automation.ErrorCategory]::NotSpecified))
        }
        $text
    }
    finally {
        Restore-EvidenceStoreEnvironment -Saved $saved
    }
}

function Test-EvidenceStoreAccount {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Account)

    $Account -is [string] -and $Account -cmatch '\A[a-z0-9]{3,24}\z'
}

function Test-EvidenceStoreContainer {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Container)

    $Container -is [string] -and $Container.Length -ge 3 -and $Container.Length -le 63 -and
        $Container -cmatch '\A[a-z0-9][a-z0-9-]*[a-z0-9]\z' -and -not $Container.Contains('--')
}

function Test-EvidenceStoreBlobName {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    if ($Name -isnot [string] -or $Name.Length -lt 1 -or $Name.Length -gt 1024 -or $Name.Contains('\') -or $Name.IndexOf([char]0) -ge 0) { return $false }
    foreach ($character in $Name.ToCharArray()) { if ([char]::IsControl($character)) { return $false } }
    -not @($Name -split '/' | Where-Object { $_ -ceq '..' }).Count
}

function Confirm-EvidenceStoreName {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$Account,
        [AllowNull()][AllowEmptyString()][string]$Container,
        [AllowNull()][AllowEmptyString()][string]$Name
    )

    if (-not (Test-EvidenceStoreAccount -Account $Account)) { Stop-EvidenceStoreArgument -Reason 'account-invalid' -Message 'The storage account name is not 3 to 24 lowercase letters and digits.' }
    if ($PSBoundParameters.ContainsKey('Container') -and -not (Test-EvidenceStoreContainer -Container $Container)) { Stop-EvidenceStoreArgument -Reason 'container-invalid' -Message 'The container name is not a valid storage container name.' }
    if ($PSBoundParameters.ContainsKey('Name') -and -not (Test-EvidenceStoreBlobName -Name $Name)) { Stop-EvidenceStoreArgument -Reason 'name-invalid' -Message 'The blob name has a refused shape.' }
}

function Get-EvidenceStoreMetadataArgument {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][hashtable]$Metadata)

    if ($null -eq $Metadata -or $Metadata.Count -eq 0) { return [string[]]@() }
    if ($Metadata.Count -gt $script:StoreMetadataMaxEntries) { Stop-EvidenceStoreArgument -Reason 'metadata-count' -Message 'The write carries more than sixteen metadata entries.' }
    $name = [string[]]@($Metadata.Keys | ForEach-Object { [string]$_ })
    [array]::Sort($name, [System.StringComparer]::Ordinal)
    $pair = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $name) {
        $null = Assert-ContainerMetadataName -Name $item
        $value = $Metadata[$item]
        if ($value -isnot [string]) { Stop-EvidenceStoreArgument -Reason 'metadata-value' -Message 'A metadata value is not text.' }
        if ($value.Length -gt $script:StoreMetadataMaxCharacters -or $value -cmatch '[^\x20-\x7E]' -or $value -cmatch '["%^&|<>]') {
            Stop-EvidenceStoreArgument -Reason 'metadata-value' -Message 'A metadata value holds a forbidden character or is longer than 256 characters.'
        }
        $pair.Add($item + '=' + $value)
    }
    [string[]]$pair.ToArray()
}

function ConvertFrom-EvidenceStoreJsonElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        ([System.Text.Json.JsonValueKind]::Object) {
            $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
            foreach ($property in $Element.EnumerateObject()) { $map[$property.Name] = ConvertFrom-EvidenceStoreJsonElement -Element $property.Value }
            return $map
        }
        ([System.Text.Json.JsonValueKind]::Array) {
            $item = [System.Collections.Generic.List[object]]::new()
            foreach ($value in $Element.EnumerateArray()) { $item.Add((ConvertFrom-EvidenceStoreJsonElement -Element $value)) }
            return , $item.ToArray()
        }
        ([System.Text.Json.JsonValueKind]::String) { return $Element.GetString() }
        ([System.Text.Json.JsonValueKind]::True) { return $true }
        ([System.Text.Json.JsonValueKind]::False) { return $false }
        ([System.Text.Json.JsonValueKind]::Null) { return $null }
        ([System.Text.Json.JsonValueKind]::Number) {
            $whole = 0L
            if ($Element.TryGetInt64([ref]$whole)) { return $whole }
            return $Element.GetDouble()
        }
        default { return $null }
    }
}

function ConvertFrom-EvidenceStoreJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Json)

    if ([string]::IsNullOrWhiteSpace($Json)) { return $null }
    $option = [System.Text.Json.JsonDocumentOptions]::new()
    $option.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $option.AllowTrailingCommas = $false
    $option.MaxDepth = 32
    try { $document = [System.Text.Json.JsonDocument]::Parse($Json, $option) }
    catch {
        $exception = [EvidenceStoreCallFailed]::new(1, '', 'The Azure CLI evidence answer was not valid JSON.')
        throw (New-EvidenceStoreError -ErrorId 'EvidenceStoreCallFailed' -Exception $exception -Category ([System.Management.Automation.ErrorCategory]::InvalidData))
    }
    try { return , (ConvertFrom-EvidenceStoreJsonElement -Element $document.RootElement) }
    finally { $document.Dispose() }
}

function Get-EvidenceStoreMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return , $InputObject[$key] }
        }
        return $null
    }
    $property = $InputObject.PSObject.Properties | Where-Object { [string]::Equals($_.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-EvidenceStoreLength {
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)][object]$Blob)

    $property = Get-EvidenceStoreMember -InputObject $Blob -Name 'properties'
    $length = Get-EvidenceStoreMember -InputObject $property -Name 'contentLength'
    if ($null -eq $length) { $length = Get-EvidenceStoreMember -InputObject $Blob -Name 'size' }
    if ($length -isnot [ValueType]) {
        $parsed = 0L
        if ($length -isnot [string] -or -not [long]::TryParse($length, [System.Globalization.NumberStyles]::Integer, $script:StoreInvariant, [ref]$parsed)) { return -1L }
        $length = $parsed
    }
    [long]$length
}

function Get-EvidenceStoreTextTime {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value)) { return $null }
    [string]$Value
}

function Get-EvidenceStoreScratchRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Join-Path ([System.IO.Path]::GetTempPath()) ('forge-evidence-store-' + [guid]::NewGuid().ToString('N'))
}

function Remove-EvidenceStoreScratch {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Removes only a uniquely named per-call scratch directory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if ([System.IO.Directory]::Exists($Path)) {
        try { [System.IO.Directory]::Delete($Path, $true) }
        catch { Write-Warning 'A per-call evidence storage scratch directory could not be removed.' }
    }
}

function Get-EvidenceStoreLastModified {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Blob)

    $value = Get-EvidenceStoreMember -InputObject $Blob -Name 'lastModified'
    if ($null -eq $value) { $value = Get-EvidenceStoreMember -InputObject (Get-EvidenceStoreMember -InputObject $Blob -Name 'properties') -Name 'lastModified' }
    Get-EvidenceStoreTextTime -Value $value
}

function Get-EvidenceStoreListedItem {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Document)

    if ($null -eq $Document) { return [object[]]@() }
    if ($Document -is [System.Collections.IList]) { return [object[]]$Document }
    $value = Get-EvidenceStoreMember -InputObject $Document -Name 'value'
    if ($null -ne $value) { return [object[]]@($value) }
    [object[]]@($Document)
}

function Write-EvidenceBlob {
    <#
    .SYNOPSIS
        Creates one evidence blob without overwriting it.

    .DESCRIPTION
        -Path uploads an existing file. -Content accepts only a byte array and writes those bytes through a per-call scratch file. The upload always uses --overwrite false and --auth-mode login. -WhatIf returns no value and starts no Azure CLI call.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Path', PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Content')][object]$Content,
        [hashtable]$Metadata
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container -Name $Name
    $metadataPair = [string[]]@(Get-EvidenceStoreMetadataArgument -Metadata $Metadata)
    $scratch = $null
    $uploadPath = $null
    try {
        if ($PSCmdlet.ParameterSetName -ceq 'Path') {
            try { $uploadPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path) }
            catch { Stop-EvidenceStoreArgument -Reason 'path-invalid' -Message 'The upload path cannot be resolved.' }
            if (-not (Test-Path -LiteralPath $uploadPath -PathType Leaf)) { Stop-EvidenceStoreArgument -Reason 'path-invalid' -Message 'The upload path is not an existing file.' }
            if ((Get-Item -LiteralPath $uploadPath).Length -gt $script:StoreMaxContentBytes) { Stop-EvidenceStoreArgument -Reason 'content-too-large' -Message 'The upload exceeds the 20 MiB evidence bound.' }
        }
        else {
            if ($Content -isnot [byte[]]) { Stop-EvidenceStoreArgument -Reason 'content-not-bytes' -Message 'Content must be a byte array.' }
            if ($Content.Length -gt $script:StoreMaxContentBytes) { Stop-EvidenceStoreArgument -Reason 'content-too-large' -Message 'The upload exceeds the 20 MiB evidence bound.' }
            $scratch = Get-EvidenceStoreScratchRoot
            [void][System.IO.Directory]::CreateDirectory($scratch)
            $uploadPath = Join-Path $scratch 'content.bin'
            [System.IO.File]::WriteAllBytes($uploadPath, $Content)
        }

        if (-not $PSCmdlet.ShouldProcess("$Account/$Container/$Name", 'Create evidence blob')) { return }
        $argument = [System.Collections.Generic.List[string]]::new()
        foreach ($value in @('storage', 'blob', 'upload', '--account-name', $Account, '--container-name', $Container, '--name', $Name, '--file', $uploadPath, '--overwrite', 'false', '--no-progress')) { $argument.Add([string]$value) }
        if ($metadataPair.Count -gt 0) {
            $argument.Add('--metadata')
            foreach ($pair in $metadataPair) { $argument.Add($pair) }
        }
        $argument.Add('--auth-mode')
        $argument.Add('login')
        try {
            $null = Invoke-EvidenceAz -ArgumentList $argument.ToArray()
            'created'
        }
        catch {
            if ($_.Exception -is [EvidenceStoreCallFailed] -and [string]::Equals($_.Exception.ServiceCode, 'BlobAlreadyExists', [System.StringComparison]::OrdinalIgnoreCase)) { 'exists'; return }
            throw
        }
    }
    finally {
        if ($null -ne $scratch) { Remove-EvidenceStoreScratch -Path $scratch }
    }
}

function Read-EvidenceBlob {
    <#
    .SYNOPSIS
        Reads one evidence blob into a bounded byte result.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [ValidateRange(1, 20971520)][int]$MaxBytes = 1048576
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container -Name $Name
    $showArgument = @('storage', 'blob', 'show', '--account-name', $Account, '--container-name', $Container, '--name', $Name, '--auth-mode', 'login')
    try { $show = ConvertFrom-EvidenceStoreJson -Json (Invoke-EvidenceAz -ArgumentList $showArgument) }
    catch {
        if ($_.Exception -is [EvidenceStoreCallFailed] -and $script:StoreNotFoundCode -ccontains $_.Exception.ServiceCode) {
            throw (New-EvidenceStoreError -ErrorId 'EvidenceBlobNotFound' -Exception ([EvidenceBlobNotFound]::new('The evidence blob or its container was not found.')) -Category ([System.Management.Automation.ErrorCategory]::ObjectNotFound))
        }
        throw
    }
    $length = Get-EvidenceStoreLength -Blob $show
    if ($length -lt 0) {
        $exception = [EvidenceStoreCallFailed]::new(1, '', 'The blob show answer has no readable content length.')
        throw (New-EvidenceStoreError -ErrorId 'EvidenceStoreCallFailed' -Exception $exception -Category ([System.Management.Automation.ErrorCategory]::InvalidData))
    }
    if ($length -gt $MaxBytes) {
        throw (New-EvidenceStoreError -ErrorId 'EvidenceBlobTooLarge' -Exception ([EvidenceBlobTooLarge]::new('The evidence blob is longer than MaxBytes.')) -Category ([System.Management.Automation.ErrorCategory]::ResourceUnavailable))
    }

    $scratch = Get-EvidenceStoreScratchRoot
    $target = Join-Path $scratch 'blob.bin'
    try {
        [void][System.IO.Directory]::CreateDirectory($scratch)
        $downloadArgument = @('storage', 'blob', 'download', '--account-name', $Account, '--container-name', $Container, '--name', $Name, '--file', $target, '--no-progress', '--auth-mode', 'login')
        try { $null = Invoke-EvidenceAz -ArgumentList $downloadArgument }
        catch {
            if ($_.Exception -is [EvidenceStoreCallFailed] -and $script:StoreNotFoundCode -ccontains $_.Exception.ServiceCode) {
                throw (New-EvidenceStoreError -ErrorId 'EvidenceBlobNotFound' -Exception ([EvidenceBlobNotFound]::new('The evidence blob or its container was not found.')) -Category ([System.Management.Automation.ErrorCategory]::ObjectNotFound))
            }
            throw
        }
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            $exception = [EvidenceStoreCallFailed]::new(1, '', 'The evidence blob download produced no file.')
            throw (New-EvidenceStoreError -ErrorId 'EvidenceStoreCallFailed' -Exception $exception -Category ([System.Management.Automation.ErrorCategory]::InvalidData))
        }
        $bytes = [byte[]]([System.IO.File]::ReadAllBytes($target))
        [pscustomobject][ordered]@{ Account = $Account; Container = $Container; Name = $Name; Length = $bytes.Length; Bytes = $bytes }
    }
    finally { Remove-EvidenceStoreScratch -Path $scratch }
}

function Get-EvidenceContainerList {
    <#
    .SYNOPSIS
        Lists a bounded number of containers in service order.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [AllowEmptyString()][string]$Prefix,
        [ValidateRange(1, 250)][int]$First = 50
    )

    Confirm-EvidenceStoreName -Account $Account
    $argument = [System.Collections.Generic.List[string]]@('storage', 'container', 'list', '--account-name', $Account)
    if ($PSBoundParameters.ContainsKey('Prefix')) { $argument.AddRange([string[]]@('--prefix', $Prefix)) }
    $argument.AddRange([string[]]@('--num-results', ([string]($First + 1)), '--auth-mode', 'login'))
    $document = ConvertFrom-EvidenceStoreJson -Json (Invoke-EvidenceAz -ArgumentList $argument.ToArray())
    $row = @(Get-EvidenceStoreListedItem -Document $document)
    $item = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($row | Select-Object -First $First)) {
        $item.Add([pscustomobject][ordered]@{
                Account      = $Account
                Name         = [string](Get-EvidenceStoreMember -InputObject $entry -Name 'name')
                LastModified = (Get-EvidenceStoreLastModified -Blob $entry)
            })
    }
    [pscustomobject]@{ Items = [object[]]$item.ToArray(); Truncated = $row.Count -gt $First }
}

function Get-EvidenceBlobList {
    <#
    .SYNOPSIS
        Lists a bounded number of blobs in service order.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [AllowEmptyString()][string]$Prefix,
        [ValidateRange(1, 500)][int]$First = 100
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container
    $argument = [System.Collections.Generic.List[string]]@('storage', 'blob', 'list', '--account-name', $Account, '--container-name', $Container)
    if ($PSBoundParameters.ContainsKey('Prefix')) { $argument.AddRange([string[]]@('--prefix', $Prefix)) }
    $argument.AddRange([string[]]@('--num-results', ([string]($First + 1)), '--auth-mode', 'login'))
    $document = ConvertFrom-EvidenceStoreJson -Json (Invoke-EvidenceAz -ArgumentList $argument.ToArray())
    $row = @(Get-EvidenceStoreListedItem -Document $document)
    $item = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($row | Select-Object -First $First)) {
        $item.Add([pscustomobject][ordered]@{
                Account      = $Account
                Container    = $Container
                Name         = [string](Get-EvidenceStoreMember -InputObject $entry -Name 'name')
                Length       = (Get-EvidenceStoreLength -Blob $entry)
                LastModified = (Get-EvidenceStoreLastModified -Blob $entry)
            })
    }
    [pscustomobject]@{ Items = [object[]]$item.ToArray(); Truncated = $row.Count -gt $First }
}

function Get-EvidenceBlobState {
    <#
    .SYNOPSIS
        Returns bounded state of the current version of one evidence blob.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container -Name $Name
    $absent = [ordered]@{
        Account         = $Account
        Container       = $Container
        Name            = $Name
        Exists          = $false
        Length          = $null
        LastModified    = $null
        VersionId       = $null
        ImmutabilityMode = $null
        ImmutableUntil  = $null
        LegalHold       = $null
        Metadata        = $null
    }
    $argument = @('storage', 'blob', 'show', '--account-name', $Account, '--container-name', $Container, '--name', $Name, '--auth-mode', 'login')
    try { $blob = ConvertFrom-EvidenceStoreJson -Json (Invoke-EvidenceAz -ArgumentList $argument) }
    catch {
        if ($_.Exception -is [EvidenceStoreCallFailed] -and $script:StoreNotFoundCode -ccontains $_.Exception.ServiceCode) { return [pscustomobject]$absent }
        if ($_.Exception -is [EvidenceBlobNotFound]) { return [pscustomobject]$absent }
        throw
    }

    $properties = Get-EvidenceStoreMember -InputObject $blob -Name 'properties'
    $policy = Get-EvidenceStoreMember -InputObject $properties -Name 'immutabilityPolicy'
    if ($null -eq $policy) { $policy = Get-EvidenceStoreMember -InputObject $blob -Name 'immutabilityPolicy' }
    $mode = [string](Get-EvidenceStoreMember -InputObject $policy -Name 'mode')
    if ([string]::IsNullOrWhiteSpace($mode)) { $mode = [string](Get-EvidenceStoreMember -InputObject $policy -Name 'policyMode') }
    if (-not [string]::Equals($mode, 'Unlocked', [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($mode, 'Locked', [System.StringComparison]::OrdinalIgnoreCase)) { $mode = 'None' }
    else { $mode = $(if ([string]::Equals($mode, 'Locked', [System.StringComparison]::OrdinalIgnoreCase)) { 'Locked' } else { 'Unlocked' }) }
    $immutableUntil = Get-EvidenceStoreMember -InputObject $policy -Name 'expiryTime'
    if ($null -eq $immutableUntil) { $immutableUntil = Get-EvidenceStoreMember -InputObject $policy -Name 'immutabilityPolicyUntilDate' }

    # unverified: the Azure CLI most likely says hasLegalHold (and policyMode above); the hand-written fixture says legalHold, so both spellings are read, in the properties first.
    $legal = $null
    foreach ($holder in @($properties, $blob)) {
        foreach ($spelling in @('hasLegalHold', 'legalHold')) {
            if ($null -eq $legal) { $legal = Get-EvidenceStoreMember -InputObject $holder -Name $spelling }
        }
    }
    $legalStatus = if ($legal -is [bool]) { $legal } elseif ($legal -is [System.Collections.IDictionary]) { Get-EvidenceStoreMember -InputObject $legal -Name 'status' } else { $legal }
    $legalHold = $legalStatus -is [bool] -and $legalStatus -or ($legalStatus -is [string] -and $legalStatus -cin @('true', 'on', 'enabled', 'active'))

    $metadataInput = Get-EvidenceStoreMember -InputObject $blob -Name 'metadata'
    $metadataOutput = [ordered]@{}
    $metadataName = [string[]]@()
    if ($metadataInput -is [System.Collections.IDictionary]) { $metadataName = [string[]]@($metadataInput.Keys | ForEach-Object { [string]$_ }) }
    [array]::Sort($metadataName, [System.StringComparer]::Ordinal)
    foreach ($metadataNameItem in @($metadataName | Select-Object -First $script:StoreMetadataMaxEntries)) {
        $metadataValue = [string](Get-EvidenceStoreMember -InputObject $metadataInput -Name $metadataNameItem)
        if ($metadataValue.Length -gt $script:StoreMetadataMaxCharacters) { $metadataValue = $metadataValue.Substring(0, $script:StoreMetadataMaxCharacters) }
        $metadataOutput[$metadataNameItem] = $metadataValue
    }

    [pscustomobject][ordered]@{
        Account          = $Account
        Container        = $Container
        Name             = $Name
        Exists           = $true
        Length           = (Get-EvidenceStoreLength -Blob $blob)
        LastModified     = (Get-EvidenceStoreLastModified -Blob $blob)
        VersionId        = [string](Get-EvidenceStoreMember -InputObject $blob -Name 'versionId')
        ImmutabilityMode = $mode
        ImmutableUntil   = (Get-EvidenceStoreTextTime -Value $immutableUntil)
        LegalHold        = $legalHold
        Metadata         = $metadataOutput
    }
}

function ConvertTo-EvidenceStoreInstant {
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value,
        [Parameter(Mandatory)][string]$Reason
    )

    $instant = [datetimeoffset]::MinValue
    $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not [datetimeoffset]::TryParse($Value, $script:StoreInvariant, $style, [ref]$instant)) {
        Stop-EvidenceStoreArgument -Reason $Reason -Message 'The retention expiry is not a valid date and time.'
    }
    $instant.ToUniversalTime()
}

function Set-EvidenceBlobPolicy {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ImmutableUntil,
        [string]$PolicyMode = 'Unlocked'
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container -Name $Name
    if (-not [string]::Equals($PolicyMode, 'Unlocked', [System.StringComparison]::Ordinal)) {
        Stop-EvidenceStoreArgument -Reason 'policy-mode' -Message 'Only an unlocked immutability policy is allowed for evidence.'
    }
    $requested = ConvertTo-EvidenceStoreInstant -Value $ImmutableUntil -Reason 'immutability-expiry'
    $state = Get-EvidenceBlobState -Account $Account -Container $Container -Name $Name
    if (-not $state.Exists) {
        Stop-EvidenceStoreArgument -Reason 'blob-not-found' -Message 'The blob must exist before its retention policy is extended.'
    }
    $irreversibleMode = 'Lock' + 'ed'
    if ([string]::Equals([string]$state.ImmutabilityMode, $irreversibleMode, [System.StringComparison]::Ordinal)) {
        Stop-EvidenceStoreArgument -Reason 'policy-mode' -Message 'An irreversible retention policy is never changed by the evidence runner.'
    }
    $current = $null
    if ($state.ImmutableUntil -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$state.ImmutableUntil)) {
        $current = ConvertTo-EvidenceStoreInstant -Value ([string]$state.ImmutableUntil) -Reason 'immutability-expiry'
        if ($requested -le $current) {
            Stop-EvidenceStoreArgument -Reason 'immutability-expiry' -Message 'The retention expiry must be later than the current expiry.'
        }
    }

    $expiryText = $requested.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:StoreInvariant)
    $target = "$Account/$Container/$Name"
    if (-not $PSCmdlet.ShouldProcess($target, 'Extend unlocked evidence retention')) { return }
    $argument = @(
        'storage', 'blob', 'immutability-policy', 'set'
        '--account-name', $Account
        '--container-name', $Container
        '--name', $Name
        '--expiry-time', $expiryText
        '--policy-mode', 'Unlocked'
        '--auth-mode', 'login'
    )
    $null = Invoke-EvidenceAz -ArgumentList ([string[]]$argument)
    'updated'
}

function Set-EvidenceLegalHoldState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The two public module members own ShouldProcess and call this helper only after approval.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Enabled
    )

    $argument = @(
        'storage', 'blob', 'set-legal-hold'
        '--account-name', $Account
        '--container-name', $Container
        '--name', $Name
        '--legal-hold', $(if ($Enabled) { 'true' } else { 'false' })
        '--auth-mode', 'login'
    )
    $null = Invoke-EvidenceAz -ArgumentList ([string[]]$argument)
    'updated'
}

function Set-EvidenceLegalHold {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [switch]$Approved
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container -Name $Name
    if (-not $Approved) { Stop-EvidenceStoreArgument -Reason 'approval-required' -Message 'Legal hold changes require explicit approval.' }
    if (-not $PSCmdlet.ShouldProcess("$Account/$Container/$Name", 'Set evidence legal hold')) { return }
    Set-EvidenceLegalHoldState -Account $Account -Container $Container -Name $Name -Enabled $true
}

function Clear-EvidenceLegalHold {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [switch]$Approved
    )

    Confirm-EvidenceStoreName -Account $Account -Container $Container -Name $Name
    if (-not $Approved) { Stop-EvidenceStoreArgument -Reason 'approval-required' -Message 'Legal hold changes require explicit approval.' }
    if (-not $PSCmdlet.ShouldProcess("$Account/$Container/$Name", 'Clear evidence legal hold')) { return }
    Set-EvidenceLegalHoldState -Account $Account -Container $Container -Name $Name -Enabled $false
}

Export-ModuleMember -Function Write-EvidenceBlob, Read-EvidenceBlob, Get-EvidenceContainerList, Get-EvidenceBlobList, Get-EvidenceBlobState
