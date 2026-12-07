#Requires -Version 7.4

<#
.SYNOPSIS
    The Forge Connect install package: a folder that an operator carries to a host, and a credential that Azure Key Vault holds for at most 72 hours.

.DESCRIPTION
    New-ForgeConnectPackage copies the reviewed install plan and a closed list of host scripts and modules into a folder that mirrors src\, puts the vault credential into a Key Vault secret
    that expires, and writes package-manifest.json (the SHA-256 and the size of every file, when the package expires, and where the credential is: never its value) and a README.
    Test-ForgeConnectPackage checks a package; Revoke-ForgeConnectToken ends its credential; Test-ConnectVaultCredentialReadiness says whether this machine could generate a vault credential
    with a short-lived certificate. The credential goes from the file that the owner downloaded (or that the readiness-checked path generated) into the request body of one PUT and nowhere
    else: it is never a parameter value, never logged, never a result and never a file of the package. Forge deletes nothing in Key Vault: a revoke disables.

    Every call to Azure goes through Invoke-ScanAzRest (the Key Vault data plane, GET, PUT and PATCH only). Everything that touches the machine (the certificate store, the Az modules, the
    sign-in) is one small function that a test mocks. The package is built and tested offline, not yet validated live; the secret limit, certificate parameters, download role and
    Key Vault API version still need live confirmation.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageOrchestrator.psm1')

$script:Ordinal = [System.StringComparison]::Ordinal
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:SourceRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..'))
$script:ManifestSchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'connect-package-manifest.schema.json'
$script:PlanSchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'connect-install-plan.schema.json'
$script:KeyVaultResource = 'https://vault.azure.net'
$script:MaxExpiryHours = 72
$script:MaxCredentialBytes = 25600
$script:MaxPlanBytes = 262144
$script:MaxPage = 20
$script:CertificateHours = 48
$script:MinRecoveryServicesVersion = [version]'2.7.0'
$script:CredentialRole = [string[]]@('Backup Contributor', 'Contributor', 'Owner')
$script:ThumbprintPattern = [regex]::new('\A[0-9A-F]{40}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:GuidPattern = [regex]::new('\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:VaultIdPattern = [regex]::new('\A/subscriptions/(?<subscription>[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})/resourceGroups/[A-Za-z0-9._()-]{1,90}/providers/Microsoft\.RecoveryServices/vaults/[A-Za-z][A-Za-z0-9-]{1,49}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:SecretUriPattern = [regex]::new('\Ahttps://(?<vault>[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9])\.vault\.azure\.net/secrets/(?<secret>[A-Za-z0-9-]{1,127})/(?<version>[0-9A-Fa-f]{32})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# The closed list of what a host needs: the two operator scripts, the restore host script, the modules that the scripts import and the schemas that those modules read from ..\schema.
# The paths are below src\ and the package mirrors src\, so every relative path of the code resolves on the host. The first run of Test-ForgeConnectPackage over the real files says if a data file is missing.
$script:PackageFile = [string[]]@(
    'scripts/Install-ForgeConnect.ps1'
    'scripts/Get-ForgeHostDiscovery.ps1'
    'scripts/dr-pipeline/lib/ConnectInstall.psm1'
    'scripts/dr-pipeline/lib/ConnectDiscovery.psm1'
    'scripts/dr-pipeline/lib/ConnectCommon.psm1'
    'scripts/dr-pipeline/lib/ScanEngine.Common.psm1'
    'scripts/dr-pipeline/lib/ScanJson.psm1'
    'scripts/dr-pipeline/lib/ScanQuery.psm1'
    'scripts/dr-pipeline/lib/StageOrchestrator.psm1'
    'scripts/dr-pipeline/lib/StageModule.Common.psm1'
    'scripts/dr-pipeline/lib/DrPipeline.Common.psm1'
    'scripts/dr-pipeline/lib/MarsHostRestore.ps1'
    'scripts/dr-pipeline/schema/connect-install-plan.schema.json'
    'scripts/dr-pipeline/schema/connect-verification-report.schema.json'
    'scripts/dr-pipeline/schema/connect-discovery-report.schema.json'
)

function Get-ConnectPackageManifestPath {
    <#
    .SYNOPSIS
        The exact paths that the manifest must list: the install plan, package README and every file of the closed source list.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $path = [System.Collections.Generic.List[string]]::new()
    $path.Add('install-plan.json')
    $path.Add('README.md')
    foreach ($relative in $script:PackageFile) { $path.Add('src/' + $relative) }
    [string[]]$path.ToArray()
}

# ---- small readers ----

function Get-ConnectPackageMember {
    <#
    .SYNOPSIS
        One member of a dictionary or an object by name, or $null when it is absent (strict mode throws on a missing member).
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-ConnectPackageList {
    <#
    .SYNOPSIS
        The items of a list member, one at a time (a caller wraps the call in @()): none for $null, one for a single value.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return }
    if ($Value -is [string] -or $Value -is [System.Collections.IDictionary]) { $Value; return }
    foreach ($item in $Value) { $item }
}

function ConvertTo-ConnectPackageTime {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Invariant)
}

function Get-ConnectPackageHash {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Get-ConnectPackageFailure {
    <#
    .SYNOPSIS
        What a failed REST call says, as a word: not-found, no-access or error. Only the status and the service code are read, never a message.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', $script:Ordinal)) { return 'error' }
    $status = Get-ConnectPackageMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    $code = [string](Get-ConnectPackageMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode')
    if ($status -eq 404 -or [string]::Equals($code, 'SecretNotFound', $script:Ordinal)) { return 'not-found' }
    if ($status -eq 401 -or $status -eq 403) { return 'no-access' }
    'error'
}

# ---- the seams: every effect on the machine or on Azure is one of these functions, and a test mocks each ----

function Get-ConnectPackageSubscription {
    <#
    .SYNOPSIS
        The subscription of the Azure CLI sign-in, or '' when there is none. This is the one direct Azure CLI call of the module because the REST context needs a subscription.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($null -eq (Get-Command -Name 'az' -CommandType Application -ErrorAction SilentlyContinue)) { return '' }
    $PSNativeCommandUseErrorActionPreference = $false
    $output = @(& az account show --query id --output tsv 2>$null | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0 -or $output.Count -ne 1) { return '' }
    $output[0].Trim()
}

function Get-ConnectPackageContext {
    <#
    .SYNOPSIS
        The stage context of the first Azure call: New-StageContext with public placeholder values and the subscription of the Azure CLI sign-in.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)

    if ($null -ne $State['Context']) { return $State['Context'] }
    $subscription = Get-ConnectPackageSubscription
    if ($subscription -isnot [string] -or -not $script:GuidPattern.IsMatch($subscription) -or [string]::Equals($subscription, [guid]::Empty.ToString(), $script:Ordinal)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The Azure CLI sign-in does not give a usable SubscriptionId: sign in with az login first.')
    }
    # A path under the system temp folder that this call creates only when it has passed the checks above.
    $artifacts = Join-Path ([System.IO.Path]::GetTempPath()) ('forge-connect-' + [guid]::NewGuid().ToString('N'))
    $State['Context'] = New-StageContext -Stage protect -RunId ('connect-' + [datetime]::UtcNow.ToString('yyyyMMddHHmmss', $script:Invariant)) -SubscriptionId $subscription -Region global -SourceCellRg 'connect-scope' -TwinRg 'connect-no-twin' -CellType validation-twin -ArtifactsDir $artifacts
    $State['Context']
}

function Invoke-ConnectPackageRest {
    <#
    .SYNOPSIS
        Invoke-ScanAzRest for the Key Vault data plane, with the context of this call. GET, PUT and PATCH only: nothing of this module sends a DELETE.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Uri,
        [ValidateSet('GET', 'PUT', 'PATCH', IgnoreCase = $false)][string]$Method = 'GET',
        [object]$Body,
        [hashtable]$UriParameter
    )

    $arguments = @{ Context = (Get-ConnectPackageContext -State $State); Uri = $Uri; Method = $Method; Resource = $script:KeyVaultResource }
    if ($PSBoundParameters.ContainsKey('Body')) { $arguments['Body'] = $Body }
    if ($PSBoundParameters.ContainsKey('UriParameter') -and $UriParameter.Count -gt 0) { $arguments['UriParameter'] = $UriParameter }
    Invoke-ScanAzRest @arguments
}

function Test-ConnectCertificateStore {
    <#
    .SYNOPSIS
        Whether this host is Windows and the certificate store of the current user can be opened for writing. Opening changes nothing.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if (-not $IsWindows) { return $false }
    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
    try { $store.Open('ReadWrite'); $true }
    catch { $false }
    finally { $store.Dispose() }
}

function Test-ConnectCommandPresent {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)

    $null -ne (Get-Command -Name $Name -ErrorAction SilentlyContinue)
}

