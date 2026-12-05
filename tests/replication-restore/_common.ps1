#Requires -Version 7.4

# Shared helpers of the offline tests of the replication restore code: the Site Recovery library AsrReplication.psm1 and its cleanup guard, the providers asr-test-failover, azure-local-asr and migrate-test-migration, the protect modules asr-replication-health and asr-hybrid-prereqs, and the cleanup handlers of the test failover and the test migration. Dot-source this file; it is not a module:
#     . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')        from a test in tests/unit/replication-restore
# It dot-sources the shared helpers of the core-security tests (the fixture redaction and its leak check) and of the stage-framework tests (the offline guard: this code writes no guard of its own); both stay unmodified.
# It defines functions only: nothing else runs when it is loaded, and it changes no environment variable.
#
#   Get-AsrModuleConstant         the value of a script-scope constant of AsrReplication.psm1, read from the module and never typed in a test.
#   Get-AsrExecutorBudgetDefault  the default of -BudgetSeconds of Invoke-RestoreCleanup, read from its parameter block (the syntax tree of RestoreProvider.psm1).
#   Get-AsrFixtureProblem         the problems of the JSON fixtures of a folder: a provenance of observed or documented, and the leak check of the redactor.
#   Skip-WhenNoRecording          skips the running test, with the reason, when a recorded answer of a live read is not there. The recorded answers are not part of this repository.

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')
. (Join-Path $PSScriptRoot '..' 'stage-framework' '_common.ps1')

function Skip-WhenNoRecording {
    <#
    .SYNOPSIS
        Skips the running test, with the reason, when a recorded answer of a live read is not there, and says whether it did.

    .DESCRIPTION
        The recorded answers of live reads are not part of this repository, so a test that needs one calls this first and returns when the answer is $true. The same test runs, unchanged,
        wherever the recording exists.

    .PARAMETER Path
        The file or the folder of the recorded answer.

    .PARAMETER Because
        The reason that the skipped test shows.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Because = 'the recorded answers of the live reads are not part of this repository'
    )

    if (Test-Path -LiteralPath $Path) { return $false }
    Set-ItResult -Skipped -Because $Because
    $true
}

function Get-AsrModuleConstant {
    <#
    .SYNOPSIS
        The value of a script-scope constant of AsrReplication.psm1, read from the module itself (imported plainly, never with -Force, when it is not
        loaded yet), so that no file of the group types the number a second time.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][ValidatePattern('\AAsr[A-Za-z]{2,40}\z', Options = 'None')][string]$Name)

    $module = @(Get-Module -Name 'AsrReplication' | Select-Object -First 1)
    if ($module.Count -eq 0) {
        Import-Module -Name (Join-Path $PSScriptRoot '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
        $module = @(Get-Module -Name 'AsrReplication' | Select-Object -First 1)
    }
    $loaded = $module[0]
    & $loaded { param($VariableName) Get-Variable -Name $VariableName -Scope Script -ValueOnly } $Name
}

function Get-AsrExecutorBudgetDefault {
    <#
    .SYNOPSIS
        The default of -BudgetSeconds of Invoke-RestoreCleanup, read from its parameter block in RestoreProvider.psm1 (600), so that no
        file of the group types the number.

    .PARAMETER Path
        The file of the module; the one of this repository by default.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([string]$Path = (Join-Path $PSScriptRoot '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1'))

    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseErrors)
    if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new('The executor module does not parse.') }
    $function = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and [string]::Equals($node.Name, 'Invoke-RestoreCleanup', [System.StringComparison]::Ordinal) }, $true))
    if ($function.Count -ne 1) { throw [System.InvalidOperationException]::new('Invoke-RestoreCleanup was not found exactly once.') }
    $parameter = @($function[0].Body.ParamBlock.Parameters | Where-Object { [string]::Equals($_.Name.VariablePath.UserPath, 'BudgetSeconds', [System.StringComparison]::OrdinalIgnoreCase) })
    if ($parameter.Count -ne 1 -or $parameter[0].DefaultValue -isnot [System.Management.Automation.Language.ConstantExpressionAst]) {
        throw [System.InvalidOperationException]::new('The parameter BudgetSeconds has no constant default.')
    }
    [int]$parameter[0].DefaultValue.Value
}

function Get-AsrFixtureProblem {
    <#
    .SYNOPSIS
        The problems of the JSON fixtures under a folder: every file but outcome.json and callset.json carries a top-level provenance of observed or
        documented, and every file passes the leak check of the redactor (no GUID, hostname, address, email, URL or secret).

    .DESCRIPTION
        A problem names the file below the folder and the rule, never a value. The two files that are not fixtures of an API answer (the decision
        manifest and a call set) must not carry a provenance. A file that is not JSON is a problem.

    .PARAMETER Root
        The folder that holds the fixtures.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Root)

    $problem = [System.Collections.Generic.List[string]]::new()
    $base = [System.IO.Path]::GetFullPath($Root).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    foreach ($file in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.json' | Sort-Object -Property FullName)) {
        $relative = $file.FullName.Substring($base.Length).Replace('\', '/')
        $raw = [System.IO.File]::ReadAllText($file.FullName)
        $document = $null
        try { $document = [System.Text.Json.JsonDocument]::Parse($raw) }
        catch { $problem.Add("${relative}: not JSON"); continue }
        try {
            $isFixture = -not [string]::Equals($file.Name, 'outcome.json', [System.StringComparison]::Ordinal) -and -not [string]::Equals($file.Name, 'callset.json', [System.StringComparison]::Ordinal)
            $provenance = $null
            if ($document.RootElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                foreach ($property in $document.RootElement.EnumerateObject()) {
                    if ([string]::Equals($property.Name, 'provenance', [System.StringComparison]::Ordinal)) { $provenance = $(if ($property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $property.Value.GetString() } else { '' }) }
                }
            }
            $known = [string]::Equals($provenance, 'observed', [System.StringComparison]::Ordinal) -or [string]::Equals($provenance, 'documented', [System.StringComparison]::Ordinal)
            if ($isFixture -and -not $known) { $problem.Add("${relative}: no top-level provenance of observed or documented") }
            if (-not $isFixture -and $null -ne $provenance) { $problem.Add("${relative}: a file that is not a fixture of an API answer carries a provenance") }
        }
        finally { $document.Dispose() }
        foreach ($class in @(Get-FixtureLeak -Text $raw)) { $problem.Add("${relative}: holds a value of the class '$class'") }
    }
    $problem.ToArray()
}
