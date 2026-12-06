#Requires -Version 7.4

<#
.SYNOPSIS
    Best-effort template derivation: the ARM export of a source group, scrubbed of secret-shaped defaults, decompiled to Bicep and labelled derived; it never deploys anything.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. Export-SourceTemplate counts the resources of the group through Resource Graph first (unavailable(export-limit)
    above 200, unavailable(export-error) when the count cannot be read) and then runs the one wrapper Invoke-TemplateExportCli, which starts az with exactly group, export, --name, <group>, --only-show-errors
    (the group name matched against the pattern first, an argument with a character that the Windows az.cmd shim damages refused before az starts, no shell) and returns {ExitCode, Output, ErrorOutput}: the lines of
    the output stream and the lines of the error stream apart. Exit code 0, an output that parses as a template and an empty error stream is complete; exit code 0, a template and an error stream that holds a line
    is partial with the detail completed-with-errors (the number of error lines is returned, never a message); any other outcome is unavailable(export-error) with the exit code as its detail.
    ConvertTo-ScrubbedTemplate removes the defaultValue of every parameter of the type securestring or secureObject and of every parameter whose name contains password, secret, key, token, credential or connection
    (ignoring case), reports only a count, labels the template in its metadata and leaves every other value as it was read (the edit is a JSON document edit, so a text that looks like a date or a number is not
    rewritten). ConvertTo-DerivedBicep runs the local az bicep decompile and treats a failure as no Bicep, not as an error. Write-DerivedArtifact puts the three files of one derivation in a folder (template.json,
    template.bicep with a header that says derived, unreviewed and not deployable, and derived.json with the two hashes and fixed warning words); Clear-DerivedArtifact removes an earlier derivation. Assert-TemplateReviewed
    throws the typed ReviewRequired unless a review record names the current hash of template.json. Nothing in this file deploys, and no function of it takes a derived path as an input of a deployment.

    unverified: that the command line reports a completed-with-errors export on its error stream (nobody has run it; the documented answer of the export operation holds both error and template, but that is the REST body, which
    the command line does not print), and that --only-show-errors lets such a line through (the option suppresses warnings: if the client reports the export problem as a warning, a partial export reads as complete).

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: another file keeps the modules that it holds, and a mock in the scope of a module is kept.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')

if (-not ('ReviewRequired' -as [type])) {
    Add-Type -TypeDefinition @'
public class ReviewRequired : System.Exception {
    public string Detail { get; private set; }
    public ReviewRequired(string detail, string message) : base(message) { Detail = detail; }
}
public class TemplateExportRefused : System.Exception {
    public string Detail { get; private set; }
    public TemplateExportRefused(string detail, string message) : base(message) { Detail = detail; }
}
'@
}

# ---- constants ----

# The documented limit of an ARM export of a group: a group of more resources is refused before the export.
$script:ExportLimit = 200
# The pattern of the name of a resource group (1 to 90 characters; the last one is no period), as the wrapper reads it; a name with a parenthesis passes it and is refused by the argument rule below.
$script:GroupPattern = '\A[A-Za-z0-9_().-]{0,89}[A-Za-z0-9_()-]\z'
# The characters that the Windows az.cmd shim damages (the set of the other wrappers of the program).
$script:CliUnsafe = '[&%^|<>()"\r\n]'
$script:GuidPattern = '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z'
# A parameter whose name contains one of these words, ignoring case, loses its default.
$script:SecretNameWord = [string[]]@('password', 'secret', 'key', 'token', 'credential', 'connection')
$script:SecureType = [string[]]@('securestring', 'secureObject')
$script:MaxJsonDepth = 256
$script:MaxReviewerLength = 128
$script:OptionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('deploy'), [System.StringComparer]::Ordinal)
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)
$script:DerivedFile = [string[]]@('template.json', 'template.bicep', 'derived.json')
$script:DerivedHeader = @(
    '// DERIVED: this file was decompiled from an ARM export of a source group. It is unreviewed and NOT DEPLOYABLE.'
    '// A person must review it, and Assert-TemplateReviewed must find a review record that names its hash, before any use.'
    '// az bicep decompile has no guaranteed mapping from ARM JSON to Bicep: expect warnings and errors in what follows.'
)

