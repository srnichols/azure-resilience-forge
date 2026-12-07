#Requires -Version 7.4

# Offline test driver: runs stage module scripts in a process of their own, with a fake az that answers from a file of routes and
# counts its calls, and prints what each script returned as JSON, one { calls, nonGet, result, error } for each case of the cases file. The tests run it with
# pwsh -NoProfile -File (starting a process and loading the orchestrator takes seconds, so a test file runs all its cases in one process), so that the
# scripts are exercised as the orchestrator calls them: their own parameters, their own imports and their output. It reaches no Azure.
# A case is { script, option, preflight, region, routes, now }: script is a path, routes the path of a file of routes (or empty), now a UTC time
# written yyyy-MM-ddTHH:mm:ssZ that is passed to the scripts that take -Now.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoRoot,
    [Parameter(Mandatory)][string]$WorkDir,
    [Parameter(Mandatory)][string]$CasesPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageOrchestrator.psm1')

$driverState = @{ Routes = @(); Calls = [System.Collections.Generic.List[string]]::new() }

# The fake az, as a closure over the state: a function that lives in the global scope reaches no script variable, and a global variable is a rule of the analyzer.
$fakeAz = {
    $text = @($args | ForEach-Object { "$_" })
    $method = 'get'
    $target = ''
    for ($index = 0; $index -lt $text.Count - 1; $index++) {
        if ($text[$index] -ceq '--method') { $method = $text[$index + 1] }
        if ($text[$index] -ceq '--url') { $target = $text[$index + 1] }
        if ($text[$index] -ceq '--uri-parameters' -and $text[$index + 1].StartsWith('@')) {
            $parameter = Get-Content -Raw -LiteralPath $text[$index + 1].Substring(1) | ConvertFrom-Json -AsHashtable
            foreach ($name in $parameter.Keys) { $target += $(if ($target.Contains('?')) { '&' } else { '?' }) + "$name=$($parameter[$name])" }
        }
    }
    $driverState.Calls.Add("$method $target")
    foreach ($route in $driverState.Routes) {
        if ([regex]::IsMatch($target, $route.PathPattern)) {
            $global:LASTEXITCODE = 0
            return (ConvertTo-Json -InputObject $route.Body -Depth 20 -Compress)
        }
    }
    $global:LASTEXITCODE = 1
    'ERROR: Internal Server Error({"error":{"code":"NoRoute","message":"The driver has no route."}})'
}.GetNewClosure()
Set-Item -Path 'Function:\global:az' -Value $fakeAz

$base = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin/providers'
$stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-driver" } } }
$report = [System.Collections.Generic.List[object]]::new()
foreach ($case in @(Get-Content -Raw -LiteralPath $CasesPath | ConvertFrom-Json -AsHashtable)) {
    $driverState.Routes = @()
    if ($case.ContainsKey('routes') -and $case['routes']) { $driverState.Routes = @(Get-Content -Raw -LiteralPath $case['routes'] | ConvertFrom-Json -AsHashtable) }
    $driverState.Calls.Clear()
    $region = if ($case.ContainsKey('region') -and $case['region']) { $case['region'] } else { 'westus' }
    $context = New-StageContext -Stage protect -RunId 'driver-001' -SubscriptionId '00000000-0000-0000-0000-000000000000' -Region $region -SourceCellRg 'rg-source' -TwinRg 'rg-twin' `
        -CellType validation-twin -ArtifactsDir (Join-Path $WorkDir 'artifacts') -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5)) -Stage1Result $stage1
    $arguments = @{ Context = $context; Options = $(if ($case.ContainsKey('option') -and $null -ne $case['option']) { $case['option'] } else { @{} }) }
    if ($case.ContainsKey('preflight') -and $case['preflight']) { $arguments['Preflight'] = $true }
    if ($case.ContainsKey('now') -and $case['now'] -and (Get-Command -Name $case['script']).Parameters.ContainsKey('Now')) {
        # ConvertFrom-Json turns a time written with a Z into a date of the local kind: its UTC form is the time that was written.
        $arguments['Now'] = $(if ($case['now'] -is [datetime]) { $case['now'].ToUniversalTime() } else { [datetime]::Parse([string]$case['now'], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal) })
    }
    $output = @()
    $failure = ''
    try { $output = @(& $case['script'] @arguments) }
    catch { $failure = $_.Exception.GetType().Name }
    $nonGet = @($driverState.Calls | Where-Object { -not $_.StartsWith('get ', [System.StringComparison]::Ordinal) }).Count
    $report.Add([pscustomobject]@{ calls = $driverState.Calls.Count; nonGet = $nonGet; result = $output; error = $failure })
}
ConvertTo-Json -InputObject $report.ToArray() -Depth 30
exit 0