function Get-ConnectModuleVersion {
    <#
    .SYNOPSIS
        The newest installed version of a module, or $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    $module = @(Get-Module -ListAvailable -Name $Name | Sort-Object -Property Version -Descending | Select-Object -First 1)
    if ($module.Count -eq 0) { return $null }
    $module[0].Version
}

function Get-ConnectAzContextSubscription {
    <#
    .SYNOPSIS
        The subscription id of the Az context, or '' when there is none.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $context = Get-AzContext -ErrorAction SilentlyContinue
    if ($null -eq $context -or $null -eq $context.Subscription) { return '' }
    [string]$context.Subscription.Id
}

function Get-ConnectVaultRoleName {
    <#
    .SYNOPSIS
        The names of the roles that the signed-in Az account holds at the vault; the role required for a live credential download still needs live confirmation.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$VaultId)

    $context = Get-AzContext -ErrorAction Stop
    [string[]]@(Get-AzRoleAssignment -Scope $VaultId -SignInName $context.Account.Id -ErrorAction Stop | ForEach-Object { [string]$_.RoleDefinitionName })
}

function Add-ConnectEphemeralCertificate {
    <#
    .SYNOPSIS
        A self-signed certificate in the store of the current user that is valid for -Hours (unverified: the parameters are those of the Learn sample, not seen on a live host).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateRange(1, 48)][int]$Hours)

    New-SelfSignedCertificate -CertStoreLocation 'Cert:\CurrentUser\My' -FriendlyName 'forge-connect-vault-credential' -Subject 'Forge Connect vault credential' -KeyExportPolicy Exportable -NotBefore (Get-Date).AddHours(-1) -NotAfter (Get-Date).AddHours($Hours) -KeyProtection None -KeySpec KeyExchange
}

function Export-ConnectCertificatePfx {
    <#
    .SYNOPSIS
        The certificate and its private key as a base64 PFX string in memory (the form of the Learn sample). Nothing is written to a file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Certificate)

    [System.Convert]::ToBase64String($Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx))
}

function Save-ConnectVaultCredentialFile {
    <#
    .SYNOPSIS
        Lets the Az cmdlet write the vault credential file into a folder and answers its path (unverified: -Certificate takes the base64 PFX string, as the Learn sample passes it).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$Certificate
    )

    $vault = Get-AzRecoveryServicesVault -ResourceGroupName $VaultId.Split('/')[4] -Name $VaultId.Split('/')[8] -ErrorAction Stop
    [string](Get-AzRecoveryServicesVaultSettingsFile -Backup -Vault $vault -Path $Directory -Certificate $Certificate -ErrorAction Stop)
}

function Clear-ConnectEphemeralCertificate {
    <#
    .SYNOPSIS
        Removes the certificate that has exactly this thumbprint from the store of the current user (an exact match, never a search by name).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Thumbprint)

    $wanted = $Thumbprint.ToUpperInvariant()
    if (-not $script:ThumbprintPattern.IsMatch($wanted)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A certificate thumbprint is 40 hex digits.') }
    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
    try {
        $store.Open('ReadWrite')
        foreach ($found in @($store.Certificates.Find('FindByThumbprint', $wanted, $false))) { $store.Remove($found) }
    }
    finally { $store.Dispose() }
}

# ---- the readiness of this machine to generate a vault credential ----