# ---- small helpers (private) ----

function Get-DeriveEntry {
    # {Has, Value} of a key of a dictionary, the key compared as it is written (a Hashtable of PowerShell is case-insensitive, so the keys are walked).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Dictionary, [Parameter(Mandatory)][string]$Name)

    if ($Dictionary -is [System.Collections.IDictionary]) {
        foreach ($key in $Dictionary.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Has = $true; Value = $Dictionary[$key] } }
        }
    }
    [pscustomobject]@{ Has = $false; Value = $null }
}

function Get-DeriveMember {
    # A member of an object by name, $null when it has none or when the object is a text or a number. The value is returned whole with a unary comma (read it by plain assignment).
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return , (Get-DeriveEntry -Dictionary $InputObject -Name $Name).Value }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Test-DeriveDeadlinePassed {
    # True when the context carries a DeadlineUtc that has passed.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Context)

    $deadline = Get-DeriveMember -InputObject $Context -Name 'DeadlineUtc'
    $deadline -is [datetime] -and [datetime]::UtcNow -ge $deadline.ToUniversalTime()
}

function New-DeriveDeadlineError {
    # The error that a passed deadline raises, the one of Invoke-ScanAzRest: the entrypoint answers it as unavailable(timeout).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param()

    [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::OperationTimeout, $null)
}

function Get-DeriveShownName {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    $text = $(if ($Name -is [string]) { $Name } else { '' })
    $shown = [regex]::Replace($text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
    $shown
}

function Get-TemplateSha256 {
    # The lower-case hex SHA-256 of bytes.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Byte)

    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Byte)).ToLowerInvariant()
}

function New-ExportResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$State = 'unavailable', [string]$Reason = '', [string]$Detail = '', [string]$Text = '', [long]$ResourceCount = 0, [int]$ErrorLineCount = 0, [int]$ExportedCount = 0)

    [pscustomobject][ordered]@{
        State          = $State
        Reason         = $(if ($Reason.Length -eq 0) { $null } else { $Reason })
        Detail         = $(if ($Detail.Length -eq 0) { $null } else { $Detail })
        Text           = $Text
        ResourceCount  = $ResourceCount
        ErrorLineCount = $ErrorLineCount
        ExportedCount  = $ExportedCount
    }
}

function Get-TemplateFact {
    # {IsTemplate, ExportedCount}: the text is a JSON object with a text member $schema and a list member resources.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    $no = [pscustomobject]@{ IsTemplate = $false; ExportedCount = 0 }
    if ([string]::IsNullOrWhiteSpace($Text)) { return $no }
    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.MaxDepth = $script:MaxJsonDepth
    try { $document = [System.Text.Json.JsonDocument]::Parse($Text, $options) }
    catch { return $no }
    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $no }
        # [ref] needs variables that exist (strict mode).
        $schema = [System.Text.Json.JsonElement]::new()
        $resources = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty('$schema', [ref]$schema) -or $schema.ValueKind -ne [System.Text.Json.JsonValueKind]::String) { return $no }
        if (-not $root.TryGetProperty('resources', [ref]$resources) -or $resources.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return $no }
        [pscustomobject]@{ IsTemplate = $true; ExportedCount = [int]$resources.GetArrayLength() }
    }
    finally { $document.Dispose() }
}

# ---- the one door of the export ----

