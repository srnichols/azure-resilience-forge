#Requires -Version 7.4

<#
.SYNOPSIS
    Install and verify automation of Forge Connect Tier A: a reviewed, hashed install plan, an apply that needs the matching hash,
    and a verification that cannot default to pass.

.DESCRIPTION
    Four exported functions:

      New-ConnectInstallPlan   writes the plan as canonical JSON (stable key order, UTF-8 without a byte order mark, LF) from a recommendation and the
                               non-secret options, and answers its path, id and SHA-256
      Get-ConnectPlanHash      the lowercase SHA-256 of the bytes of a plan file
      Invoke-ConnectInstall    -WhatIf lists each step and makes no call; an apply needs -ApprovedPlanSha256 to equal the hash of the file; every step
                               runs its pre-check first, a satisfied step is skip-satisfied, a run stops at the first step that fails or is blocked, and
                               -RunsOn host or control runs only that side and reports the other steps deferred
      Test-ConnectInstall      a ConnectVerificationReport whose checks come from New-ConnectCheck; a probe that cannot run is unavailable and never pass

    Nothing here stores or prints a secret. The plan holds only non-secret options. The Key Vault passphrase and the vault credential are read into secure
    strings and released in finally; the one transient file, the vault credential file of mars-register, lies in a directory that only the current user can
    read and is deleted by its exact path in the finally of the call that wrote it. The Security PIN of mars-encrypt is typed by the owner at a masked
    prompt and is never a parameter. No function of this module has a PIN or passphrase parameter.

    Every effect on the machine or on Azure sits behind one small private function, so that a test mocks it and no test installs anything: Invoke-ConnectNative
    (azcmagent, the installer and the az extension command), Get-ConnectSignedInSubscription (the one az account show), Get-ConnectInstallerSignature,
    Get-ConnectMarsState, Invoke-ConnectMarsRegistration, Invoke-ConnectMarsEncryption, Read-ConnectOwnerEntry, Test-ConnectOwnerPresent and Invoke-ConnectRest
    (Invoke-ScanAzRest with a context that New-StageContext builds at the first call and never before: not under -WhatIf, not before a refusal).

    A typed error is a terminating ErrorRecord whose FullyQualifiedErrorId is its name: ConnectConfigError, ConnectApprovalError and
    ConnectSecretError. No message holds an id, a host name, a path or a secret.

    The names read from azcmagent, MARS, Arc machine responses and Key Vault are held in named constants so a reviewed
    public change remains local. The installer is built and tested offline, not yet validated against a live host.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common or Resolve-TwinContext in StageOrchestrator keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageOrchestrator.psm1')

$script:Ordinal = [System.StringComparison]::Ordinal
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:CaseSensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:PlanSchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'connect-install-plan.schema.json'
$script:ReportSchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'connect-verification-report.schema.json'
$script:MaxPlanBytes = 262144
$script:HashPattern = [regex]::new('^[0-9a-f]{64}\z', $script:CaseSensitive)
$script:GuidPattern = [regex]::new('^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z', $script:CaseSensitive)
$script:AllZeroGuid = '00000000-0000-0000-0000-000000000000'
$script:SecretOptionName = [regex]::new('secret|password|passwd|pwd|passphrase|token|pin$|key$|credential|certificate', ([System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase))
$script:NonPrintable = [regex]::new('[^ -~]', $script:CaseSensitive)

$script:KeyVaultDnsSuffix = 'vault.azure.net'
$script:KeyVaultResource = 'https://vault.azure.net'
# Members read from azcmagent output.
$script:AgentStatusMember = 'status'
$script:AgentConnectedWord = 'Connected'
$script:AgentReachableMember = 'reachable'
# Member and registry names read from Arc and MARS host state.
$script:MachineGatewayMember = 'gatewayResourceId'
$script:MarsServiceName = 'OBEngine'
$script:MarsRegistryPath = 'HKLM:\SOFTWARE\Microsoft\Windows Azure Backup\Config'
$script:MarsRegistryValue = 'ResourceId'
$script:MarsEncryptionMember = 'EncryptionPassphrase'
# The registry value that identifies Windows Server Core.
$script:WindowsVersionRegistryPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$script:InstallationTypeValue = 'InstallationType'
$script:ServerCoreWord = 'Server Core'
$script:GatewayPollMax = 36
$script:GatewayPollSeconds = 10
$script:PassphraseLength = 32
$script:PassphraseAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_.+=@#%'

# The non-secret options of a plan, in the order that the canonical file writes them.
$script:OptionOrder = @('authMethod', 'subscriptionId', 'tenantId', 'resourceGroup', 'location', 'gatewayName', 'machineName', 'keyVaultName', 'credentialSecretName', 'encryptionSecretName', 'installerPath', 'installerSigner')
$script:StepKey = @('id', 'kind', 'runsOn', 'precondition', 'status', 'whatIf')

# The one input of New-ConnectInstallPlan that is not an option of the plan: the discovery report checks (connectivity.checks[]), from which the builder reads the provider
# registrations. It is never written to the plan file. A namespace becomes the slug of its check id by one rule: lower case, each run of characters other than a letter or a digit one dash.
$script:DiscoveryChecksOption = 'discoveryChecks'
$script:ProviderSlugRun = [regex]::new('[^a-z0-9]+', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# One row for each step id: the kind and venue, required options, provider namespaces, pre-condition and effect. The table is the closed install-step contract.
$script:StepDefinition = @(
    [pscustomobject]@{ Id = 'provider-register'; Kind = 'manual-guided'; RunsOn = 'control'; Require = [string[]]@(); Namespace = [string[]]@(); Precondition = 'a resource provider that the plan needs is not registered'; WhatIf = 'Register the resource providers that the plan needs in the subscription (manual: the portal or az provider register)' }
    [pscustomobject]@{ Id = 'arc-onboard'; Kind = 'automated'; RunsOn = 'host'; Require = [string[]]@('subscriptionId', 'tenantId', 'resourceGroup', 'location'); Namespace = [string[]]@('Microsoft.HybridCompute'); Precondition = 'arc.state is absent or disconnected'; WhatIf = 'azcmagent connect on the host with a device code or the Azure CLI sign-in of the host; no secret is stored' }
    [pscustomobject]@{ Id = 'arc-gateway-create'; Kind = 'automated'; RunsOn = 'control'; Require = [string[]]@('gatewayName', 'resourceGroup', 'location'); Namespace = [string[]]@('Microsoft.HybridCompute'); Precondition = 'required endpoints are blocked and no gateway exists'; WhatIf = 'Create the Arc gateway resource through the Azure REST API and wait for a terminal state' }
    [pscustomobject]@{ Id = 'arc-gateway-attach'; Kind = 'automated'; RunsOn = 'control'; Require = [string[]]@('gatewayName', 'resourceGroup', 'machineName'); Namespace = [string[]]@('Microsoft.HybridCompute'); Precondition = 'the machine is connected and the gateway exists'; WhatIf = 'Attach the connected machine to the Arc gateway (az arcgateway settings update); agent 1.50 and earlier also need azcmagent config set connection.type gateway on the host' }
    [pscustomobject]@{ Id = 'connectivity-validate'; Kind = 'automated'; RunsOn = 'host'; Require = [string[]]@(); Namespace = [string[]]@('Microsoft.HybridCompute'); Precondition = 'an Arc step is in the plan'; WhatIf = 'azcmagent check on the host: every required endpoint must be reachable' }
    [pscustomobject]@{ Id = 'mars-install'; Kind = 'automated'; RunsOn = 'host'; Require = [string[]]@('installerPath', 'installerSigner'); Namespace = [string[]]@('Microsoft.RecoveryServices'); Precondition = 'a Windows host that is not Server Core and has no MARS agent'; WhatIf = 'Run the Azure Recovery Services agent installer from the supplied path after checking its Authenticode signer' }
    [pscustomobject]@{ Id = 'mars-register'; Kind = 'automated'; RunsOn = 'host'; Require = [string[]]@('keyVaultName', 'credentialSecretName', 'encryptionSecretName'); Namespace = [string[]]@('Microsoft.RecoveryServices'); Precondition = 'the MARS agent is installed and not registered to the vault'; WhatIf = 'Store a generated passphrase in Key Vault, then register the machine with the vault using the credential secret from Key Vault; the transient credential file is deleted at once' }
    [pscustomobject]@{ Id = 'mars-encrypt'; Kind = 'manual-guided'; RunsOn = 'host'; Require = [string[]]@('keyVaultName', 'encryptionSecretName'); Namespace = [string[]]@('Microsoft.RecoveryServices'); Precondition = 'mars-register is done'; WhatIf = 'The owner at the host types the portal-generated Security PIN at a masked prompt; the passphrase is read from Key Vault; nothing is stored' }
    [pscustomobject]@{ Id = 'mars-policy'; Kind = 'manual-guided'; RunsOn = 'host'; Require = [string[]]@(); Namespace = [string[]]@('Microsoft.RecoveryServices'); Precondition = 'the machine is registered to the vault'; WhatIf = 'Configure the backup policy in the MARS console or with Set-OBPolicy (manual)' }
    [pscustomobject]@{ Id = 'mabs-protect'; Kind = 'manual-guided'; RunsOn = 'host'; Require = [string[]]@(); Namespace = [string[]]@(); Precondition = 'a Hyper-V or VMware source (optional)'; WhatIf = 'Optional: add a protection group on the MABS v4 server for the source (manual)' }
    [pscustomobject]@{ Id = 'defender-review'; Kind = 'manual-guided'; RunsOn = 'control'; Require = [string[]]@(); Namespace = [string[]]@('Microsoft.Security'); Precondition = 'Defender for Servers is not enabled'; WhatIf = 'Review the Defender for Servers plan in the portal (manual); nothing here enables it' }
)
$script:StepById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
foreach ($definition in $script:StepDefinition) { $script:StepById[$definition.Id] = $definition }

# ---- small readers ----

function Get-ConnectMember {
    <#
    .SYNOPSIS
        One member of a dictionary or an object by name, or $null when it is absent (strict mode throws on a missing member, so every read goes through here).
    #>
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

function Get-ConnectItem {
    <#
    .SYNOPSIS
        The items of a list member, one at a time (a caller wraps the call in @()): one item for a single value, a string or a dictionary, and none for $null.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return }
    if ($Value -is [string] -or $Value -is [System.Collections.IDictionary] -or $Value -isnot [System.Collections.IEnumerable]) { $Value; return }
    foreach ($item in $Value) { $item }
}

function Test-ConnectSameText {
    <#
    .SYNOPSIS
        Whether two values are the same text, compared ordinally and only when both are strings (a culture compare lets an invisible character through).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    $Left -is [string] -and $Right -is [string] -and [string]::Equals([string]$Left, [string]$Right, $script:Ordinal)
}

function ConvertTo-ConnectJsonString {
    <#
    .SYNOPSIS
        A JSON string literal for a text: quote and backslash escaped, every control character and every character above ~ written as a \u escape, so the file is ASCII.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $builder = [System.Text.StringBuilder]::new($Text.Length + 2)
    [void]$builder.Append('"')
    foreach ($character in $Text.ToCharArray()) {
        if ($character -ceq '"') { [void]$builder.Append('\"') }
        elseif ($character -ceq '\') { [void]$builder.Append('\\') }
        elseif ([int]$character -lt 32 -or [int]$character -gt 126) { [void]$builder.Append('\u').Append(([int]$character).ToString('x4', $script:Invariant)) }
        else { [void]$builder.Append($character) }
    }
    [void]$builder.Append('"')
    $builder.ToString()
}

function ConvertTo-ConnectCanonicalJson {
    <#
    .SYNOPSIS
        The canonical text of a plan: fixed key order, two-space indent, LF line ends, one final line feed, ASCII only.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Plan)

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "schemaVersion": ' + (ConvertTo-ConnectJsonString -Text ([string]$Plan['schemaVersion'])) + ',')
    $lines.Add('  "planId": ' + (ConvertTo-ConnectJsonString -Text ([string]$Plan['planId'])) + ',')
    $lines.Add('  "tier": ' + (ConvertTo-ConnectJsonString -Text ([string]$Plan['tier'])) + ',')
    $option = $Plan['options']
    if ($null -ne $option -and $option.Count -gt 0) {
        $lines.Add('  "options": {')
        $name = @($script:OptionOrder | Where-Object { $option.Contains($_) })
        for ($index = 0; $index -lt $name.Count; $index++) {
            $comma = if ($index -lt $name.Count - 1) { ',' } else { '' }
            $lines.Add('    ' + (ConvertTo-ConnectJsonString -Text $name[$index]) + ': ' + (ConvertTo-ConnectJsonString -Text ([string]$option[$name[$index]])) + $comma)
        }
        $lines.Add('  },')
    }
    $lines.Add('  "steps": [')
    $step = @($Plan['steps'])
    for ($index = 0; $index -lt $step.Count; $index++) {
        $lines.Add('    {')
        for ($keyIndex = 0; $keyIndex -lt $script:StepKey.Count; $keyIndex++) {
            $key = $script:StepKey[$keyIndex]
            $comma = if ($keyIndex -lt $script:StepKey.Count - 1) { ',' } else { '' }
            $lines.Add('      ' + (ConvertTo-ConnectJsonString -Text $key) + ': ' + (ConvertTo-ConnectJsonString -Text ([string]$step[$index][$key])) + $comma)
        }
        $lines.Add($(if ($index -lt $step.Count - 1) { '    },' } else { '    }' }))
    }
    $lines.Add('  ]')
    $lines.Add('}')
    ($lines -join "`n") + "`n"
}

function ConvertTo-ConnectPlainText {
    <#
    .SYNOPSIS
        A text that is safe in a plan: control characters and secrets removed, query strings stripped, cut to 300, and every character outside printable ASCII replaced by a question mark.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string]) { return '' }
    $script:NonPrintable.Replace((ConvertTo-ConnectBoundedText -Text $Value -MaxChars 300), '?').Trim()
}