function Test-ConnectVaultCredentialReadiness {
    <#
    .SYNOPSIS
        The items that keep this machine from generating a vault credential for a vault, as a list of words; none when it is ready. It changes nothing.

    .DESCRIPTION
        The items: certificate-store (a Windows host whose current-user store opens), new-selfsignedcertificate (the cmdlet exists), az-recoveryservices-version (the module is installed at 2.7.0
        or later, the dependency of the Az 3.5.0 roll-up that Learn names), az-context (the Az context is on the subscription of the vault) and vault-role (the signed-in account holds a role
        that can register a certificate at the vault; unverified: which). A probe that throws counts as unmet. A vault id that is not the id of a Recovery Services vault is ConnectConfigError.

    .PARAMETER VaultId
        The Azure Resource Manager id of the Recovery Services vault.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$VaultId)

    $parts = $script:VaultIdPattern.Match([string]$VaultId)
    if (-not $parts.Success) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The vault id is not the id of a Recovery Services vault.') }
    $subscription = $parts.Groups['subscription'].Value
    $unmet = [System.Collections.Generic.List[string]]::new()
    try { if (-not (Test-ConnectCertificateStore)) { $unmet.Add('certificate-store') } } catch { $unmet.Add('certificate-store') }
    try { if (-not (Test-ConnectCommandPresent -Name 'New-SelfSignedCertificate')) { $unmet.Add('new-selfsignedcertificate') } } catch { $unmet.Add('new-selfsignedcertificate') }
    try {
        $version = Get-ConnectModuleVersion -Name 'Az.RecoveryServices'
        if ($null -eq $version -or [version]$version -lt $script:MinRecoveryServicesVersion) { $unmet.Add('az-recoveryservices-version') }
    }
    catch { $unmet.Add('az-recoveryservices-version') }
    try { if (-not [string]::Equals([string](Get-ConnectAzContextSubscription), $subscription, [System.StringComparison]::OrdinalIgnoreCase)) { $unmet.Add('az-context') } } catch { $unmet.Add('az-context') }
    try {
        $role = @(Get-ConnectVaultRoleName -VaultId $VaultId)
        if (@($role | Where-Object { $_ -in $script:CredentialRole }).Count -eq 0) { $unmet.Add('vault-role') }
    }
    catch { $unmet.Add('vault-role') }
    foreach ($item in $unmet) { $item }
}

function Invoke-ConnectGeneratedCredential {
    <#
    .SYNOPSIS
        The certificate lifecycle: an ephemeral self-signed certificate, an in-memory base64 PFX, the vault credential file that the Az cmdlet writes into the folder, and, in finally, the removal
        of the certificate by its thumbprint and the end of the PFX variable, after success, a failed download and a throw. Answers the path of the file, which must be inside the folder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][string]$Directory
    )

    $certificate = $null
    $thumbprint = $null
    $pfx = $null
    try {
        $certificate = Add-ConnectEphemeralCertificate -Hours $script:CertificateHours
        $thumbprint = ([string]$certificate.Thumbprint).ToUpperInvariant()
        $pfx = Export-ConnectCertificatePfx -Certificate $certificate
        $file = Save-ConnectVaultCredentialFile -VaultId $VaultId -Directory $Directory -Certificate $pfx
    }
    finally {
        $pfx = $null
        $certificate = $null
        if ($null -ne $thumbprint) { Clear-ConnectEphemeralCertificate -Thumbprint $thumbprint }
    }
    $full = [System.IO.Path]::GetFullPath([string]$file)
    $folder = [System.IO.Path]::GetFullPath($Directory).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($folder, [System.StringComparison]::OrdinalIgnoreCase) -or -not [System.IO.File]::Exists($full)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The vault credential file is not in the folder that was given for it.')
    }
    $full
}

# ---- the Key Vault secret ----