function Test-SourceGroupName {
    <#
    .SYNOPSIS
        Checks the name of a source group before it reaches a command line: {Valid, Detail}.

    .DESCRIPTION
        Valid is true for a resource group name (1 to 90 characters of letters, digits, underscore, period, hyphen and parentheses; the last one is no period) that holds no character which the Windows az.cmd
        shim damages. Detail of a refusal: group-name (not a resource group name: the pattern is matched first, with no regard to the culture, and the name is never trimmed) or argument (a valid
        resource group name with a parenthesis, which the shim cannot pass safely).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Group)

    $detail = $null
    if (-not [regex]::IsMatch($Group, $script:GroupPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $detail = 'group-name' }
    elseif ([regex]::IsMatch($Group, $script:CliUnsafe)) { $detail = 'argument' }
    [pscustomobject]@{ Valid = ($null -eq $detail); Detail = $detail }
}

function Invoke-TemplateExportCli {
    <#
    .SYNOPSIS
        The only function that starts az group export: the read-only export of one resource group, in its one documented form.

    .DESCRIPTION
        The name is checked first by Test-SourceGroupName (TemplateExportRefused with its Detail: group-name, or argument for a name with a parenthesis, which passes the pattern and is stopped by the shim rule),
        and then az is started with the argument array group, export, --name, <group>, --only-show-errors and nothing else, with no shell. The result is {ExitCode, Output, ErrorOutput}: the lines of the output
        stream and the lines of the error stream, apart, as text. The az CLI polls the export operation itself.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Group)

    $check = Test-SourceGroupName -Group $Group
    if (-not $check.Valid) {
        throw [System.Management.Automation.ErrorRecord]::new([TemplateExportRefused]::new($check.Detail, "The source group name is refused ($($check.Detail))."), 'TemplateExportRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
    }
    $argument = [string[]]@('group', 'export', '--name', $Group, '--only-show-errors')
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $all = @(& az @argument 2>&1) }
    finally { $ErrorActionPreference = $saved }
    $exitVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $exit = $(if ($null -ne $exitVariable -and $null -ne $exitVariable.Value) { [int]$exitVariable.Value } else { 0 })
    $out = [System.Collections.Generic.List[string]]::new()
    $err = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $all) {
        # The message of the exception and not ToString(): on pwsh 7.4 an empty line of the error stream turns into the name of the exception type there.
        if ($item -is [System.Management.Automation.ErrorRecord]) { $err.Add([string]$item.Exception.Message) }
        else { $out.Add([string]$item) }
    }
    [pscustomobject]@{ ExitCode = $exit; Output = [string[]]$out.ToArray(); ErrorOutput = [string[]]$err.ToArray() }
}

# ---- the export ----