# ---- the plan ----

function Test-ConnectPlanOptionName {
    <#
    .SYNOPSIS
        Throws the typed error for an option that the plan does not know: ConnectSecretError when its name reads as a secret, ConnectConfigError otherwise.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Name, [switch]$AllowProviderInput)

    foreach ($candidate in $Name) {
        if ($AllowProviderInput -and (Test-ConnectSameText $candidate $script:DiscoveryChecksOption)) { continue }
        if (@($script:OptionOrder | Where-Object { Test-ConnectSameText $_ $candidate }).Count -gt 0) { continue }
        if ($script:SecretOptionName.IsMatch($candidate)) {
            throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'An option is named like a secret. The plan carries non-secret options only; no service-principal secret, token, passphrase or PIN is accepted.')
        }
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'An option is not one that the install plan knows.')
    }
}

function Get-ConnectNotRegisteredNamespace {
    <#
    .SYNOPSIS
        The namespaces, among those given, that the checks of a discovery report show as not registered.

    .DESCRIPTION
        The report has no member for the registration state of a provider. It holds the check provider-<slug of the namespace> (Microsoft.HybridCompute is provider-microsoft-hybridcompute),
        and a reader takes the state from it: fail with the reason not-registered is a provider that is not registered; registering and unregistering, a pass and an unavailable check are
        not. Nothing else of the report is read. The state, the reason and the id are compared as written, and an item that is not a dictionary or an object counts for nothing.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][object]$Check,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Namespace
    )

    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @(Get-ConnectItem -Value $Check)) {
        if (-not (Test-ConnectSameText (Get-ConnectMember -InputObject $item -Name 'state') 'fail')) { continue }
        if (-not (Test-ConnectSameText (Get-ConnectMember -InputObject $item -Name 'reason') 'not-registered')) { continue }
        $id = Get-ConnectMember -InputObject $item -Name 'id'
        foreach ($name in $Namespace) {
            if (Test-ConnectSameText $id ('provider-' + $script:ProviderSlugRun.Replace($name.ToLowerInvariant(), '-').Trim('-'))) { [void]$found.Add($name) }
        }
    }
    [string[]]@($Namespace | Where-Object { $found.Contains($_) })
}

function Assert-ConnectInstallPlanObject {
    <#
    .SYNOPSIS
        Throws unless a plan document is secret-free (ConnectSecretError), valid against the schema and without a repeated step id (ConnectConfigError).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][AllowNull()][object]$Document
    )

    if ($null -eq $Document -or $Document -isnot [System.Collections.IDictionary]) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan is not a JSON object.')
    }
    if (-not (Test-ConnectSecretFree -InputObject $Document).clean) {
        throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'The install plan holds a member or a value that has the shape of a secret.')
    }
    if (-not (Test-Json -Json $Text -SchemaFile $script:PlanSchemaPath -ErrorAction SilentlyContinue)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan does not validate against connect-install-plan.schema.json.')
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($step in (Get-ConnectItem -Value $Document['steps'])) {
        if (-not $seen.Add([string](Get-ConnectMember -InputObject $step -Name 'id'))) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan names a step twice.')
        }
    }
}

function Read-ConnectInstallPlan {
    <#
    .SYNOPSIS
        Reads a plan file: its bytes, its hash, its document. Throws ConnectConfigError for a path that is not a file or a file that is too large or is not JSON,
        ConnectSecretError for a plan that holds a secret and ConnectConfigError for a plan that breaks the schema.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath)

    if ([string]::IsNullOrWhiteSpace($PlanPath) -or -not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan path is not an existing file.')
    }
    $full = [System.IO.Path]::GetFullPath($PlanPath)
    if (([System.IO.FileInfo]::new($full)).Length -gt $script:MaxPlanBytes) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan file is larger than 256 KB.')
    }
    $bytes = [System.IO.File]::ReadAllBytes($full)
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    try { $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes) }
    catch { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan is not UTF-8 text.') }
    try { $document = $text | ConvertFrom-Json -AsHashtable -Depth 20 }
    catch { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan is not valid JSON.') }
    Assert-ConnectInstallPlanObject -Text $text -Document $document
    [pscustomobject]@{ Path = $full; Sha256 = $hash; Document = $document }
}

function Get-ConnectPlanHash {
    <#
    .SYNOPSIS
        The lowercase SHA-256 of the bytes of a plan file: the hash that an apply must be approved with.

    .PARAMETER PlanPath
        An existing file; anything else is ConnectConfigError.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath)

    if ([string]::IsNullOrWhiteSpace($PlanPath) -or -not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan path is not an existing file.')
    }
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.IO.File]::ReadAllBytes([System.IO.Path]::GetFullPath($PlanPath)))).ToLowerInvariant()
}

function Get-ConnectMissingOption {
    <#
    .SYNOPSIS
        The names of the options that a step needs and the plan does not have.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Definition,
        [AllowNull()][object]$Option
    )

    [string[]]@($Definition.Require | Where-Object { [string]::IsNullOrEmpty([string](Get-ConnectMember -InputObject $Option -Name $_)) })
}