function Get-ConnectPackageNextQuery {
    <#
    .SYNOPSIS
        The continuation parameters of a nextLink (everything but api-version), URL-decoded; $null when the link cannot be followed. The wrapper refuses a second query parameter in -Uri.
    #>
    [CmdletBinding()]
    param([AllowNull()][string]$Link)

    $address = $null
    if (-not [uri]::TryCreate([string]$Link, [System.UriKind]::Absolute, [ref]$address) -or -not [string]::Equals($address.Scheme, 'https', [System.StringComparison]::Ordinal)) { return $null }
    $query = @{}
    foreach ($pair in $address.Query.TrimStart('?').Split('&', [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $separator = $pair.IndexOf('=')
        if ($separator -lt 1) { return $null }
        $name = [uri]::UnescapeDataString($pair.Substring(0, $separator))
        $value = [uri]::UnescapeDataString($pair.Substring($separator + 1))
        if ($name -cnotmatch '\A[$A-Za-z0-9_.-]{1,64}\z' -or $value.Length -gt 2000) { return $null }
        if (-not [string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { $query[$name] = $value }
    }
    if ($query.Count -eq 0) { return $null }
    $query
}

function Get-ConnectSecretVersion {
    <#
    .SYNOPSIS
        The versions of a secret, from their list: { State, Version[{ id, enabled, exp }] }. The answer holds attributes only, never a value. State is ok, absent, no-access, error or
        partial (a page was left unread: at most 20 pages are read).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName
    )

    $found = [System.Collections.Generic.List[object]]::new()
    $query = @{}
    $page = 0
    while ($true) {
        if ($page -ge $script:MaxPage) { return [pscustomobject]@{ State = 'partial'; Version = $found.ToArray() } }
        $page++
        $arguments = @{ State = $State; Uri = (Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName -Suffix '/versions') }
        if ($query.Count -gt 0) { $arguments['UriParameter'] = $query }
        try { $answer = Invoke-ConnectPackageRest @arguments }
        catch {
            if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
            $word = $(switch -CaseSensitive (Get-ConnectPackageFailure -ErrorRecord $_) { 'not-found' { 'absent' } 'no-access' { 'no-access' } default { 'error' } })
            return [pscustomobject]@{ State = $word; Version = $found.ToArray() }
        }
        foreach ($entry in @(Get-ConnectPackageList -Value (Get-ConnectPackageMember -InputObject $answer -Name 'value'))) {
            $attributes = Get-ConnectPackageMember -InputObject $entry -Name 'attributes'
            $enabled = Get-ConnectPackageMember -InputObject $attributes -Name 'enabled'
            $exp = Get-ConnectPackageMember -InputObject $attributes -Name 'exp'
            $found.Add([pscustomobject]@{ id = [string](Get-ConnectPackageMember -InputObject $entry -Name 'id'); enabled = ($enabled -is [bool] -and $enabled); exp = $(if ($exp -is [int] -or $exp -is [long]) { [long]$exp } else { $null }) })
        }
        $link = Get-ConnectPackageMember -InputObject $answer -Name 'nextLink'
        if ($link -isnot [string] -or $link.Length -eq 0) { return [pscustomobject]@{ State = 'ok'; Version = $found.ToArray() } }
        $query = Get-ConnectPackageNextQuery -Link $link
        if ($null -eq $query) { return [pscustomobject]@{ State = 'error'; Version = $found.ToArray() } }
    }
}

function Save-ConnectSecretWithExpiry {
    <#
    .SYNOPSIS
        One PUT that creates a new version of a secret with exp set. The answer echoes the value, so it is reduced at once to the id and the attributes.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName,
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][long]$ExpiresUnix
    )

    $answer = Invoke-ConnectPackageRest -State $State -Method PUT -Uri (Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName) -Body @{ value = $Text; attributes = @{ exp = $ExpiresUnix } }
    $attributes = Get-ConnectPackageMember -InputObject $answer -Name 'attributes'
    $reduced = [pscustomobject]@{
        Id      = [string](Get-ConnectPackageMember -InputObject $answer -Name 'id')
        Enabled = (Get-ConnectPackageMember -InputObject $attributes -Name 'enabled')
        Exp     = (Get-ConnectPackageMember -InputObject $attributes -Name 'exp')
    }
    $answer = $null
    $reduced
}

function Disable-ConnectSecretVersion {
    <#
    .SYNOPSIS
        One PATCH that sets enabled to false and exp to now on one version of a secret, given by its versioned id. Nothing is deleted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName,
        [Parameter(Mandatory)][string]$VersionId,
        [Parameter(Mandatory)][long]$NowUnix
    )

    $match = $script:SecretUriPattern.Match($VersionId)
    if (-not $match.Success -or -not [string]::Equals($match.Groups['vault'].Value, $VaultName, [System.StringComparison]::OrdinalIgnoreCase) -or -not [string]::Equals($match.Groups['secret'].Value, $SecretName, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A secret version id is not a version of the named secret.')
    }
    $uri = Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName -Suffix ('/' + $match.Groups['version'].Value)
    $null = Invoke-ConnectPackageRest -State $State -Method PATCH -Uri $uri -Body @{ attributes = @{ enabled = $false; exp = $NowUnix } }
}

# ---- the package ----

function Assert-ConnectVaultSecretName {
    <#
    .SYNOPSIS
        Throws ConnectConfigError unless the vault name and the secret name pass the rules of the Key Vault address (an empty name included).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$VaultName,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$SecretName
    )

    if ([string]::IsNullOrEmpty($VaultName) -or [string]::IsNullOrEmpty($SecretName)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A Key Vault name or a secret name is not valid.') }
    $null = Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName
}

function Read-ConnectPackagePlan {
    <#
    .SYNOPSIS
        The bytes of the install plan that goes into the package, after the checks of a reviewed plan: an existing file of at most 256 KB, UTF-8 JSON, valid against the plan schema and free of secret shapes.
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath)

    if ([string]::IsNullOrWhiteSpace($PlanPath) -or -not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan path is not an existing file.') }
    $full = [System.IO.Path]::GetFullPath($PlanPath)
    if ([System.IO.FileInfo]::new($full).Length -gt $script:MaxPlanBytes) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan file is larger than 256 KB.') }
    $bytes = [System.IO.File]::ReadAllBytes($full)
    try { $text = $script:Utf8Strict.GetString($bytes) }
    catch { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan is not UTF-8 text.') }
    try { $document = $text | ConvertFrom-Json -AsHashtable -Depth 20 }
    catch { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan is not valid JSON.') }
    if ($document -isnot [System.Collections.IDictionary]) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan is not a JSON object.') }
    if (-not (Test-ConnectSecretFree -InputObject $document).clean) { throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'The install plan holds a member or a value that has the shape of a secret.') }
    if (-not (Test-Json -Json $text -SchemaFile $script:PlanSchemaPath -ErrorAction SilentlyContinue)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan does not validate against connect-install-plan.schema.json.') }
    , $bytes
}

function Read-ConnectCredentialText {
    <#
    .SYNOPSIS
        The text of the credential file: UTF-8, a byte order mark stripped, not empty and at most 25 KiB (unverified: the limit of a secret). The text is the one value that this module holds in memory.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The credential file path is not an existing file.') }
    $full = [System.IO.Path]::GetFullPath($Path)
    if ([System.IO.FileInfo]::new($full).Length -gt $script:MaxCredentialBytes) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The credential file is larger than 25 KiB.') }
    $bytes = [System.IO.File]::ReadAllBytes($full)
    $skip = $(if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 })
    try { $text = $script:Utf8Strict.GetString($bytes, $skip, $bytes.Length - $skip) }
    catch { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The credential file is not UTF-8 text.') }
    if ($text.Trim().Length -eq 0) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The credential file is empty.') }
    $text
}

function Write-ConnectPackageFile {
    <#
    .SYNOPSIS
        Writes one file below the package folder (creating the folders above it) and records what it created, so that a package that fails can be taken apart again by exactly those paths.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Relative,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$CreatedFile,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$CreatedDirectory
    )

    $target = [System.IO.Path]::Combine($Root, $Relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
    $missing = [System.Collections.Generic.Stack[string]]::new()
    $folder = [System.IO.Path]::GetDirectoryName($target)
    while (-not [System.IO.Directory]::Exists($folder)) { $missing.Push($folder); $folder = [System.IO.Path]::GetDirectoryName($folder) }
    while ($missing.Count -gt 0) {
        $next = $missing.Pop()
        $null = [System.IO.Directory]::CreateDirectory($next)
        $CreatedDirectory.Add($next)
    }
    [System.IO.File]::WriteAllBytes($target, $Bytes)
    $CreatedFile.Add($target)
    [pscustomobject]@{ path = $Relative; sha256 = (Get-ConnectPackageHash -Bytes $Bytes); size = [long]$Bytes.Length }
}

function Get-ConnectPackageReadme {
    <#
    .SYNOPSIS
        The text of README.md: what the package is, that the credential is in Key Vault and not here, how to check it and how to end it. It holds no secret.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$PackageId,
        [Parameter(Mandatory)][string]$ExpiresAt,
        [Parameter(Mandatory)][string]$SecretUri,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName
    )

    $line = @(
        "Forge Connect install package $PackageId"
        ''
        'This folder holds the install plan that the owner reviewed (install-plan.json), the scripts and modules that apply it on a host, and package-manifest.json with the SHA-256 and the size of every file.'
        'It holds no credential. The vault credential is in an Azure Key Vault secret:'
        ''
        "  $SecretUri"
        ''
        "The package and the secret version expire at $ExpiresAt (UTC), at most 72 hours after the build. The exp attribute of a Key Vault secret is informational on the vault side: Key Vault does not refuse"
        'a read after it. What ends the credential is the revoke below, so run it as soon as the host is registered, or when the package is not used.'
        ''
        'Check the package (hashes, no secret, not expired, the secret version enabled and not expired; the value is never read) with the module of the repository, from the machine of the owner:'
        ''
        '  Import-Module ./src/scripts/dr-pipeline/lib/ConnectPackage.psm1'
        '  Test-ForgeConnectPackage -Path PACKAGE_FOLDER'
        ''
        'End the credential (every enabled version of the secret is disabled and its exp is set to now; nothing is deleted, and a second run changes nothing):'
        ''
        "  Revoke-ForgeConnectToken -KeyVaultName $VaultName -SecretName $SecretName"
        ''
        'Roles: the owner who builds and revokes the package needs the Key Vault data actions to set and to update a secret and to list its versions (for example Key Vault Secrets Officer); the host that'
        'registers reads the secret with a role that can get it (for example Key Vault Secrets User). Review the plan before anything is applied: Install-ForgeConnect.ps1 -PlanPath install-plan.json -WhatIf.'
    )
    ($line -join "`n") + "`n"
}

function Remove-ConnectBuildLeftover {
    <#
    .SYNOPSIS
        The deletions of one build, each on a path that the build created and never recursive: the credential file and the private folder and, for a build that did not complete, the files and the folders of the package, deepest first.

    .DESCRIPTION
        Answers what could not be deleted, as a list of words. It is the one function of the package that deletes a file or a folder (the closed table of deletion sites of the coherence suite lists it).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It runs in the finally block of a call that was confirmed, on the paths that the call created.')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][AllowEmptyString()][string]$GeneratedFile,
        [AllowNull()][AllowEmptyString()][string]$Directory,
        [Parameter(Mandatory)][bool]$Completed,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$CreatedFile,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$CreatedDirectory
    )

    $leftover = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrEmpty($GeneratedFile) -and [System.IO.File]::Exists($GeneratedFile)) { try { [System.IO.File]::Delete($GeneratedFile) } catch { $leftover.Add('credential file') } }
    if (-not [string]::IsNullOrEmpty($Directory) -and [System.IO.Directory]::Exists($Directory)) {
        foreach ($stray in @(Get-ChildItem -LiteralPath $Directory -Force -File)) { try { [System.IO.File]::Delete($stray.FullName) } catch { $leftover.Add('private folder file') } }
        try { [System.IO.Directory]::Delete($Directory, $false) } catch { $leftover.Add('private folder') }
    }
    if (-not $Completed) {
        foreach ($file in $CreatedFile) { if ([System.IO.File]::Exists($file)) { try { [System.IO.File]::Delete($file) } catch { $leftover.Add('package file') } } }
        for ($index = $CreatedDirectory.Count - 1; $index -ge 0; $index--) {
            if ([System.IO.Directory]::Exists($CreatedDirectory[$index])) { try { [System.IO.Directory]::Delete($CreatedDirectory[$index], $false) } catch { $leftover.Add('package folder') } }
        }
    }
    [string[]]$leftover.ToArray()
}