function Export-SourceTemplate {
    <#
    .SYNOPSIS
        Counts the resources of a source group, exports it as an ARM template through the one wrapper and says how complete the export is: {State, Reason, Detail, Text, ResourceCount, ErrorLineCount, ExportedCount}.

    .DESCRIPTION
        The group and the subscription of the context are checked first (customer-config with the Detail group-name, argument or subscription: nothing is read). One Resource Graph count follows
        (unavailable(export-limit) above 200 resources, exactly 200 passes; unavailable(export-error) with the Detail count-failed for a count that cannot be read), then the wrapper runs: exit code 0, a
        template and an empty error stream is complete; exit code 0, a template and a non-empty error stream is partial with the Detail completed-with-errors and the number of error lines (never a message);
        an exit code other than 0 is unavailable(export-error) with the Detail exit-<code>; an output that is not a template is unavailable(export-error) with the Detail not-a-template. Text is the exported
        text, the output lines joined with a line feed. A passed deadline raises ScanDeadlineExceeded: a read that raises it is let through, a count that comes back truncated after the deadline is read as the same,
        and the deadline is checked once more before the export starts, because the export is the longest call of the module.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Group)

    $groupCheck = Test-SourceGroupName -Group $Group
    if (-not $groupCheck.Valid) { return (New-ExportResult -Reason 'customer-config' -Detail $groupCheck.Detail) }
    $subscription = Get-DeriveMember -InputObject $Context -Name 'SubscriptionId'
    if ($subscription -isnot [string] -or -not [regex]::IsMatch($subscription, $script:GuidPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return (New-ExportResult -Reason 'customer-config' -Detail 'subscription') }

    $query = "resources | where resourceGroup =~ '$Group' | summarize ResourceCount = count()"
    try { $count = Invoke-ScanAzGraph -Context $Context -Query $query -SubscriptionId $subscription }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { throw }
        return (New-ExportResult -Reason 'export-error' -Detail 'count-failed')
    }
    # Invoke-ScanAzGraph reads a passed deadline as the end of the paging and returns what it has, truncated: that is a timeout and not a failed count.
    if ($count.Truncated -and (Test-DeriveDeadlinePassed -Context $Context)) { throw (New-DeriveDeadlineError) }
    $rows = @($count.Rows)
    $total = $null
    if ($rows.Count -eq 1) {
        $value = Get-DeriveMember -InputObject $rows[0] -Name 'ResourceCount'
        if (($value -is [int] -or $value -is [long]) -and $value -ge 0) { $total = [long]$value }
    }
    if ($count.Truncated -or $null -eq $total) { return (New-ExportResult -Reason 'export-error' -Detail 'count-failed') }
    if ($total -gt $script:ExportLimit) { return (New-ExportResult -Reason 'export-limit' -Detail 'over-limit' -ResourceCount $total) }

    # The deadline is the wrapper's, as in Invoke-ScanAzRest: no call after it, and the export is the longest call of the module.
    if (Test-DeriveDeadlinePassed -Context $Context) { throw (New-DeriveDeadlineError) }
    try { $run = Invoke-TemplateExportCli -Group $Group }
    catch {
        $detail = $(if ($_.Exception -is [TemplateExportRefused]) { $_.Exception.Detail } else { 'cli-failed' })
        $reason = $(if ($_.Exception -is [TemplateExportRefused]) { 'customer-config' } else { 'export-error' })
        return (New-ExportResult -Reason $reason -Detail $detail -ResourceCount $total)
    }
    if ($run.ExitCode -isnot [int] -or $run.ExitCode -ne 0) { return (New-ExportResult -Reason 'export-error' -Detail ('exit-' + [string]$run.ExitCode) -ResourceCount $total) }

    $text = [string]::Join("`n", @($run.Output | ForEach-Object { [string]$_ }))
    $fact = Get-TemplateFact -Text $text
    if (-not $fact.IsTemplate) { return (New-ExportResult -Reason 'export-error' -Detail 'not-a-template' -ResourceCount $total) }
    $errorLine = @($run.ErrorOutput | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($errorLine.Count -gt 0) {
        return (New-ExportResult -State 'partial' -Reason 'export-error' -Detail 'completed-with-errors' -Text $text -ResourceCount $total -ErrorLineCount $errorLine.Count -ExportedCount $fact.ExportedCount)
    }
    New-ExportResult -State 'complete' -Text $text -ResourceCount $total -ExportedCount $fact.ExportedCount
}

# ---- the scrub ----

function ConvertTo-ScrubbedTemplate {
    <#
    .SYNOPSIS
        Removes the defaults of the parameters that may hold a secret, labels the template derived, and returns {Valid, Text, ScrubbedCount}.

    .DESCRIPTION
        The defaultValue of a parameter is removed when its type is securestring or secureObject (the type compared without regard to letter case) or when its name contains password, secret, key, token,
        credential or connection, ignoring case. Only the count is reported, never a name or a value. The top-level metadata gets label derived and reviewed false. The edit is made on the JSON document
        (System.Text.Json.Nodes), so every other value is written as it was read; the text is indented, with LF line ends and one line feed at the end. Valid is false, with an empty Text, for a text that is not
        a JSON object, for a parameters member that is not an object or a parameter that is not an object, and for a metadata member that is not an object.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Text)

    $invalid = [pscustomobject]@{ Valid = $false; Text = ''; ScrubbedCount = 0 }
    if ([string]::IsNullOrWhiteSpace($Text)) { return $invalid }
    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.MaxDepth = $script:MaxJsonDepth
    $write = [System.Text.Json.JsonSerializerOptions]::new()
    $write.WriteIndented = $true
    $write.MaxDepth = $script:MaxJsonDepth
    $write.Encoder = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    # The nodes are read lazily: a repeated key (a repeated parameter name, or a second type or defaultValue) raises only when the node is walked, so the walk is inside the try, and a template that cannot be walked is not valid.
    try {
        $root = [System.Text.Json.Nodes.JsonNode]::Parse($Text, $null, $options)
        if ($root -isnot [System.Text.Json.Nodes.JsonObject]) { return $invalid }
        $scrubbed = Edit-TemplateNode -Root $root
        if ($scrubbed -lt 0) { return $invalid }
        $json = $root.ToJsonString($write).Replace("`r`n", "`n")
    }
    catch { return $invalid }
    [pscustomobject]@{ Valid = $true; Text = ($json + "`n"); ScrubbedCount = [int]$scrubbed }
}