function New-ConnectInstallPlan {
    <#
    .SYNOPSIS
        Writes the install plan for a recommendation, as canonical JSON, and answers its path, id and hash.

    .DESCRIPTION
        The recommendation is Get-ConnectRecommendation's answer (tier, partnerRequired, steps[{id, kind, runsOn, why, prerequisite, maturity}]); a partner key
        in it is never read and never echoed. Refused with ConnectConfigError: a tier other than A, a partner that is required, no step, a step id that the
        plan does not know, a step twice, a preview step, a kind or a venue that the id does not allow (an automated mars-encrypt, mars-encrypt on the control
        side), an option that the plan does not know and a plan that does not validate. An option named like a secret is ConnectSecretError. A step whose options
        are missing is written blocked with reason customer-config. -Options.discoveryChecks (the connectivity.checks[] of a discovery report) is read for
        the provider registrations: a check provider-<slug of a namespace> that is fail with the reason not-registered, for a namespace that a step of the plan needs, adds
        the manual step provider-register in front. Nothing else of the checks is read and none of them is written to the plan. The file is never replaced.

    .PARAMETER Recommendation
        A dictionary or an object.

    .PARAMETER Options
        The non-secret options of the plan, and discoveryChecks (the checks of the discovery report, which no plan file holds).

    .PARAMETER PlanPath
        Where to write the plan: a path that does not exist yet, in a folder that does.

    .PARAMETER PlanId
        plan-<yyyyMMdd>-<4 digits> by default.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Recommendation,
        [AllowNull()][hashtable]$Options = @{},
        [Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath,
        [string]$PlanId
    )

    if ($null -eq $Options) { $Options = @{} }
    Test-ConnectPlanOptionName -Name @($Options.Keys | ForEach-Object { [string]$_ }) -AllowProviderInput
    if (-not (Test-ConnectSameText (Get-ConnectMember -InputObject $Recommendation -Name 'tier') 'A')) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The recommendation is not for Tier A.')
    }
    if ((Get-ConnectMember -InputObject $Recommendation -Name 'partnerRequired') -eq $true) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The recommendation requires a partner, and Tier A has none.')
    }
    $recommended = @(Get-ConnectItem -Value (Get-ConnectMember -InputObject $Recommendation -Name 'steps'))
    if ($recommended.Count -eq 0) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The recommendation has no step to install.') }

    $planned = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $recommended) {
        $id = Get-ConnectMember -InputObject $item -Name 'id'
        $definition = $null
        if ($id -isnot [string] -or -not $script:StepById.TryGetValue($id, [ref]$definition)) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The recommendation names a step that the install plan does not know.')
        }
        if (-not $seen.Add($id)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The recommendation names a step twice.') }
        $maturity = Get-ConnectMember -InputObject $item -Name 'maturity'
        if ($null -ne $maturity -and -not (Test-ConnectSameText $maturity 'ga')) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A step that is not generally available never enters the install plan.')
        }
        $kind = Get-ConnectMember -InputObject $item -Name 'kind'
        $runsOn = Get-ConnectMember -InputObject $item -Name 'runsOn'
        if (-not (Test-ConnectSameText $kind $definition.Kind)) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The kind of a recommended step is not the kind that its id allows.')
        }
        if (-not ((Test-ConnectSameText $runsOn 'control') -or (Test-ConnectSameText $runsOn 'host'))) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A recommended step runs on the control side or on the host.')
        }
        if (-not (Test-ConnectSameText $runsOn $definition.RunsOn)) {
            throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The venue of a recommended step is not the venue that its id needs.')
        }
        $planned.Add([pscustomobject]@{ Definition = $definition; Precondition = (Get-ConnectMember -InputObject $item -Name 'prerequisite') })
    }

    $planOption = [ordered]@{}
    foreach ($name in $script:OptionOrder) {
        if ($Options.Contains($name) -and $null -ne $Options[$name]) { $planOption[$name] = [string]$Options[$name] }
    }
    $planNamespace = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $planned) {
        foreach ($namespace in $entry.Definition.Namespace) { [void]$planNamespace.Add($namespace) }
    }
    $discoveryCheck = $null
    if ($Options.Contains($script:DiscoveryChecksOption)) { $discoveryCheck = $Options[$script:DiscoveryChecksOption] }
    $needed = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($namespace in @(Get-ConnectNotRegisteredNamespace -Check $discoveryCheck -Namespace @($planNamespace))) { [void]$needed.Add($namespace) }

    $step = [System.Collections.Generic.List[object]]::new()
    if ($needed.Count -gt 0 -and -not $seen.Contains('provider-register')) {
        $definition = $script:StepById['provider-register']
        $step.Add([ordered]@{ id = 'provider-register'; kind = $definition.Kind; runsOn = $definition.RunsOn; precondition = (ConvertTo-ConnectPlainText -Value ('not-registered: ' + (@($needed) -join ', '))); status = 'planned'; whatIf = (ConvertTo-ConnectPlainText -Value ('Register ' + (@($needed) -join ', ') + ' in the subscription (manual: the portal or az provider register)')) })
    }
    foreach ($entry in $planned) {
        $definition = $entry.Definition
        $missing = @(Get-ConnectMissingOption -Definition $definition -Option $planOption)
        $status = 'planned'
        $precondition = ConvertTo-ConnectPlainText -Value $entry.Precondition
        if ($precondition.Length -eq 0) { $precondition = $definition.Precondition }
        if ($missing.Count -gt 0) {
            $status = 'blocked'
            $precondition = 'blocked: customer-config: not set: ' + ($missing -join ', ')
        }
        $whatIf = $definition.WhatIf
        if ($definition.Id -ceq 'provider-register' -and $needed.Count -gt 0) { $whatIf = 'Register ' + (@($needed) -join ', ') + ' in the subscription (manual: the portal or az provider register)' }
        $step.Add([ordered]@{ id = $definition.Id; kind = $definition.Kind; runsOn = $definition.RunsOn; precondition = $precondition; status = $status; whatIf = $whatIf })
    }

    if ([string]::IsNullOrEmpty($PlanId)) { $PlanId = 'plan-{0}-{1}' -f [datetime]::UtcNow.ToString('yyyyMMdd', $script:Invariant), ([System.Security.Cryptography.RandomNumberGenerator]::GetInt32(0, 10000)).ToString('0000', $script:Invariant) }
    $plan = [ordered]@{ schemaVersion = '1.0.0'; planId = $PlanId; tier = 'A'; steps = $step.ToArray() }
    if ($planOption.Count -gt 0) {
        $plan = [ordered]@{ schemaVersion = '1.0.0'; planId = $PlanId; tier = 'A'; options = $planOption; steps = $step.ToArray() }
    }
    $text = ConvertTo-ConnectCanonicalJson -Plan $plan
    Assert-ConnectInstallPlanObject -Text $text -Document ($text | ConvertFrom-Json -AsHashtable -Depth 20)

    if ([string]::IsNullOrWhiteSpace($PlanPath)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan path is empty.') }
    $full = [System.IO.Path]::GetFullPath($PlanPath)
    $folder = [System.IO.Path]::GetDirectoryName($full)
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The folder of the install plan does not exist.') }
    if (Test-Path -LiteralPath $full) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The install plan path already exists: a reviewed plan is never replaced.') }
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($text)
    if ($PSCmdlet.ShouldProcess('install plan', 'Write the install plan file')) { [System.IO.File]::WriteAllBytes($full, $bytes) }
    [pscustomobject][ordered]@{
        planPath = $full
        planId   = $PlanId
        sha256   = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        steps    = [string[]]@($step | ForEach-Object { $_['id'] })
        blocked  = [string[]]@($step | Where-Object { $_['status'] -ceq 'blocked' } | ForEach-Object { $_['id'] })
    }
}

# ---- the seams: every effect on the machine or on Azure is one of these functions, and a test mocks each ----

function Invoke-ConnectNative {
    <#
    .SYNOPSIS
        Runs one native command with an argument list and answers { Missing, ExitCode, Output }. With -Interactive the output goes to the console as it comes
        (a device-code sign-in has to be read by the operator) and is not kept.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Argument,
        [switch]$Interactive
    )

    if ($null -eq (Get-Command -Name $FilePath -CommandType Application -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Missing = $true; ExitCode = -1; Output = [string[]]@() }
    }
    $PSNativeCommandUseErrorActionPreference = $false
    if ($Interactive) {
        & $FilePath @Argument | Out-Host
        return [pscustomobject]@{ Missing = $false; ExitCode = $LASTEXITCODE; Output = [string[]]@() }
    }
    $output = @(& $FilePath @Argument 2>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{ Missing = $false; ExitCode = $LASTEXITCODE; Output = [string[]]$output }
}

function Get-ConnectSignedInSubscription {
    <#
    .SYNOPSIS
        The subscription id that the Azure CLI sign-in has selected (az account show --query id -o tsv), or $null when there is no sign-in. The one place that asks.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $PSNativeCommandUseErrorActionPreference = $false
    try { $text = @(& az account show --query id -o tsv 2>$null) }
    catch { return $null }
    if ($LASTEXITCODE -ne 0 -or $text.Count -eq 0) { return $null }
    ([string]$text[0]).Trim()
}