function New-ForgeConnectPackage {
    <#
    .SYNOPSIS
        Builds the install package: the reviewed plan and the closed list of host files in a new folder, the vault credential in a Key Vault secret that expires, a manifest and a README.

    .DESCRIPTION
        -ExpiresInHours is 1 to 72 (ConnectConfigError outside). The credential comes from a file that the owner downloaded in the portal (-CredentialFilePath), or, when this machine is ready
        (Test-ConnectVaultCredentialReadiness), from a vault credential that this call generates with an ephemeral self-signed certificate (-GenerateVaultCredential -VaultId; a vault-side write: the
        confirmation is the High ShouldProcess prompt, -WhatIf calls nothing). When the readiness check fails the call stops with ConnectConfigError naming the unmet items and the alternative, and
        writes nothing. The credential is read from the file as UTF-8 text and goes into the body of one PUT with attributes.exp; a secret name that has an enabled version that has not expired is refused.
        The file of a generated credential lives in a folder that only the current user can read and is deleted in finally; so is a package that did not complete, and its secret version is disabled.
        The files of the package other than the copies of the closed list (the plan, the manifest, the README) must be free of secret shapes (Test-ConnectSecretFree), and no file may hold the credential.

    .PARAMETER OutDir
        A folder that does not exist yet, in a folder that does.

    .PARAMETER PlanPath
        The reviewed install plan. It is copied byte for byte, so its hash stays the one that was approved.

    .PARAMETER KeyVaultName
        The vault that holds the secret.

    .PARAMETER SecretName
        The name of the secret.

    .PARAMETER CredentialFilePath
        The vault credential file that the owner downloaded. It is read and never copied, moved or deleted.

    .PARAMETER GenerateVaultCredential
        Generate the vault credential with a short-lived certificate (a vault-side write; needs -VaultId and a ready machine).

    .PARAMETER VaultId
        The Recovery Services vault of -GenerateVaultCredential.

    .PARAMETER ExpiresInHours
        1 to 72, default 72.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'CredentialFilePath', Justification = 'It is the path of a file that the owner downloaded: the credential itself never passes through a parameter.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'GenerateVaultCredential', Justification = 'The switch selects the Generate parameter set, which the body reads from ParameterSetName.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'File')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$OutDir,
        [Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$KeyVaultName,
        [Parameter(Mandatory)][AllowEmptyString()][string]$SecretName,
        [Parameter(Mandatory, ParameterSetName = 'File')][AllowEmptyString()][string]$CredentialFilePath,
        [Parameter(Mandatory, ParameterSetName = 'Generate')][switch]$GenerateVaultCredential,
        [Parameter(Mandatory, ParameterSetName = 'Generate')][AllowEmptyString()][string]$VaultId,
        [int]$ExpiresInHours = 72
    )

    if ($ExpiresInHours -lt 1 -or $ExpiresInHours -gt $script:MaxExpiryHours) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The package expires in 1 to 72 hours.') }
    Assert-ConnectVaultSecretName -VaultName $KeyVaultName -SecretName $SecretName
    if ($PSCmdlet.ParameterSetName -ceq 'Generate' -and -not $script:VaultIdPattern.IsMatch($VaultId)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The vault id is not the id of a Recovery Services vault.') }
    $planBytes = Read-ConnectPackagePlan -PlanPath $PlanPath
    if ([string]::IsNullOrWhiteSpace($OutDir)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The package folder is empty.') }
    $package = [System.IO.Path]::GetFullPath($OutDir)
    if (-not [System.IO.Directory]::Exists([System.IO.Path]::GetDirectoryName($package))) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The folder above the package folder does not exist.') }
    if ([System.IO.Directory]::Exists($package) -or [System.IO.File]::Exists($package)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The package folder exists: a package is never merged into a folder.') }
    if (-not $PSCmdlet.ShouldProcess($package, 'Build the install package and store its time-limited credential in Azure Key Vault')) { return }

    $directory = $null
    $credentialFile = $null
    $text = $null
    $secretVersion = $null
    $createdFile = [System.Collections.Generic.List[string]]::new()
    $createdDirectory = [System.Collections.Generic.List[string]]::new()
    $completed = $false
    $saved = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $state = @{ Context = $null }
    try {
        if ($PSCmdlet.ParameterSetName -ceq 'Generate') {
            $unmet = @(Test-ConnectVaultCredentialReadiness -VaultId $VaultId)
            if ($unmet.Count -gt 0) {
                throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message ('A vault credential cannot be generated on this machine; unmet: ' + ($unmet -join ', ') + '. Download the vault credential file in the portal and pass it with -CredentialFilePath.'))
            }
        }
        $directory = Initialize-ConnectPrivateDirectory
        if ($PSCmdlet.ParameterSetName -ceq 'Generate') {
            $credentialFile = Invoke-ConnectGeneratedCredential -VaultId $VaultId -Directory $directory
            $text = Read-ConnectCredentialText -Path $credentialFile
        }
        else { $text = Read-ConnectCredentialText -Path $CredentialFilePath }

        $null = [System.IO.Directory]::CreateDirectory($package)
        $createdDirectory.Add($package)
        $entry = [System.Collections.Generic.List[object]]::new()
        $entry.Add((Write-ConnectPackageFile -Root $package -Relative 'install-plan.json' -Bytes $planBytes -CreatedFile $createdFile -CreatedDirectory $createdDirectory))
        foreach ($relative in $script:PackageFile) {
            $source = [System.IO.Path]::Combine($script:SourceRoot, $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
            if (-not [System.IO.File]::Exists($source)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A file of the package list is missing from the source tree.') }
            $entry.Add((Write-ConnectPackageFile -Root $package -Relative ('src/' + $relative) -Bytes ([System.IO.File]::ReadAllBytes($source)) -CreatedFile $createdFile -CreatedDirectory $createdDirectory))
        }
        # The copies are the files of the repository, byte for byte; the credential (trimmed: a file of it ends in a line feed) must be in none of them, and a credential that is too short to tell is not searched for.
        $needle = $text.Trim()
        if ($needle.Length -ge 16) {
            foreach ($file in $createdFile) {
                if ($script:Utf8.GetString([System.IO.File]::ReadAllBytes($file)).Contains($needle, $script:Ordinal)) { throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'A file of the package holds the credential.') }
            }
        }

        $existing = Get-ConnectSecretVersion -State $state -VaultName $KeyVaultName -SecretName $SecretName
        if ($existing.State -cin @('no-access', 'error', 'partial')) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The versions of the secret could not be read, so it cannot be told whether a live credential is in it.') }
        $now = [DateTimeOffset]::UtcNow
        if (@($existing.Version | Where-Object { $_.enabled -and ($null -eq $_.exp -or $_.exp -gt $now.ToUnixTimeSeconds()) }).Count -gt 0) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The secret has an enabled version that has not expired: revoke it with Revoke-ForgeConnectToken first.')
        }
        $expires = $now.AddHours($ExpiresInHours)
        # The wrapper writes the request body to a temporary file; for the length of the PUT the temp folder is the private folder that is deleted below.
        try {
            $env:TMP = $directory
            $env:TEMP = $directory
            $env:TMPDIR = $directory
            $put = Save-ConnectSecretWithExpiry -State $state -VaultName $KeyVaultName -SecretName $SecretName -Text $text -ExpiresUnix $expires.ToUnixTimeSeconds()
        }
        finally {
            foreach ($name in $saved.Keys) { [System.Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
        $secretVersion = $put.Id
        if (-not $script:SecretUriPattern.IsMatch($secretVersion)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'Key Vault did not answer the versioned id of the new secret: a version may be live, so run Revoke-ForgeConnectToken for this secret name.') }
        $text = $null

        $packageId = 'pkg-{0}-{1}' -f $now.UtcDateTime.ToString('yyyyMMddHHmmss', $script:Invariant), ([System.Security.Cryptography.RandomNumberGenerator]::GetInt32(0, 65536)).ToString('x4', $script:Invariant)
        $created = ConvertTo-ConnectPackageTime -Value $now.UtcDateTime
        $expiresAt = ConvertTo-ConnectPackageTime -Value $expires.UtcDateTime
        $readme = Get-ConnectPackageReadme -PackageId $packageId -ExpiresAt $expiresAt -SecretUri $secretVersion -VaultName $KeyVaultName -SecretName $SecretName
        $entry.Add((Write-ConnectPackageFile -Root $package -Relative 'README.md' -Bytes $script:Utf8.GetBytes($readme) -CreatedFile $createdFile -CreatedDirectory $createdDirectory))
        $byPath = @{}
        foreach ($item in $entry) { $byPath[[string]$item.path] = $item }
        $ordered = [string[]]@($byPath.Keys)
        [array]::Sort($ordered, [System.StringComparer]::Ordinal)
        $manifest = [ordered]@{
            packageId     = $packageId
            createdAt     = $created
            expiresAt     = $expiresAt
            files         = @($ordered | ForEach-Object { [ordered]@{ path = $byPath[$_].path; sha256 = $byPath[$_].sha256; size = $byPath[$_].size } })
            credentialRef = [ordered]@{ secretUri = $secretVersion; expiresAt = $expiresAt }
        }
        $manifestText = (ConvertTo-Json -InputObject $manifest -Depth 6) + "`n"
        if (-not (Test-Json -Json $manifestText -SchemaFile $script:ManifestSchemaPath -ErrorAction SilentlyContinue)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The package manifest does not validate against its schema.') }
        $null = Write-ConnectPackageFile -Root $package -Relative 'package-manifest.json' -Bytes $script:Utf8.GetBytes($manifestText) -CreatedFile $createdFile -CreatedDirectory $createdDirectory
        foreach ($relative in @('install-plan.json', 'README.md', 'package-manifest.json')) {
            $content = $script:Utf8.GetString([System.IO.File]::ReadAllBytes([System.IO.Path]::Combine($package, $relative)))
            if (-not (Test-ConnectSecretFree -InputObject $content).clean) { throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'A file of the package has the shape of a secret.') }
        }
        $completed = $true
        [pscustomobject][ordered]@{
            packageId     = $packageId
            packagePath   = $package
            manifestPath  = [System.IO.Path]::Combine($package, 'package-manifest.json')
            expiresAt     = $expiresAt
            credentialRef = [pscustomobject][ordered]@{ secretUri = $secretVersion; expiresAt = $expiresAt }
            fileCount     = $entry.Count + 1
        }
    }
    finally {
        $text = $null
        $leftover = [System.Collections.Generic.List[string]]::new()
        foreach ($item in @(Remove-ConnectBuildLeftover -GeneratedFile $credentialFile -Directory $directory -Completed $completed -CreatedFile $createdFile -CreatedDirectory $createdDirectory)) { $leftover.Add($item) }
        if (-not $completed -and $null -ne $secretVersion) {
            try { Disable-ConnectSecretVersion -State $state -VaultName $KeyVaultName -SecretName $SecretName -VersionId $secretVersion -NowUnix ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) } catch { $leftover.Add('secret version') }
        }
        if ($leftover.Count -gt 0) { Write-Warning ('The call left behind: ' + (($leftover | Sort-Object -Unique) -join ', ') + '.') }
    }
}

function Get-ConnectPackageManifestTime {
    <#
    .SYNOPSIS
        The semantic time contract of a manifest that passed its schema, as { Ok, Reason, CreatedAt, ExpiresAt }.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ManifestText)

    try {
        $document = [System.Text.Json.JsonDocument]::Parse($ManifestText)
        try {
            $createdText = $document.RootElement.GetProperty('createdAt').GetString()
            $expiresText = $document.RootElement.GetProperty('expiresAt').GetString()
            $credentialExpiresText = $document.RootElement.GetProperty('credentialRef').GetProperty('expiresAt').GetString()
        }
        finally { $document.Dispose() }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'manifest timestamps could not be read'; CreatedAt = $null; ExpiresAt = $null }
    }

    $created = [DateTimeOffset]::MinValue
    $expires = [DateTimeOffset]::MinValue
    $credentialExpires = [DateTimeOffset]::MinValue
    $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    $format = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    if (-not [DateTimeOffset]::TryParseExact($createdText, $format, $script:Invariant, $style, [ref]$created) -or
        -not [DateTimeOffset]::TryParseExact($expiresText, $format, $script:Invariant, $style, [ref]$expires) -or
        -not [DateTimeOffset]::TryParseExact($credentialExpiresText, $format, $script:Invariant, $style, [ref]$credentialExpires)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'manifest timestamps are invalid'; CreatedAt = $null; ExpiresAt = $null }
    }
    $lifetime = $expires - $created
    if ($lifetime -lt [timespan]::FromHours(1) -or $lifetime -gt [timespan]::FromHours($script:MaxExpiryHours)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'manifest lifetime is outside 1 to 72 hours'; CreatedAt = $null; ExpiresAt = $null }
    }
    if ($expires -ne $credentialExpires) {
        return [pscustomobject]@{ Ok = $false; Reason = 'credential expiry differs from package expiry'; CreatedAt = $null; ExpiresAt = $null }
    }
    [pscustomobject]@{ Ok = $true; Reason = ''; CreatedAt = $created; ExpiresAt = $expires }
}