function Edit-TemplateNode {
    # Removes the secret defaults of the document and labels it derived: the number of defaults removed, or -1 for a structure that a template does not have.
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonObject]$Root)

    $scrubbed = 0
    $parameters = $Root['parameters']
    if ($null -ne $parameters) {
        if ($parameters -isnot [System.Text.Json.Nodes.JsonObject]) { return -1 }
        foreach ($name in [string[]]@($parameters | ForEach-Object { $_.Key })) {
            $definition = $parameters[$name]
            if ($definition -isnot [System.Text.Json.Nodes.JsonObject]) { return -1 }
            $secure = $false
            $typeNode = $definition['type']
            if ($null -ne $typeNode -and $typeNode.GetValueKind() -eq [System.Text.Json.JsonValueKind]::String) {
                $type = $typeNode.GetValue[string]()
                foreach ($word in $script:SecureType) { if ([string]::Equals($type, $word, [System.StringComparison]::OrdinalIgnoreCase)) { $secure = $true } }
            }
            $named = $false
            foreach ($word in $script:SecretNameWord) { if ($name.IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $named = $true } }
            if (($secure -or $named) -and $definition.ContainsKey('defaultValue')) {
                [void]$definition.Remove('defaultValue')
                $scrubbed++
            }
        }
    }

    $metadata = $Root['metadata']
    if ($null -eq $metadata) { $metadata = [System.Text.Json.Nodes.JsonObject]::new(); $Root['metadata'] = $metadata }
    if ($metadata -isnot [System.Text.Json.Nodes.JsonObject]) { return -1 }
    $metadata['label'] = [System.Text.Json.Nodes.JsonValue]::Create('derived')
    $metadata['reviewed'] = [System.Text.Json.Nodes.JsonValue]::Create($false)
    $scrubbed
}

# ---- the decompile ----

function Invoke-TemplateDecompileCli {
    # The local az bicep decompile of one file: {ExitCode, Output, ErrorOutput}. It writes <file>.bicep beside the file (--force: an earlier file is replaced). No network, no sign-in.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    if ([regex]::IsMatch($Path, '[&%^|<>"\r\n]')) { throw [System.ArgumentException]::new('The path holds a character that the Windows az.cmd shim damages.', 'Path') }
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $all = @(& az bicep decompile --file $Path --force 2>&1) }
    finally { $ErrorActionPreference = $saved }
    $exitVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $exit = $(if ($null -ne $exitVariable -and $null -ne $exitVariable.Value) { [int]$exitVariable.Value } else { 0 })
    $out = [System.Collections.Generic.List[string]]::new()
    $err = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $all) {
        if ($item -is [System.Management.Automation.ErrorRecord]) { $err.Add([string]$item.Exception.Message) }
        else { $out.Add([string]$item) }
    }
    [pscustomobject]@{ ExitCode = $exit; Output = [string[]]$out.ToArray(); ErrorOutput = [string[]]$err.ToArray() }
}