function Get-ConnectInstallerSignature {
    <#
    .SYNOPSIS
        The Authenticode signature of a file as { Status, Subject, Thumbprint }; Status is NotSupported where Get-AuthenticodeSignature does not exist.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if ($null -eq (Get-Command -Name 'Get-AuthenticodeSignature' -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Status = 'NotSupported'; Subject = ''; Thumbprint = '' }
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $certificate = $signature.SignerCertificate
    [pscustomobject]@{
        Status     = [string]$signature.Status
        Subject    = $(if ($null -ne $certificate) { [string]$certificate.Subject } else { '' })
        Thumbprint = $(if ($null -ne $certificate) { [string]$certificate.Thumbprint } else { '' })
    }
}

function Test-ConnectWindowsHost {
    <#
    .SYNOPSIS
        Whether this machine is Windows: the one place that asks, so that a test can run the branch of the other system.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    [bool]$IsWindows
}

function Get-ConnectMarsState {
    <#
    .SYNOPSIS
        What the machine says about the MARS agent: { Supported, Installed, Registered, EncryptionDone, PolicyPresent }, each $true, $false or $null when it cannot be read.

    .DESCRIPTION
        Supported is $false on a host that is not Windows and on Windows Server Core. The service name, registration value, installation type and
        Get-OBMachineSetting members come from constants at the top of the module. A value that cannot be read is $null, and a caller never takes $null for
        a pass. Nothing here changes anything and no value of the machine setting is kept.
    #>
    [CmdletBinding()]
    param()

    $state = [ordered]@{ Supported = $null; Installed = $null; Registered = $null; EncryptionDone = $null; PolicyPresent = $null }
    if (-not (Test-ConnectWindowsHost)) {
        $state['Supported'] = $false
        return [pscustomobject]$state
    }
    try {
        $type = Get-ItemProperty -LiteralPath $script:WindowsVersionRegistryPath -Name $script:InstallationTypeValue -ErrorAction Stop
        $state['Supported'] = (-not (Test-ConnectSameText ([string]$type.($script:InstallationTypeValue)) $script:ServerCoreWord))
    }
    catch { $state['Supported'] = $null }
    try {
        $service = Get-Service -Name $script:MarsServiceName -ErrorAction Stop
        $state['Installed'] = ($null -ne $service)
    }
    catch { $state['Installed'] = $(if ($_.FullyQualifiedErrorId -clike 'NoServiceFoundForGivenName*') { $false } else { $null }) }
    if ($state['Installed'] -ne $true) { return [pscustomobject]$state }
    try {
        $value = Get-ItemProperty -LiteralPath $script:MarsRegistryPath -Name $script:MarsRegistryValue -ErrorAction Stop
        $state['Registered'] = (-not [string]::IsNullOrEmpty([string]$value.($script:MarsRegistryValue)))
    }
    catch { $state['Registered'] = $(if ($_.FullyQualifiedErrorId -clike 'PathNotFound*' -or $_.FullyQualifiedErrorId -clike 'System.Management.Automation.PSArgumentException*') { $false } else { $null }) }
    try {
        Import-Module -Name 'MSOnlineBackup' -ErrorAction Stop
        $setting = Get-OBMachineSetting
        $state['EncryptionDone'] = ($null -ne $setting -and $null -ne (Get-ConnectMember -InputObject $setting -Name $script:MarsEncryptionMember))
        $state['PolicyPresent'] = ($null -ne (Get-OBPolicy))
    }
    catch { $state['EncryptionDone'] = $null; $state['PolicyPresent'] = $null }
    [pscustomobject]$state
}

function Invoke-ConnectMarsRegistration {
    <#
    .SYNOPSIS
        Start-OBRegistration with the vault credential file that the caller wrote. The file path is the only input; the cmdlet reads the file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$FilePath)

    Import-Module -Name 'MSOnlineBackup' -ErrorAction Stop
    $null = Start-OBRegistration -VaultCredentials $FilePath -Confirm:$false
}

function ConvertTo-ConnectSecureText {
    <#
    .SYNOPSIS
        A secure string built one character at a time (no ConvertTo-SecureString of plain text), so the text never sits in a command line.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $secure = [System.Security.SecureString]::new()
    foreach ($character in $Text.ToCharArray()) { $secure.AppendChar($character) }
    $secure.MakeReadOnly()
    $secure
}

function ConvertFrom-ConnectSecureText {
    <#
    .SYNOPSIS
        The text of a secure string, for the one call that needs it (a request body, a file, a cmdlet that takes text). The caller never prints it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Security.SecureString]$Secure)

    $pointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function Invoke-ConnectMarsEncryption {
    <#
    .SYNOPSIS
        Set-OBMachineSetting -EncryptionPassphrase with the passphrase, the optional Security PIN and the Key Vault URI that Learn asks for. Both secrets arrive as
        secure strings in one hashtable, so that no parameter of this module is a PIN or a passphrase.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Material,
        [Parameter(Mandatory)][string]$KeyVaultUri
    )

    Import-Module -Name 'MSOnlineBackup' -ErrorAction Stop
    $arguments = @{ EncryptionPassphrase = $Material['Passphrase']; KeyVaultUri = $KeyVaultUri }
    $pin = $Material['Pin']
    if ($pin -is [System.Security.SecureString] -and $pin.Length -gt 0) { $arguments['SecurityPin'] = (ConvertFrom-ConnectSecureText -Secure $pin) }
    $null = Set-OBMachineSetting @arguments -Confirm:$false
}

function Read-ConnectOwnerEntry {
    <#
    .SYNOPSIS
        One masked entry typed by the owner at the host. The answer is a secure string; nothing is echoed.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([Parameter(Mandatory)][string]$Prompt)

    Read-Host -Prompt $Prompt -AsSecureString
}

function Test-ConnectOwnerPresent {
    <#
    .SYNOPSIS
        Whether an owner can answer a prompt at this session: an interactive session whose input is not redirected and that was not started with -NonInteractive.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if (-not [Environment]::UserInteractive) { return $false }
    if ([Console]::IsInputRedirected) { return $false }
    @([Environment]::GetCommandLineArgs() | Where-Object { $_.StartsWith('-NonI', [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0
}

function Wait-ConnectPoll {
    <#
    .SYNOPSIS
        The one wait between two reads of a long-running operation; a test replaces it so that no test sleeps.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateRange(0, 600)][int]$Second)

    if ($Second -gt 0) { Start-Sleep -Seconds $Second }
}

function Get-ConnectGeneratedPassphrase {
    <#
    .SYNOPSIS
        A random passphrase of 32 printable ASCII characters (Learn: ASCII, at most 127), as a secure string, from the cryptographic generator.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param()

    $secure = [System.Security.SecureString]::new()
    for ($index = 0; $index -lt $script:PassphraseLength; $index++) {
        $secure.AppendChar($script:PassphraseAlphabet[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($script:PassphraseAlphabet.Length)])
    }
    $secure.MakeReadOnly()
    $secure
}

# ---- Azure, through Invoke-ScanAzRest and a context built at the first call ----

function Get-ConnectStepContext {
    <#
    .SYNOPSIS
        The stage context of the first Azure call: New-StageContext with the placeholder values of the standalone recipe and the subscription of the
        Azure CLI sign-in. No sign-in, a value that is not a GUID or the all-zero GUID is ConnectConfigError naming SubscriptionId. Built once for a call.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)

    if ($null -ne $State['Context']) { return $State['Context'] }
    $subscription = Get-ConnectSignedInSubscription
    if ($subscription -isnot [string] -or -not $script:GuidPattern.IsMatch($subscription) -or [string]::Equals($subscription, $script:AllZeroGuid, $script:Ordinal)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The Azure CLI sign-in does not give a usable SubscriptionId: sign in with az login first.')
    }
    # A path under the system temp folder that no function creates or writes: there is nothing to remove afterwards.
    $artifacts = Join-Path ([System.IO.Path]::GetTempPath()) ('forge-connect-' + [guid]::NewGuid().ToString('N'))
    $State['Context'] = New-StageContext -Stage protect -RunId ('connect-' + [datetime]::UtcNow.ToString('yyyyMMddHHmmss', $script:Invariant)) -SubscriptionId $subscription -Region global -SourceCellRg 'connect-scope' -TwinRg 'connect-no-twin' -CellType validation-twin -ArtifactsDir $artifacts
    $State['Context']
}

function Invoke-ConnectRest {
    <#
    .SYNOPSIS
        Invoke-ScanAzRest with the context of this call, built at the first request. The only install helper that reaches Azure; it sends GET and PUT only because no install step needs another method.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Uri,
        [ValidateSet('GET', 'PUT', IgnoreCase = $false)][string]$Method = 'GET',
        [object]$Body,
        [string]$Resource
    )

    $arguments = @{ Context = (Get-ConnectStepContext -State $State); Uri = $Uri; Method = $Method }
    if ($PSBoundParameters.ContainsKey('Body')) { $arguments['Body'] = $Body }
    if (-not [string]::IsNullOrEmpty($Resource)) { $arguments['Resource'] = $Resource }
    Invoke-ScanAzRest @arguments
}

function Get-ConnectRestFailure {
    <#
    .SYNOPSIS
        What a failed REST call says, as a word: not-found, no-access or error. Only the status and the service code are read, never a message.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not (Test-ConnectSameText $ErrorRecord.FullyQualifiedErrorId 'ScanAzRestFailed')) { return 'error' }
    $exception = $ErrorRecord.Exception
    $status = Get-ConnectMember -InputObject $exception -Name 'StatusCode'
    $code = Get-ConnectMember -InputObject $exception -Name 'ServiceErrorCode'
    if ($status -eq 404 -or (Test-ConnectSameText $code 'ResourceNotFound') -or (Test-ConnectSameText $code 'SecretNotFound')) { return 'not-found' }
    if ($status -eq 401 -or $status -eq 403) { return 'no-access' }
    'error'
}