function Test-ForgeConnectPackage {
    <#
    .SYNOPSIS
        The check of a package folder: { packageId, checks[{id, state, reason}], overall }. The value of the credential is never read.

    .DESCRIPTION
        manifest-schema (the manifest is valid, including its UTC times and 1-to-72-hour lifetime), file-hashes (the exact 17-path closure has every hash and size and no other file is there), secret-free (the plan, the README and the manifest have no secret
        shape: the copies of the closed list are known by their hashes), not-expired (expiresAt is in the future) and credential-secret (the version in credentialRef is enabled and its exp is in the future,
        read from the list of versions: attributes only). An unreadable secret is unavailable(key-access). overall is fail, else incomplete, else pass.

    .PARAMETER Path
        The package folder.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not [System.IO.Directory]::Exists([System.IO.Path]::GetFullPath($Path))) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The package path is not an existing folder.') }
    $root = [System.IO.Path]::GetFullPath($Path)
    $manifestFile = [System.IO.Path]::Combine($root, 'package-manifest.json')
    $check = [System.Collections.Generic.List[object]]::new()
    $manifest = $null
    $manifestTime = $null
    $manifestReason = ''
    if (-not [System.IO.File]::Exists($manifestFile)) { $manifestReason = 'the manifest is missing' }
    else {
        $manifestText = $script:Utf8.GetString([System.IO.File]::ReadAllBytes($manifestFile))
        if (-not (Test-Json -Json $manifestText -SchemaFile $script:ManifestSchemaPath -ErrorAction SilentlyContinue)) { $manifestReason = 'the manifest does not validate against its schema' }
        else {
            $manifestTime = Get-ConnectPackageManifestTime -ManifestText $manifestText
            if (-not $manifestTime.Ok) { $manifestReason = $manifestTime.Reason }
            else { $manifest = $manifestText | ConvertFrom-Json -AsHashtable -Depth 10 }
        }
    }
    if ($null -eq $manifest) {
        $check.Add((New-ConnectCheck -Id 'manifest-schema' -State fail -Reason $manifestReason))
        foreach ($id in 'file-hashes', 'not-expired', 'credential-secret') { $check.Add((New-ConnectCheck -Id $id -State unavailable -Reason 'manifest-invalid')) }
    }
    else {
        $check.Add((New-ConnectCheck -Id 'manifest-schema' -State pass -Reason ''))
        $listed = @($manifest['files'])
        $problem = [System.Collections.Generic.List[string]]::new()
        $listedPath = @($listed | ForEach-Object { [string]$_['path'] })
        $listedSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$listedPath, [System.StringComparer]::Ordinal)
        $expectedPath = @(Get-ConnectPackageManifestPath | Sort-Object -CaseSensitive)
        $expectedSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$expectedPath, [System.StringComparer]::Ordinal)
        foreach ($expected in $expectedPath) {
            if (-not $listedSet.Contains($expected)) { $problem.Add('missing manifest entry: ' + $expected) }
        }
        foreach ($duplicate in @($listedPath | Group-Object | Where-Object { $_.Count -gt 1 })) { $problem.Add('duplicate manifest entry: ' + $duplicate.Name) }
        foreach ($listedName in @($listedPath | Sort-Object -Unique -CaseSensitive)) {
            if (-not $expectedSet.Contains($listedName)) { $problem.Add('unexpected manifest entry: ' + $listedName) }
        }
        foreach ($item in $listed) {
            $file = [System.IO.Path]::Combine($root, ([string]$item['path']).Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
            if (-not [System.IO.File]::Exists($file)) { $problem.Add('missing: ' + $item['path']); continue }
            $bytes = [System.IO.File]::ReadAllBytes($file)
            if ($bytes.Length -ne [long]$item['size'] -or -not [string]::Equals((Get-ConnectPackageHash -Bytes $bytes), [string]$item['sha256'], $script:Ordinal)) { $problem.Add('changed: ' + $item['path']) }
        }
        $names = $listedPath + @('package-manifest.json')
        foreach ($onDisk in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)) {
            $relative = [System.IO.Path]::GetRelativePath($root, $onDisk.FullName).Replace('\', '/')
            if ($relative -cnotin $names) { $problem.Add('unlisted: ' + $relative) }
        }
        $hashProblem = @($problem)
        $check.Add($(if ($hashProblem.Count -eq 0) { New-ConnectCheck -Id 'file-hashes' -State pass -Reason '' } else { New-ConnectCheck -Id 'file-hashes' -State fail -Reason ($hashProblem -join '; ') }))
    }
    $secretProblem = [System.Collections.Generic.List[string]]::new()
    foreach ($relative in 'install-plan.json', 'README.md', 'package-manifest.json') {
        $file = [System.IO.Path]::Combine($root, $relative)
        if ([System.IO.File]::Exists($file) -and -not (Test-ConnectSecretFree -InputObject $script:Utf8.GetString([System.IO.File]::ReadAllBytes($file))).clean) { $secretProblem.Add($relative) }
    }
    $check.Add($(if ($secretProblem.Count -eq 0) { New-ConnectCheck -Id 'secret-free' -State pass -Reason '' } else { New-ConnectCheck -Id 'secret-free' -State fail -Reason ('a secret shape is in: ' + ($secretProblem -join ', ')) }))
    if ($null -ne $manifest) {
        $check.Add($(if ($manifestTime.ExpiresAt -gt [DateTimeOffset]::UtcNow) { New-ConnectCheck -Id 'not-expired' -State pass -Reason '' } else { New-ConnectCheck -Id 'not-expired' -State fail -Reason 'expired' }))
        $reference = $script:SecretUriPattern.Match([string]$manifest['credentialRef']['secretUri'])
        $found = Get-ConnectSecretVersion -State @{ Context = $null } -VaultName $reference.Groups['vault'].Value -SecretName $reference.Groups['secret'].Value
        if ($found.State -ceq 'no-access') { $check.Add((New-ConnectCheck -Id 'credential-secret' -State unavailable -Reason 'key-access')) }
        elseif ($found.State -cin @('error', 'partial')) { $check.Add((New-ConnectCheck -Id 'credential-secret' -State unavailable -Reason 'engine-error')) }
        else {
            $version = @($found.Version | Where-Object { [string]::Equals($_.id, [string]$manifest['credentialRef']['secretUri'], [System.StringComparison]::OrdinalIgnoreCase) })
            if ($found.State -ceq 'absent' -or $version.Count -eq 0) { $check.Add((New-ConnectCheck -Id 'credential-secret' -State fail -Reason 'credential-missing')) }
            elseif (-not $version[0].enabled) { $check.Add((New-ConnectCheck -Id 'credential-secret' -State fail -Reason 'credential-disabled')) }
            elseif ($null -eq $version[0].exp -or $version[0].exp -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { $check.Add((New-ConnectCheck -Id 'credential-secret' -State fail -Reason 'credential-expired')) }
            elseif ([long]$version[0].exp -ne $manifestTime.ExpiresAt.ToUnixTimeSeconds()) { $check.Add((New-ConnectCheck -Id 'credential-secret' -State fail -Reason 'credential-expiry-mismatch')) }
            else { $check.Add((New-ConnectCheck -Id 'credential-secret' -State pass -Reason '')) }
        }
    }
    $rows = [object[]]$check.ToArray()
    $overall = 'pass'
    if (@($rows | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { $overall = 'incomplete' }
    if (@($rows | Where-Object { $_.state -ceq 'fail' }).Count -gt 0) { $overall = 'fail' }
    [pscustomobject][ordered]@{ packageId = $(if ($null -ne $manifest) { [string]$manifest['packageId'] } else { '' }); checks = $rows; overall = $overall }
}

function Revoke-ForgeConnectToken {
    <#
    .SYNOPSIS
        Ends the credential of a package: every enabled version of the secret gets enabled false and exp now. Idempotent, and nothing is deleted.

    .DESCRIPTION
        Answers { secretName, versionsRevoked, state }: revoked (this call disabled at least one version), already-revoked (versions exist and none is enabled), absent (the secret is not there) or
        unavailable (the versions could not be read in full: whatever was read and was enabled has been disabled, and the call can be repeated). The secret and its versions stay.

    .PARAMETER KeyVaultName
        The vault that holds the secret.

    .PARAMETER SecretName
        The name of the secret.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$KeyVaultName,
        [Parameter(Mandatory)][AllowEmptyString()][string]$SecretName
    )

    Assert-ConnectVaultSecretName -VaultName $KeyVaultName -SecretName $SecretName
    if (-not $PSCmdlet.ShouldProcess($SecretName, 'Disable every enabled version of the secret and set its expiry to now')) { return }
    $state = @{ Context = $null }
    $found = Get-ConnectSecretVersion -State $state -VaultName $KeyVaultName -SecretName $SecretName
    if ($found.State -ceq 'absent') { return [pscustomobject][ordered]@{ secretName = $SecretName; versionsRevoked = 0; state = 'absent' } }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $revoked = 0
    foreach ($version in @($found.Version | Where-Object { $_.enabled })) {
        Disable-ConnectSecretVersion -State $state -VaultName $KeyVaultName -SecretName $SecretName -VersionId $version.id -NowUnix $now
        $revoked++
    }
    $outcome = 'already-revoked'
    if ($found.State -cne 'ok') { $outcome = 'unavailable' }
    elseif ($revoked -gt 0) { $outcome = 'revoked' }
    [pscustomobject][ordered]@{ secretName = $SecretName; versionsRevoked = $revoked; state = $outcome }
}

Export-ModuleMember -Function New-ForgeConnectPackage, Test-ForgeConnectPackage, Revoke-ForgeConnectToken, Test-ConnectVaultCredentialReadiness