function ConvertTo-DerivedBicep {
    <#
    .SYNOPSIS
        Decompiles a derived template with the local az bicep decompile and writes <template>.bicep with the derived header; returns {Succeeded, Path}.

    .DESCRIPTION
        A failure (an exit code other than 0, no Bicep file, an exception) is Succeeded false and leaves no Bicep file: the caller treats it as partial, not as an error. The text of az is never kept. The
        first lines of a file that this function writes are the header: derived, unreviewed, not deployable. The file is ASCII or UTF-8 without a BOM, LF line ends.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$TemplatePath)

    $bicepPath = [System.IO.Path]::ChangeExtension($TemplatePath, '.bicep')
    if ([System.IO.File]::Exists($bicepPath)) { [System.IO.File]::Delete($bicepPath) }
    try { $run = Invoke-TemplateDecompileCli -Path $TemplatePath }
    catch { return [pscustomobject]@{ Succeeded = $false; Path = $bicepPath } }
    if ($run.ExitCode -ne 0 -or -not [System.IO.File]::Exists($bicepPath)) {
        if ([System.IO.File]::Exists($bicepPath)) { [System.IO.File]::Delete($bicepPath) }
        return [pscustomobject]@{ Succeeded = $false; Path = $bicepPath }
    }
    $body = [System.IO.File]::ReadAllText($bicepPath).Replace("`r`n", "`n").TrimStart("`n")
    [System.IO.File]::WriteAllText($bicepPath, ([string]::Join("`n", $script:DerivedHeader) + "`n`n" + $body), $script:Utf8)
    [pscustomobject]@{ Succeeded = $true; Path = $bicepPath }
}

# ---- the artifacts ----

function Clear-DerivedArtifact {
    <#
    .SYNOPSIS
        Removes the three files of an earlier derivation (template.json, template.bicep, derived.json) from a folder and nothing else.

    .DESCRIPTION
        A refusal of a later run never leaves a derived file that looks current. A file that is not there is not an error; no other file of the folder is touched.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Folder)

    foreach ($name in $script:DerivedFile) {
        $path = [System.IO.Path]::Combine($Folder, $name)
        if ([System.IO.File]::Exists($path)) { [System.IO.File]::Delete($path) }
    }
}