function Get-ConnectSecretAttribute {
    <#
    .SYNOPSIS
        Whether a secret exists and is enabled, from the list of its versions: the answer holds attributes only, never a value. present, disabled, absent, no-access or error.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName
    )

    try { $answer = Invoke-ConnectRest -State $State -Uri (Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName -Suffix '/versions') -Resource $script:KeyVaultResource }
    catch {
        if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
        switch -CaseSensitive (Get-ConnectRestFailure -ErrorRecord $_) { 'not-found' { return 'absent' } 'no-access' { return 'no-access' } default { return 'error' } }
    }
    $version = @(Get-ConnectItem -Value (Get-ConnectMember -InputObject $answer -Name 'value'))
    $enabled = @($version | Where-Object {
            $flag = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $_ -Name 'attributes') -Name 'enabled'
            $flag -is [bool] -and $flag
        })
    if ($enabled.Count -gt 0) { return 'present' }
    # A second page cannot be read through Invoke-ScanAzRest (its address holds a second query parameter), so a first page without an enabled version proves nothing.
    if (-not [string]::IsNullOrEmpty([string](Get-ConnectMember -InputObject $answer -Name 'nextLink'))) { return 'error' }
    if ($version.Count -eq 0) { return 'absent' }
    'disabled'
}

function Get-ConnectKeyVaultSecretText {
    <#
    .SYNOPSIS
        The value of a secret, as a secure string. The request is a GET through Invoke-ScanAzRest; the value is never output and never logged.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName
    )

    $answer = Invoke-ConnectRest -State $State -Uri (Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName) -Resource $script:KeyVaultResource
    $value = Get-ConnectMember -InputObject $answer -Name 'value'
    if ($value -isnot [string] -or $value.Length -eq 0) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The Key Vault secret has no value.') }
    ConvertTo-ConnectSecureText -Text $value
}

function Invoke-ConnectKeyVaultSecretPut {
    <#
    .SYNOPSIS
        Creates a secret with a value that arrives as a secure string. One PUT through Invoke-ScanAzRest; the body holds the value and goes to az in a file that the wrapper writes and deletes.

    .DESCRIPTION
        For the length of the call the temp folder (TMP, TEMP and TMPDIR) is a private folder of this call that only the current user can read, so that the file with the value is never in a folder that
        other accounts can read. The folder is deleted afterwards with any file the wrapper left, and the three environment variables
        are given back, after success, failure and a throw.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName,
        [Parameter(Mandatory)][System.Security.SecureString]$Value
    )

    $body = @{ value = (ConvertFrom-ConnectSecureText -Secure $Value) }
    $saved = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $directory = $null
    try {
        $directory = Initialize-ConnectPrivateDirectory
        $env:TMP = $directory
        $env:TEMP = $directory
        $env:TMPDIR = $directory
        $null = Invoke-ConnectRest -State $State -Method PUT -Uri (Get-ConnectKeyVaultUri -VaultName $VaultName -SecretName $SecretName) -Resource $script:KeyVaultResource -Body $body
    }
    finally {
        $body = $null
        foreach ($name in $saved.Keys) { [System.Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        # A deletion of this module, beside the one of mars-register: the folder that this call made, by its exact path, with a file that the wrapper left in it.
        if ($null -ne $directory -and [System.IO.Directory]::Exists($directory)) {
            foreach ($leftover in [System.IO.Directory]::GetFiles($directory)) { [System.IO.File]::Delete($leftover) }
            [System.IO.Directory]::Delete($directory, $false)
        }
    }
}

function Get-ConnectGatewayUri {
    <#
    .SYNOPSIS
        The resource address of a gateway, or of a machine, in the subscription of the context.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][ValidateSet('gateways', 'machines')][string]$Collection,
        [Parameter(Mandatory)][string]$Name
    )

    $context = Get-ConnectStepContext -State $State
    '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.HybridCompute/{2}/{3}' -f $context.SubscriptionId, $ResourceGroup, $Collection, $Name
}

function Get-ConnectGatewayState {
    <#
    .SYNOPSIS
        The gateway resource as { Exists, Provisioning, Id }. A missing resource is Exists false; a refusal is no-access, in the Provisioning member.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Option)

    $uri = Get-ConnectGatewayUri -State $State -ResourceGroup $Option['resourceGroup'] -Collection gateways -Name $Option['gatewayName']
    try { $answer = Invoke-ConnectRest -State $State -Uri ($uri + '?api-version=' + (Get-ConnectApiVersion -Service hybridcompute)) }
    catch {
        if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
        switch -CaseSensitive (Get-ConnectRestFailure -ErrorRecord $_) {
            'not-found' { return [pscustomobject]@{ Exists = $false; Provisioning = ''; Id = $uri } }
            'no-access' { return [pscustomobject]@{ Exists = $false; Provisioning = 'no-access'; Id = $uri } }
            default { return [pscustomobject]@{ Exists = $false; Provisioning = 'error'; Id = $uri } }
        }
    }
    $provisioning = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $answer -Name 'properties') -Name 'provisioningState'
    [pscustomobject]@{ Exists = $true; Provisioning = $(if ($provisioning -is [string]) { $provisioning } else { '' }); Id = $uri }
}

# ---- the agent probes (read only) ----

function ConvertFrom-ConnectJsonText {
    <#
    .SYNOPSIS
        A document from the text of a tool, or $null when the text is not JSON. A list stays a list.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { , ($Text | ConvertFrom-Json -AsHashtable -NoEnumerate -Depth 20) }
    catch { $null }
}

function Get-ConnectAgentShow {
    <#
    .SYNOPSIS
        azcmagent show -j as { Available, Status }. Available is false when the tool is missing, fails or answers something that has no readable status.
    #>
    [CmdletBinding()]
    param()

    $result = Invoke-ConnectNative -FilePath 'azcmagent' -Argument @('show', '-j')
    $none = [pscustomobject]@{ Available = $false; Status = '' }
    if ($result.Missing -or $result.ExitCode -ne 0) { return $none }
    $document = ConvertFrom-ConnectJsonText -Text ($result.Output -join "`n")
    if ($null -eq $document) { return $none }
    $status = Get-ConnectMember -InputObject $document -Name $script:AgentStatusMember
    if ($status -isnot [string] -or $status.Length -eq 0) { return $none }
    [pscustomobject]@{ Available = $true; Status = $status }
}

function Get-ConnectAgentCheck {
    <#
    .SYNOPSIS
        azcmagent check --json as { Available, Total, Unreachable }: the number of endpoints with a readable answer and the number that are not reachable.
    #>
    [CmdletBinding()]
    param()

    $result = Invoke-ConnectNative -FilePath 'azcmagent' -Argument @('check', '--json')
    $none = [pscustomobject]@{ Available = $false; Total = 0; Unreachable = 0 }
    if ($result.Missing -or $result.ExitCode -notin @(0, 1)) { return $none }
    $document = ConvertFrom-ConnectJsonText -Text ($result.Output -join "`n")
    if ($null -eq $document) { return $none }
    $root = $document
    $list = @()
    if ($root -is [System.Collections.IList]) { $list = @($root) }
    elseif ($root -is [System.Collections.IDictionary]) {
        foreach ($value in $root.Values) { if ($value -is [System.Collections.IList]) { $list = @($value); break } }
    }
    $total = 0
    $unreachable = 0
    foreach ($item in $list) {
        $reachable = Get-ConnectMember -InputObject $item -Name $script:AgentReachableMember
        if ($reachable -isnot [bool]) { continue }
        $total++
        if (-not $reachable) { $unreachable++ }
    }
    if ($total -eq 0) { return $none }
    [pscustomobject]@{ Available = $true; Total = $total; Unreachable = $unreachable }
}

# ---- the steps ----

function Get-ConnectOutcome {
    <#
    .SYNOPSIS
        One row of a run: the step, its outcome word and a short reason token ('' when there is none).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Step,
        [Parameter(Mandatory)][ValidateSet('done', 'skip-satisfied', 'blocked', 'deferred', 'manual-pending', 'failed', 'partial', 'whatif', IgnoreCase = $false)][string]$Outcome,
        [string]$Reason = ''
    )

    [pscustomobject][ordered]@{
        id      = [string](Get-ConnectMember -InputObject $Step -Name 'id')
        kind    = [string](Get-ConnectMember -InputObject $Step -Name 'kind')
        runsOn  = [string](Get-ConnectMember -InputObject $Step -Name 'runsOn')
        outcome = $Outcome
        reason  = $Reason
    }
}

function Write-ConnectInstruction {
    <#
    .SYNOPSIS
        The instructions of a manual-guided step, on the information stream (never on the success stream, so a caller that captures the result does not get them).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step)

    Write-Information -MessageData ('{0}: {1}' -f (Get-ConnectMember -InputObject $Step -Name 'id'), (Get-ConnectMember -InputObject $Step -Name 'whatIf')) -InformationAction Continue
}

function Get-ConnectStepOption {
    <#
    .SYNOPSIS
        The options of a plan as a hashtable (empty when the plan has none).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Plan)

    $option = @{}
    $source = $Plan['options']
    if ($source -is [System.Collections.IDictionary]) { foreach ($key in $source.Keys) { $option[[string]$key] = $source[$key] } }
    $option
}

function Invoke-ConnectStepArcOnboard {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$Option)

    $agent = Get-ConnectAgentShow
    if ($agent.Available -and (Test-ConnectSameText $agent.Status $script:AgentConnectedWord)) { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    $argument = [System.Collections.Generic.List[string]]::new()
    $argument.AddRange([string[]]@('connect', '--subscription-id', [string]$Option['subscriptionId'], '--resource-group', [string]$Option['resourceGroup'], '--tenant-id', [string]$Option['tenantId'], '--location', [string]$Option['location']))
    $argument.Add($(if (Test-ConnectSameText $Option['authMethod'] 'azcli') { '--use-azcli' } else { '--use-device-code' }))
    $result = Invoke-ConnectNative -FilePath 'azcmagent' -Argument $argument.ToArray() -Interactive
    if ($result.Missing -or $result.ExitCode -ne 0) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    Get-ConnectOutcome -Step $Step -Outcome done
}

function Invoke-ConnectStepGatewayCreate {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][hashtable]$State)

    $gateway = Get-ConnectGatewayState -State $State -Option $Option
    if ($gateway.Provisioning -ceq 'no-access') { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'role' }
    if ($gateway.Provisioning -ceq 'error') { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    if ($gateway.Exists -and $gateway.Provisioning -ceq 'Succeeded') { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    if ($gateway.Exists -and ($gateway.Provisioning -ceq 'Failed' -or $gateway.Provisioning -ceq 'Canceled')) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'provisioning-failed' }
    if (-not $gateway.Exists) {
        # The gateway body allows every documented feature and leaves gatewayBypass absent.
        $body = @{ location = [string]$Option['location']; properties = @{ gatewayType = 'Public'; allowedFeatures = @('*') } }
        try { $null = Invoke-ConnectRest -State $State -Method PUT -Uri ($gateway.Id + '?api-version=' + (Get-ConnectApiVersion -Service hybridcompute)) -Body $body }
        catch {
            if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
            return Get-ConnectOutcome -Step $Step -Outcome failed -Reason $(if ((Get-ConnectRestFailure -ErrorRecord $_) -ceq 'no-access') { 'role' } else { 'engine-error' })
        }
    }
    for ($poll = 0; $poll -lt $script:GatewayPollMax; $poll++) {
        $current = Get-ConnectGatewayState -State $State -Option $Option
        if ($current.Exists -and $current.Provisioning -ceq 'Succeeded') { return Get-ConnectOutcome -Step $Step -Outcome done }
        if ($current.Exists -and ($current.Provisioning -ceq 'Failed' -or $current.Provisioning -ceq 'Canceled')) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'provisioning-failed' }
        Wait-ConnectPoll -Second $script:GatewayPollSeconds
    }
    Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'timeout'
}

function Invoke-ConnectStepGatewayAttach {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][hashtable]$State)

    $gateway = Get-ConnectGatewayState -State $State -Option $Option
    if ($gateway.Provisioning -ceq 'no-access') { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'role' }
    if ($gateway.Provisioning -ceq 'error') { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    if (-not $gateway.Exists) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'gateway-missing' }
    if ($gateway.Provisioning -cne 'Succeeded') { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'gateway-not-ready' }
    $machineUri = Get-ConnectGatewayUri -State $State -ResourceGroup $Option['resourceGroup'] -Collection machines -Name $Option['machineName']
    try { $machine = Invoke-ConnectRest -State $State -Uri ($machineUri + '?api-version=' + (Get-ConnectApiVersion -Service hybridcompute)) }
    catch {
        if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
        switch -CaseSensitive (Get-ConnectRestFailure -ErrorRecord $_) {
            'no-access' { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'role' }
            'not-found' { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'not-connected' }
            default { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
        }
    }
    $attached = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $machine -Name 'properties') -Name $script:MachineGatewayMember
    if ($attached -is [string] -and [string]::Equals($attached, $gateway.Id, [System.StringComparison]::OrdinalIgnoreCase)) { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    $context = Get-ConnectStepContext -State $State
    $argument = @('arcgateway', 'settings', 'update', '--resource-group', [string]$Option['resourceGroup'], '--subscription', [string]$context.SubscriptionId, '--base-provider', 'Microsoft.HybridCompute', '--base-resource-type', 'machines', '--base-resource-name', [string]$Option['machineName'], '--gateway-resource-id', [string]$gateway.Id)
    $result = Invoke-ConnectNative -FilePath 'az' -Argument $argument
    if ($result.Missing -or $result.ExitCode -ne 0) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    Get-ConnectOutcome -Step $Step -Outcome done
}

function Invoke-ConnectStepConnectivity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step)

    $check = Get-ConnectAgentCheck
    if (-not $check.Available) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    if ($check.Unreachable -gt 0) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'endpoint-unreachable' }
    Get-ConnectOutcome -Step $Step -Outcome done
}

function Invoke-ConnectStepMarsInstall {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$Option)

    $mars = Get-ConnectMarsState
    if ($mars.Installed -eq $true) { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    if ($mars.Supported -eq $false) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'unsupported-host' }
    if ($null -eq $mars.Installed -or $null -eq $mars.Supported) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    $path = [string]$Option['installerPath']
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The installer path is not an existing file.') }
    $signature = Get-ConnectInstallerSignature -Path $path
    $signer = [string]$Option['installerSigner']
    $trusted = (Test-ConnectSameText $signature.Status 'Valid') -and ((Test-ConnectSameText $signature.Subject $signer) -or (Test-ConnectSameText $signature.Thumbprint $signer.ToUpperInvariant()) -or (Test-ConnectSameText $signature.Thumbprint $signer))
    if (-not $trusted) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The installer is unsigned or is not signed by the signer that the plan carries.') }
    $result = Invoke-ConnectNative -FilePath $path -Argument @('/q')
    if ($result.Missing -or $result.ExitCode -ne 0) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    Get-ConnectOutcome -Step $Step -Outcome done
}

function Get-ConnectVaultReason {
    <#
    .SYNOPSIS
        The reason word of a Key Vault call that failed: key-access for a refusal, the given word for a secret or a vault that is not there, engine-error for anything else.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [Parameter(Mandatory)][string]$NotFound)

    switch -CaseSensitive (Get-ConnectRestFailure -ErrorRecord $ErrorRecord) {
        'no-access' { return 'key-access' }
        'not-found' { return $NotFound }
        default { return 'engine-error' }
    }
}

function Invoke-ConnectStepMarsRegister {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][hashtable]$State)

    $mars = Get-ConnectMarsState
    if ($null -eq $mars.Installed) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    if (-not $mars.Installed) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'not-installed' }
    if ($null -eq $mars.Registered) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    if ($mars.Registered) {
        if ($mars.EncryptionDone -eq $true) { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
        return Get-ConnectOutcome -Step $Step -Outcome partial -Reason 'manual-steps'
    }
    $vault = [string]$Option['keyVaultName']
    # The passphrase first: generated and stored before the registration, so that no registration ever leaves data that nothing can decrypt.
    switch -CaseSensitive (Get-ConnectSecretAttribute -State $State -VaultName $vault -SecretName ([string]$Option['encryptionSecretName'])) {
        'present' { }
        'absent' {
            $passphrase = Get-ConnectGeneratedPassphrase
            try { Invoke-ConnectKeyVaultSecretPut -State $State -VaultName $vault -SecretName ([string]$Option['encryptionSecretName']) -Value $passphrase }
            catch {
                if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
                return Get-ConnectOutcome -Step $Step -Outcome failed -Reason (Get-ConnectVaultReason -ErrorRecord $_ -NotFound 'customer-config')
            }
            finally { $passphrase.Dispose() }
        }
        'disabled' { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'passphrase' }
        'no-access' { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'key-access' }
        default { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    }
    $directory = $null
    $file = $null
    $secret = $null
    try {
        try { $secret = Get-ConnectKeyVaultSecretText -State $State -VaultName $vault -SecretName ([string]$Option['credentialSecretName']) }
        catch {
            if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
            return Get-ConnectOutcome -Step $Step -Outcome failed -Reason (Get-ConnectVaultReason -ErrorRecord $_ -NotFound 'customer-config')
        }
        $directory = Initialize-ConnectPrivateDirectory
        $file = Join-Path $directory 'vault.credentials'
        [System.IO.File]::WriteAllText($file, (ConvertFrom-ConnectSecureText -Secure $secret), [System.Text.UTF8Encoding]::new($false))
        Invoke-ConnectMarsRegistration -FilePath $file
    }
    finally {
        if ($null -ne $secret) { $secret.Dispose() }
        # A deletion of this module, beside the one of the PUT of the passphrase: the secret-bearing temporary that this call created, by its exact path, after success, failure and a throw.
        if ($null -ne $file -and [System.IO.File]::Exists($file)) { [System.IO.File]::Delete($file) }
        if ($null -ne $directory -and [System.IO.Directory]::Exists($directory)) { [System.IO.Directory]::Delete($directory, $false) }
    }
    Get-ConnectOutcome -Step $Step -Outcome partial -Reason 'manual-steps'
}

function Invoke-ConnectStepMarsEncrypt {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][hashtable]$State)

    $mars = Get-ConnectMarsState
    if ($mars.EncryptionDone -eq $true) { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    if ($null -eq $mars.Registered) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'engine-error' }
    if (-not $mars.Registered) { return Get-ConnectOutcome -Step $Step -Outcome failed -Reason 'not-registered' }
    if (-not (Test-ConnectOwnerPresent)) {
        Write-ConnectInstruction -Step $Step
        Write-Information -MessageData 'Generate the Security PIN in the portal under the vault: Settings, Properties, Security PIN, Generate. It is valid for five minutes.' -InformationAction Continue
        return Get-ConnectOutcome -Step $Step -Outcome manual-pending -Reason 'manual-steps'
    }
    $vault = [string]$Option['keyVaultName']
    $material = @{ Passphrase = $null; Pin = $null }
    try {
        try { $material['Passphrase'] = Get-ConnectKeyVaultSecretText -State $State -VaultName $vault -SecretName ([string]$Option['encryptionSecretName']) }
        catch {
            if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
            return Get-ConnectOutcome -Step $Step -Outcome failed -Reason (Get-ConnectVaultReason -ErrorRecord $_ -NotFound 'passphrase')
        }
        $material['Pin'] = Read-ConnectOwnerEntry -Prompt 'Security PIN from the portal (press Enter when the vault does not ask for one)'
        Invoke-ConnectMarsEncryption -Material $material -KeyVaultUri ('https://{0}.{1}/' -f $vault, $script:KeyVaultDnsSuffix)
    }
    finally {
        foreach ($name in @('Passphrase', 'Pin')) {
            if ($material[$name] -is [System.Security.SecureString]) { $material[$name].Dispose() }
            $material[$name] = $null
        }
    }
    Get-ConnectOutcome -Step $Step -Outcome done
}