function Write-DerivedArtifact {
    <#
    .SYNOPSIS
        Scrubs an export, writes template.json, template.bicep and derived.json to a folder and returns {Valid, Decompile, ScrubbedCount, Warning, TemplateSha256, SourceDigest}.

    .DESCRIPTION
        The export is the result of Export-SourceTemplate with the state complete or partial. A text that does not scrub (ConvertTo-ScrubbedTemplate says it is not valid) writes nothing and returns Valid false.
        Otherwise the folder is cleared of an earlier derivation, template.json is written (the scrubbed text, UTF-8 without a BOM), the decompile runs (ConvertTo-DerivedBicep) and derived.json is written last, so a
        derived.json always describes the files beside it. derived.json holds, in this order: schemaVersion 1, label derived, sourceDigest (the lower-case hex SHA-256 of the UTF-8 bytes of the exported text, before
        the scrub), templateSha256 (the same of the bytes of template.json as they are written, the hash that a review record names), decompile (succeeded or failed), warnings (fixed words, never a message of az:
        export-completed-with-errors, decompile-failed, secrets-scrubbed, in this order) and reviewed false. The files have LF line ends.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][pscustomobject]$Export)

    $none = [pscustomobject]@{ Valid = $false; Decompile = 'failed'; ScrubbedCount = 0; Warning = [string[]]@(); TemplateSha256 = ''; SourceDigest = '' }
    $state = Get-DeriveMember -InputObject $Export -Name 'State'
    $text = Get-DeriveMember -InputObject $Export -Name 'Text'
    if ($state -isnot [string] -or $text -isnot [string]) { return $none }
    if (-not [string]::Equals($state, 'complete', [System.StringComparison]::Ordinal) -and -not [string]::Equals($state, 'partial', [System.StringComparison]::Ordinal)) { return $none }
    $scrub = ConvertTo-ScrubbedTemplate -Text $text
    if (-not $scrub.Valid) { return $none }

    Clear-DerivedArtifact -Folder $Folder
    [void][System.IO.Directory]::CreateDirectory($Folder)
    $templatePath = [System.IO.Path]::Combine($Folder, 'template.json')
    $templateByte = $script:Utf8.GetBytes($scrub.Text)
    [System.IO.File]::WriteAllBytes($templatePath, $templateByte)
    $templateSha256 = Get-TemplateSha256 -Byte $templateByte
    $sourceDigest = Get-TemplateSha256 -Byte ($script:Utf8.GetBytes($text))
    $bicep = ConvertTo-DerivedBicep -TemplatePath $templatePath

    $warning = [System.Collections.Generic.List[string]]::new()
    if ([string]::Equals($state, 'partial', [System.StringComparison]::Ordinal)) { $warning.Add('export-completed-with-errors') }
    if (-not $bicep.Succeeded) { $warning.Add('decompile-failed') }
    if ($scrub.ScrubbedCount -gt 0) { $warning.Add('secrets-scrubbed') }
    $decompile = $(if ($bicep.Succeeded) { 'succeeded' } else { 'failed' })
    $derived = [ordered]@{
        schemaVersion  = 1
        label          = 'derived'
        sourceDigest   = $sourceDigest
        templateSha256 = $templateSha256
        decompile      = $decompile
        warnings       = [string[]]$warning.ToArray()
        reviewed       = $false
    }
    $derivedText = (ConvertTo-ScanJson -InputObject $derived -Depth 20).Replace("`r`n", "`n") + "`n"
    [System.IO.File]::WriteAllText([System.IO.Path]::Combine($Folder, 'derived.json'), $derivedText, $script:Utf8)
    [pscustomobject]@{ Valid = $true; Decompile = $decompile; ScrubbedCount = [int]$scrub.ScrubbedCount; Warning = [string[]]$warning.ToArray(); TemplateSha256 = $templateSha256; SourceDigest = $sourceDigest }
}

# ---- the review gate ----