function Invoke-ConnectStepManual {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][hashtable]$State)

    $id = [string](Get-ConnectMember -InputObject $Step -Name 'id')
    if (Test-ConnectSameText $id 'mars-policy') {
        if ((Get-ConnectMarsState).PolicyPresent -eq $true) { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    }
    elseif (Test-ConnectSameText $id 'defender-review') {
        if ((Get-ConnectDefenderTier -State $State) -ceq 'Standard') { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    }
    Write-ConnectInstruction -Step $Step
    Get-ConnectOutcome -Step $Step -Outcome manual-pending -Reason 'manual-steps'
}

function Get-ConnectDefenderTier {
    <#
    .SYNOPSIS
        The pricing tier of the Defender for Servers plan of the subscription (Standard, Free), or '' when it cannot be read, or no-access.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$State)

    $context = Get-ConnectStepContext -State $State
    $uri = '/subscriptions/{0}/providers/Microsoft.Security/pricings/VirtualMachines?api-version={1}' -f $context.SubscriptionId, (Get-ConnectApiVersion -Service defenderpricing)
    try { $answer = Invoke-ConnectRest -State $State -Uri $uri }
    catch {
        if ($_.FullyQualifiedErrorId -cmatch '^Connect[A-Za-z]+Error\z') { throw }
        if ((Get-ConnectRestFailure -ErrorRecord $_) -ceq 'no-access') { return 'no-access' }
        return ''
    }
    $tier = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $answer -Name 'properties') -Name 'pricingTier'
    if ($tier -is [string]) { return $tier }
    ''
}

function Get-ConnectFailureReason {
    <#
    .SYNOPSIS
        The reason word of a step that threw: customer-config for a configuration error of this group, role for a refusal by Azure, engine-error for anything else. Never a message.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if ($ErrorRecord.FullyQualifiedErrorId -ceq 'ConnectConfigError') { return 'customer-config' }
    if ((Get-ConnectRestFailure -ErrorRecord $ErrorRecord) -ceq 'no-access') { return 'role' }
    'engine-error'
}

function Test-ConnectInVenue {
    <#
    .SYNOPSIS
        Whether a step belongs to the side that this call runs: all runs every step, host or control runs the steps whose runsOn is that word.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Step, [Parameter(Mandatory)][string]$RunsOn)

    (Test-ConnectSameText $RunsOn 'all') -or (Test-ConnectSameText $RunsOn (Get-ConnectMember -InputObject $Step -Name 'runsOn'))
}

function Invoke-ConnectOneStep {
    <#
    .SYNOPSIS
        One step of a plan: filtered by the side, blocked when its options are missing, then its own pre-check and action. A throw is a failed row with a reason, never a message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Step,
        [Parameter(Mandatory)][hashtable]$Option,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$RunsOn
    )

    $id = [string](Get-ConnectMember -InputObject $Step -Name 'id')
    $definition = $script:StepById[$id]
    if (-not (Test-ConnectInVenue -Step $Step -RunsOn $RunsOn)) { return Get-ConnectOutcome -Step $Step -Outcome deferred }
    $status = Get-ConnectMember -InputObject $Step -Name 'status'
    if (Test-ConnectSameText $status 'skip-satisfied') { return Get-ConnectOutcome -Step $Step -Outcome skip-satisfied }
    if ((Test-ConnectSameText $status 'blocked') -or @(Get-ConnectMissingOption -Definition $definition -Option $Option).Count -gt 0) { return Get-ConnectOutcome -Step $Step -Outcome blocked -Reason 'customer-config' }
    try {
        switch -CaseSensitive ($id) {
            'provider-register' { return Invoke-ConnectStepManual -Step $Step -State $State }
            'arc-onboard' { return Invoke-ConnectStepArcOnboard -Step $Step -Option $Option }
            'arc-gateway-create' { return Invoke-ConnectStepGatewayCreate -Step $Step -Option $Option -State $State }
            'arc-gateway-attach' { return Invoke-ConnectStepGatewayAttach -Step $Step -Option $Option -State $State }
            'connectivity-validate' { return Invoke-ConnectStepConnectivity -Step $Step }
            'mars-install' { return Invoke-ConnectStepMarsInstall -Step $Step -Option $Option }
            'mars-register' { return Invoke-ConnectStepMarsRegister -Step $Step -Option $Option -State $State }
            'mars-encrypt' { return Invoke-ConnectStepMarsEncrypt -Step $Step -Option $Option -State $State }
            default { return Invoke-ConnectStepManual -Step $Step -State $State }
        }
    }
    catch {
        # The text of a ConnectConfigError of this group is fixed and holds no id, name, path or secret, so the owner is told what to fix; the message of any other error is never printed.
        if ($_.FullyQualifiedErrorId -ceq 'ConnectConfigError') { Write-Warning -Message ('{0}: {1}' -f $id, $_.Exception.Message) }
        return Get-ConnectOutcome -Step $Step -Outcome failed -Reason (Get-ConnectFailureReason -ErrorRecord $_)
    }
}

function Invoke-ConnectInstall {
    <#
    .SYNOPSIS
        Applies a reviewed install plan: WhatIf first, an apply only against the hash of the file, every step idempotent, and no secret anywhere.

    .DESCRIPTION
        Under -WhatIf every step is listed through ShouldProcess and nothing else happens: no call, no sign-in, no context. An apply needs -ApprovedPlanSha256 to
        equal the SHA-256 of the file (ConnectApprovalError otherwise, before any step); a hash that is given is checked under -WhatIf too. The steps run in plan
        order. A step of the other side (-RunsOn host or control) is deferred and makes no call. A step runs its pre-check first and is skip-satisfied when it
        holds. The run stops at the first step that fails or is blocked and names it; a manual step ends manual-pending and does not stop the run. The answer is
        { planId, planSha256, mode, runsOn, outcome, stoppedAt, steps[] }. A caller that is a function with -WhatIf passes -WhatIf:$WhatIfPreference: -WhatIf does
        not reach a function in a module by itself.

    .PARAMETER PlanPath
        An existing plan file.

    .PARAMETER ApprovedPlanSha256
        The SHA-256 of the plan file that the owner reviewed (64 hex characters, either letter case).

    .PARAMETER RunsOn
        control, host or all (the default).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath,
        [string]$ApprovedPlanSha256,
        [ValidateSet('control', 'host', 'all', IgnoreCase = $false)][string]$RunsOn = 'all'
    )

    $plan = Read-ConnectInstallPlan -PlanPath $PlanPath
    $document = $plan.Document
    $approved = $null
    if ($PSBoundParameters.ContainsKey('ApprovedPlanSha256') -and -not [string]::IsNullOrEmpty($ApprovedPlanSha256)) {
        $approved = $ApprovedPlanSha256.ToLowerInvariant()
        if (-not $script:HashPattern.IsMatch($approved)) { throw (Get-ConnectErrorRecord -Id 'ConnectApprovalError' -Message 'The approved plan hash is not a SHA-256 value of 64 hex characters.') }
        if (-not [string]::Equals($approved, $plan.Sha256, $script:Ordinal)) { throw (Get-ConnectErrorRecord -Id 'ConnectApprovalError' -Message 'The approved plan hash differs from the hash of the plan file: the plan changed after it was reviewed.') }
    }
    $step = @(Get-ConnectItem -Value $document['steps'])
    if ($WhatIfPreference) {
        $row = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $step) {
            if (-not (Test-ConnectInVenue -Step $item -RunsOn $RunsOn)) { $row.Add((Get-ConnectOutcome -Step $item -Outcome deferred)); continue }
            $null = $PSCmdlet.ShouldProcess([string](Get-ConnectMember -InputObject $item -Name 'id'), [string](Get-ConnectMember -InputObject $item -Name 'whatIf'))
            $row.Add((Get-ConnectOutcome -Step $item -Outcome whatif))
        }
        return [pscustomobject][ordered]@{ planId = [string]$document['planId']; planSha256 = $plan.Sha256; mode = 'whatif'; runsOn = $RunsOn; outcome = 'whatif'; stoppedAt = ''; steps = [object[]]$row.ToArray() }
    }
    if ($null -eq $approved) { throw (Get-ConnectErrorRecord -Id 'ConnectApprovalError' -Message 'An apply needs -ApprovedPlanSha256: review the plan with -WhatIf and approve its hash.') }
    if (-not $PSCmdlet.ShouldProcess([string]$document['planId'], 'Apply the install plan')) { return $null }

    $option = Get-ConnectStepOption -Plan $document
    $state = @{ Context = $null }
    $row = [System.Collections.Generic.List[object]]::new()
    $stoppedAt = ''
    foreach ($item in $step) {
        $outcome = Invoke-ConnectOneStep -Step $item -Option $option -State $state -RunsOn $RunsOn
        $row.Add($outcome)
        Write-Verbose ('step {0}: {1}' -f $outcome.id, $outcome.outcome)
        if ($outcome.outcome -ceq 'failed' -or $outcome.outcome -ceq 'blocked') { $stoppedAt = $outcome.id; break }
    }
    $rows = [object[]]$row.ToArray()
    # Registration is partial only until the owner-operated encryption step is done: when that step finished in this run, the registration row says done.
    $registered = @($rows | Where-Object { $_.id -ceq 'mars-register' -and $_.outcome -ceq 'partial' })
    $encrypted = @($rows | Where-Object { $_.id -ceq 'mars-encrypt' -and $_.outcome -cin @('done', 'skip-satisfied') })
    if ($registered.Count -gt 0 -and $encrypted.Count -gt 0) {
        $registered[0].outcome = 'done'
        $registered[0].reason = ''
    }
    $overall = 'done'
    if ($stoppedAt.Length -gt 0) { $overall = if (@($rows | Where-Object { $_.outcome -ceq 'failed' }).Count -gt 0) { 'failed' } else { 'blocked' } }
    elseif (@($rows | Where-Object { $_.outcome -cin @('partial', 'manual-pending', 'deferred') }).Count -gt 0) { $overall = 'partial' }
    [pscustomobject][ordered]@{ planId = [string]$document['planId']; planSha256 = $plan.Sha256; mode = 'apply'; runsOn = $RunsOn; outcome = $overall; stoppedAt = $stoppedAt; steps = $rows }
}