function Assert-TemplateReviewed {
    <#
    .SYNOPSIS
        Throws the typed ReviewRequired unless a review record names the current hash of the file; returns nothing when it does.

    .DESCRIPTION
        The record is a JSON file {reviewedBy, reviewedAt, templateSha256} and nothing else: reviewedBy is text of 1 to 128 characters without a control, format or line-separator character (a zero-width space,
        a soft hyphen and a line feed are refused) that is not all white space, reviewedAt is UTC ISO 8601 to the second with the letter Z and a date that exists, and templateSha256 is 64 lower-case hex characters compared
        ordinally with the lower-case hex SHA-256 of the bytes of the file. The record is read as raw JSON text (ConvertFrom-Json would turn the date into a [datetime]). Detail of the refusal: record-missing,
        record-invalid or hash-mismatch; the message names no value. A file that does not exist is an ArgumentException, not a refusal.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$ReviewRecordPath)

    $refuse = { param([string]$Detail) throw [System.Management.Automation.ErrorRecord]::new([ReviewRequired]::new($Detail, "A review record is required ($Detail)."), 'ReviewRequired', [System.Management.Automation.ErrorCategory]::PermissionDenied, $null) }
    if (-not [System.IO.File]::Exists($Path)) { throw [System.ArgumentException]::new('The template file does not exist.', 'Path') }
    if (-not [System.IO.File]::Exists($ReviewRecordPath)) { & $refuse 'record-missing' }
    $record = Read-ReviewRecord -Path $ReviewRecordPath
    if ($null -eq $record) { & $refuse 'record-invalid' }

    $by = $record.ReviewedBy
    if ($by.Length -lt 1 -or $by.Length -gt $script:MaxReviewerLength -or [regex]::IsMatch($by, '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') -or [string]::IsNullOrWhiteSpace($by)) { & $refuse 'record-invalid' }
    $parsed = [datetime]::MinValue
    if (-not [regex]::IsMatch($record.ReviewedAt, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -or
        -not [datetime]::TryParseExact($record.ReviewedAt, "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) { & $refuse 'record-invalid' }
    if (-not [regex]::IsMatch($record.TemplateSha256, '\A[0-9a-f]{64}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { & $refuse 'record-invalid' }
    $current = Get-TemplateSha256 -Byte ([System.IO.File]::ReadAllBytes($Path))
    if (-not [string]::Equals($record.TemplateSha256, $current, [System.StringComparison]::Ordinal)) { & $refuse 'hash-mismatch' }
}

function Read-ReviewRecord {
    # {ReviewedBy, ReviewedAt, TemplateSha256} of a review record, or $null for a file that is not exactly a JSON object with these three members, each a text (a repeated member, a member in another letter case,
    # a text that is not valid UTF-8 and a string with an unpaired surrogate included). The dates stay text: ConvertFrom-Json would turn a date into a [datetime].
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    try { $recordText = [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false, $true)) }
    catch { return $null }
    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.MaxDepth = 8
    try { $document = [System.Text.Json.JsonDocument]::Parse($recordText, $options) }
    catch { return $null }
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
        $member = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($property in $document.RootElement.EnumerateObject()) {
            if ($property.Value.ValueKind -ne [System.Text.Json.JsonValueKind]::String) { return $null }
            if (-not $member.TryAdd($property.Name, $property.Value.GetString())) { return $null }
        }
    }
    catch { return $null }
    finally { $document.Dispose() }
    foreach ($name in [string[]]@('reviewedBy', 'reviewedAt', 'templateSha256')) { if (-not $member.ContainsKey($name)) { return $null } }
    if ($member.Count -ne 3) { return $null }
    [pscustomobject]@{ ReviewedBy = $member['reviewedBy']; ReviewedAt = $member['reviewedAt']; TemplateSha256 = $member['templateSha256'] }
}

# ---- the option ----

function Test-TemplateDeriveOption {
    <#
    .SYNOPSIS
        Checks the options of the module template-derive by name (case-sensitive) and type: {Valid, Reason, Detail, Key, Deploy}.

    .DESCRIPTION
        The only option is deploy, a boolean (the default false lives in the descriptor, so the option is required here: the orchestrator merges it before it calls the module). Its only purpose is the refusal:
        Valid is true for deploy true too, and the caller answers unavailable(review-required) before any call. A problem is unavailable(customer-config) with a Detail that names the option and never its value:
        options, unknown-option (Key is the shown name) and deploy-option (a value that is not exactly a boolean).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options)

    $refuse = { param([string]$Detail, [string]$Key = '') [pscustomobject]@{ Valid = $false; Reason = 'customer-config'; Detail = $Detail; Key = $Key; Deploy = $false } }
    if ($null -eq $Options) { $Options = [ordered]@{} }
    if ($Options -isnot [System.Collections.IDictionary]) { return (& $refuse 'options') }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not $script:OptionSet.Contains($key)) { return (& $refuse 'unknown-option' (Get-DeriveShownName -Name $key)) }
    }
    $deploy = Get-DeriveEntry -Dictionary $Options -Name 'deploy'
    if (-not $deploy.Has -or $deploy.Value -isnot [bool]) { return (& $refuse 'deploy-option' 'deploy') }
    [pscustomobject]@{ Valid = $true; Reason = $null; Detail = $null; Key = ''; Deploy = [bool]$deploy.Value }
}

Export-ModuleMember -Function Test-SourceGroupName, Invoke-TemplateExportCli, Export-SourceTemplate, ConvertTo-ScrubbedTemplate, ConvertTo-DerivedBicep, Write-DerivedArtifact, Clear-DerivedArtifact, Assert-TemplateReviewed, Test-TemplateDeriveOption