# ---- the verification (read only) ----

function Get-ConnectOverall {
    <#
    .SYNOPSIS
        Overall verification state from the checks: fail, else incomplete, else partial, else pass.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check)

    if (@($Check | Where-Object { $_.state -ceq 'fail' }).Count -gt 0) { return 'fail' }
    if (@($Check | Where-Object { $_.state -cne 'not-applicable' }).Count -eq 0) { return 'incomplete' }
    if (@($Check | Where-Object { $_.state -ceq 'unavailable' -and $_.reason -cne 'manual-steps' }).Count -gt 0) { return 'incomplete' }
    if (@($Check | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return 'partial' }
    'pass'
}

function Get-ConnectCheckRow {
    <#
    .SYNOPSIS
        One check of the verification, from the plan, the options and the probes. A probe that throws is unavailable, never pass.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$InPlan,
        [Parameter(Mandatory)][hashtable]$Option,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][hashtable]$Cache
    )

    $need = @{ 'arc-connected' = @('arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate'); 'arc-gateway' = @('arc-gateway-create', 'arc-gateway-attach'); 'endpoints' = @('connectivity-validate'); 'mars-installed' = @('mars-install'); 'mars-registered' = @('mars-register', 'mars-encrypt'); 'passphrase-secret' = @('mars-register', 'mars-encrypt'); 'mars-policy' = @('mars-policy'); 'defender-state' = @('defender-review') }
    if (@($need[$Id] | Where-Object { $InPlan.ContainsKey($_) }).Count -eq 0) { return New-ConnectCheck -Id $Id -State not-applicable -Reason 'not-in-plan' }
    try {
        switch -CaseSensitive ($Id) {
            'arc-connected' {
                $agent = Get-ConnectAgentShow
                if (-not $agent.Available) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                if (Test-ConnectSameText $agent.Status $script:AgentConnectedWord) { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                return New-ConnectCheck -Id $Id -State fail -Reason 'not-connected'
            }
            'endpoints' {
                $agentCheck = Get-ConnectAgentCheck
                if (-not $agentCheck.Available) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                if ($agentCheck.Unreachable -gt 0) { return New-ConnectCheck -Id $Id -State fail -Reason 'endpoint-unreachable' }
                return New-ConnectCheck -Id $Id -State pass -Reason ''
            }
            'arc-gateway' {
                if ([string]::IsNullOrEmpty([string]$Option['gatewayName']) -or [string]::IsNullOrEmpty([string]$Option['resourceGroup'])) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'customer-config' }
                $gateway = Get-ConnectGatewayState -State $State -Option $Option
                if ($gateway.Provisioning -ceq 'no-access') { return New-ConnectCheck -Id $Id -State unavailable -Reason 'role' }
                if ($gateway.Provisioning -ceq 'error') { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                if (-not $gateway.Exists) { return New-ConnectCheck -Id $Id -State fail -Reason 'gateway-missing' }
                if ($gateway.Provisioning -ceq 'Succeeded') { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                if ($gateway.Provisioning -ceq 'Failed' -or $gateway.Provisioning -ceq 'Canceled') { return New-ConnectCheck -Id $Id -State fail -Reason 'gateway-failed' }
                return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error'
            }
            'passphrase-secret' {
                if ([string]::IsNullOrEmpty([string]$Option['keyVaultName']) -or [string]::IsNullOrEmpty([string]$Option['encryptionSecretName'])) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'customer-config' }
                switch -CaseSensitive (Get-ConnectSecretAttribute -State $State -VaultName ([string]$Option['keyVaultName']) -SecretName ([string]$Option['encryptionSecretName'])) {
                    'present' { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                    'no-access' { return New-ConnectCheck -Id $Id -State unavailable -Reason 'key-access' }
                    'error' { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                    default { return New-ConnectCheck -Id $Id -State fail -Reason 'passphrase' }
                }
            }
            'defender-state' {
                switch -CaseSensitive (Get-ConnectDefenderTier -State $State) {
                    'Standard' { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                    'Free' { return New-ConnectCheck -Id $Id -State unavailable -Reason 'manual-steps' }
                    'no-access' { return New-ConnectCheck -Id $Id -State unavailable -Reason 'role' }
                    default { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                }
            }
            default {
                if ($null -eq $Cache['Mars']) { $Cache['Mars'] = Get-ConnectMarsState }
                $mars = $Cache['Mars']
                switch -CaseSensitive ($Id) {
                    'mars-installed' {
                        if ($null -eq $mars.Installed) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                        if ($mars.Installed) { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                        return New-ConnectCheck -Id $Id -State fail -Reason 'not-installed'
                    }
                    'mars-registered' {
                        if ($null -eq $mars.Registered) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                        if (-not $mars.Registered) { return New-ConnectCheck -Id $Id -State fail -Reason 'not-registered' }
                        # Registered is not enough: the encryption setup is the owner's step, and it counts only when it can be proven.
                        if ($mars.EncryptionDone -eq $true) { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                        return New-ConnectCheck -Id $Id -State unavailable -Reason 'manual-steps'
                    }
                    default {
                        if ($null -eq $mars.PolicyPresent) { return New-ConnectCheck -Id $Id -State unavailable -Reason 'engine-error' }
                        if ($mars.PolicyPresent) { return New-ConnectCheck -Id $Id -State pass -Reason '' }
                        return New-ConnectCheck -Id $Id -State unavailable -Reason 'manual-steps'
                    }
                }
            }
        }
    }
    catch {
        $reason = if ($_.FullyQualifiedErrorId -ceq 'ConnectConfigError') { 'customer-config' } else { 'engine-error' }
        New-ConnectCheck -Id $Id -State unavailable -Reason $reason
    }
}

function Test-ConnectInstall {
    <#
    .SYNOPSIS
        The verification report of a plan: { planId, checks[], overall }. Read only; every check comes from New-ConnectCheck, so no check can default to pass.

    .DESCRIPTION
        A check whose step is not in the plan is not-applicable. A probe that cannot run is unavailable with a reason, and an unavailable check is never counted as a
        pass. mars-registered is pass only when the machine is registered and the encryption setup is provably done; while that owner-operated step is pending or cannot
        be read it is unavailable with the reason manual-steps. overall: fail when a check failed; incomplete when no check applies or any check other than a pending
        manual step is unavailable; partial when a manual step is pending; else pass. The context of the Azure calls is built at the first call that needs one.

    .PARAMETER PlanPath
        An existing plan file.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath)

    $plan = Read-ConnectInstallPlan -PlanPath $PlanPath
    $document = $plan.Document
    $inPlan = @{}
    foreach ($item in (Get-ConnectItem -Value $document['steps'])) { $inPlan[[string](Get-ConnectMember -InputObject $item -Name 'id')] = $true }
    $option = Get-ConnectStepOption -Plan $document
    $state = @{ Context = $null }
    $cache = @{ Mars = $null }
    $check = [System.Collections.Generic.List[object]]::new()
    foreach ($id in @('arc-connected', 'arc-gateway', 'endpoints', 'mars-installed', 'mars-registered', 'passphrase-secret', 'mars-policy', 'defender-state')) {
        $check.Add((Get-ConnectCheckRow -Id $id -InPlan $inPlan -Option $option -State $state -Cache $cache))
    }
    $rows = [object[]]$check.ToArray()
    $report = [pscustomobject][ordered]@{ planId = [string]$document['planId']; checks = $rows; overall = (Get-ConnectOverall -Check $rows) }
    if (-not (Test-Json -Json (ConvertTo-Json -InputObject $report -Depth 6 -Compress) -SchemaFile $script:ReportSchemaPath -ErrorAction SilentlyContinue)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The verification report does not validate against connect-verification-report.schema.json.')
    }
    $report
}

Export-ModuleMember -Function New-ConnectInstallPlan, Get-ConnectPlanHash, Invoke-ConnectInstall, Test-ConnectInstall
