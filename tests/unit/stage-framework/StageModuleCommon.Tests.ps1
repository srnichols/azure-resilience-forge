#Requires -Version 7.4
#Requires -Modules Pester

# StageModule.Common.psm1, the result library of the stage-module framework.
# What this file guards, in the order of the blocks:
#   1. Get-CanonicalMeasurementName, the ONE reader of canonical-registry.json: every row, one row, $null for a name that is not canonical (a
#      name that is well formed but absent, one in the wrong letter case, a malformed one, an empty one and $null), new objects on every call.
#   2. The loader opens only the JSON registry, from an absolute path built from the module's own folder: an AST scan proves that no code of the
#      module reaches the specification, and a mini tree used from an unrelated working directory proves that no path comes from the cwd.
#   3. A missing or invalid registry raises the typed CanonicalRegistryError and never returns a list; no message carries a value of the file.
# Everything the file writes goes under $TestDrive; the modules it loads from a mini tree run in a child pwsh, so no copy replaces the real module.

BeforeDiscovery {
    # label | the file text (or bytes as base64) | the Reason | the member the error names. A text of $null is built at run time (the file is deleted).
    $valid = [ordered]@{
        schemaVersion      = 1
        measurements       = @(
            [ordered]@{ name = 'restore.requested'; unit = 'utc'; informational = $false }
            [ordered]@{ name = 'ingest.lag'; unit = 's'; informational = $true }
        )
        unavailableReasons = @('timeout', 'engine-error')
    }
    $json = { param($Mutate) $copy = $valid | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable -Depth 10; & $Mutate $copy; $copy | ConvertTo-Json -Depth 10 -Compress }
    $script:RegistryCases = @(
        @{ Label = 'the file is missing'; Text = ''; Missing = $true; Reason = 'registry-missing'; Member = '' }
        @{ Label = 'the file is empty'; Text = ''; Missing = $false; Reason = 'registry-invalid'; Member = '' }
        @{ Label = 'the file is not JSON'; Text = 'name,unit'; Missing = $false; Reason = 'registry-invalid'; Member = '' }
        @{ Label = 'the file holds a comment'; Text = '{ /* c */ "schemaVersion": 1, "measurements": [], "unavailableReasons": [] }'; Missing = $false; Reason = 'registry-invalid'; Member = '' }
        @{ Label = 'the root is an array'; Text = '[]'; Missing = $false; Reason = 'registry-invalid'; Member = '' }
        @{ Label = 'the root has no measurements'; Text = (& $json { param($c) $c.Remove('measurements') }); Missing = $false; Reason = 'registry-invalid'; Member = 'measurements' }
        @{ Label = 'measurements is empty'; Text = (& $json { param($c) $c['measurements'] = @() }); Missing = $false; Reason = 'registry-invalid'; Member = 'measurements' }
        @{ Label = 'measurements is not an array'; Text = (& $json { param($c) $c['measurements'] = 'ingest.lag' }); Missing = $false; Reason = 'registry-invalid'; Member = 'measurements' }
        @{ Label = 'a measurement row is not an object'; Text = (& $json { param($c) $c['measurements'] = @('ingest.lag') }); Missing = $false; Reason = 'registry-invalid'; Member = 'measurements' }
        @{ Label = 'a name is repeated'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 'restore.requested' }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a name starts with a capital'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 'Ingest.lag' }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a name has no dot'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 'ingest' }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a name ends with a dot'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 'ingest.lag.' }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a name has an empty segment'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 'ingest..lag' }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a name ends with a line feed'; Text = (& $json { param($c) $c['measurements'][1]['name'] = "ingest.lag`n" }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a name is not text'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 5 }); Missing = $false; Reason = 'registry-invalid'; Member = 'name' }
        @{ Label = 'a unit is in capitals'; Text = (& $json { param($c) $c['measurements'][1]['unit'] = 'S' }); Missing = $false; Reason = 'registry-invalid'; Member = 'unit' }
        @{ Label = 'a unit is empty'; Text = (& $json { param($c) $c['measurements'][1]['unit'] = '' }); Missing = $false; Reason = 'registry-invalid'; Member = 'unit' }
        @{ Label = 'a unit has 17 characters'; Text = (& $json { param($c) $c['measurements'][1]['unit'] = 'abcdefghijklmnopq' }); Missing = $false; Reason = 'registry-invalid'; Member = 'unit' }
        @{ Label = 'a unit ends with a line feed'; Text = (& $json { param($c) $c['measurements'][1]['unit'] = "s`n" }); Missing = $false; Reason = 'registry-invalid'; Member = 'unit' }
        @{ Label = 'informational is text'; Text = (& $json { param($c) $c['measurements'][1]['informational'] = 'true' }); Missing = $false; Reason = 'registry-invalid'; Member = 'informational' }
        @{ Label = 'informational is missing'; Text = (& $json { param($c) $c['measurements'][1].Remove('informational') }); Missing = $false; Reason = 'registry-invalid'; Member = 'informational' }
        @{ Label = 'a row has an unknown member'; Text = (& $json { param($c) $c['measurements'][1]['note'] = 'x' }); Missing = $false; Reason = 'registry-invalid'; Member = 'note' }
        @{ Label = 'the root has an unknown member'; Text = (& $json { param($c) $c['extra'] = 1 }); Missing = $false; Reason = 'registry-invalid'; Member = 'extra' }
        @{ Label = 'the schema version is 2'; Text = (& $json { param($c) $c['schemaVersion'] = 2 }); Missing = $false; Reason = 'registry-invalid'; Member = 'schemaVersion' }
        @{ Label = 'the schema version is missing'; Text = (& $json { param($c) $c.Remove('schemaVersion') }); Missing = $false; Reason = 'registry-invalid'; Member = 'schemaVersion' }
        @{ Label = 'unavailableReasons is not an array'; Text = (& $json { param($c) $c['unavailableReasons'] = 'timeout' }); Missing = $false; Reason = 'registry-invalid'; Member = 'unavailableReasons' }
        @{ Label = 'unavailableReasons is missing'; Text = (& $json { param($c) $c.Remove('unavailableReasons') }); Missing = $false; Reason = 'registry-invalid'; Member = 'unavailableReasons' }
        @{ Label = 'a reason has a capital'; Text = (& $json { param($c) $c['unavailableReasons'] = @('Timeout') }); Missing = $false; Reason = 'registry-invalid'; Member = 'unavailableReasons' }
        @{ Label = 'a reason is repeated'; Text = (& $json { param($c) $c['unavailableReasons'] = @('timeout', 'timeout') }); Missing = $false; Reason = 'registry-invalid'; Member = 'unavailableReasons' }
        @{ Label = 'a member is written twice'; Text = '{"schemaVersion":1,"measurements":[{"name":"ingest.lag","unit":"s","unit":"utc","informational":true}],"unavailableReasons":["timeout"]}'; Missing = $false; Reason = 'registry-invalid'; Member = 'unit' }
        @{ Label = 'the bytes are not UTF-8'; Text = ''; Base64 = [System.Convert]::ToBase64String([byte[]](0x7B, 0xFF, 0xFE, 0xFD, 0x7D)); Missing = $false; Reason = 'registry-invalid'; Member = '' }
        @{ Label = 'a value of the file is never echoed (unit)'; Text = (& $json { param($c) $c['measurements'][1]['unit'] = 'planted-value-q9x' }); Missing = $false; Reason = 'registry-invalid'; Member = 'unit'; Planted = 'q9x' }
        @{ Label = 'a value of the file is never echoed (name)'; Text = (& $json { param($c) $c['measurements'][1]['name'] = 'Planted.Value.Q9x' }); Missing = $false; Reason = 'registry-invalid'; Member = 'name'; Planted = 'q9x' }
    )
    # Every case carries every key, so that a read of a key that a case does not set is never an unset variable under strict mode.
    foreach ($case in $script:RegistryCases) {
        foreach ($key in @('Planted', 'Base64')) { if (-not $case.ContainsKey($key)) { $case[$key] = '' } }
    }
    # name | how the lookup must answer. A well-formed name that is not canonical, the wrong case, a malformed name, an empty one, $null (marker),
    # a name with an invisible character, and one with a trailing line feed all give $null.
    $script:NotCanonical = @(
        @{ Label = 'a well-formed name that is not canonical'; Candidate = 'ingest.latency' }
        @{ Label = 'the right name in capitals'; Candidate = 'INGEST.LAG' }
        @{ Label = 'the right name with a capital first letter'; Candidate = 'Ingest.lag' }
        @{ Label = 'a malformed name (no dot)'; Candidate = 'ingest' }
        @{ Label = 'the empty string'; Candidate = '' }
        @{ Label = 'the null marker'; Candidate = '<null>' }
        @{ Label = 'a zero-width space after the name'; Candidate = "ingest.lag$([char]0x200B)" }
        @{ Label = 'a soft hyphen inside the name'; Candidate = "ingest.$([char]0x00AD)lag" }
        @{ Label = 'a trailing line feed'; Candidate = "ingest.lag`n" }
        @{ Label = 'a prefix of a canonical name'; Candidate = 'restore.job' }
        @{ Label = 'the posture name with the capital D that it had before it was renamed to lowercase'; Candidate = 'posture.items.neverDrilled' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    # Recorded before the first import: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ModulePath = Join-Path $script:LibRoot 'StageModule.Common.psm1'
    $script:RegistryPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'
    $script:SurfacePath = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'surface' 'stage-surface.json'
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:ModuleFile = @('StageModule.Common.psm1', 'ScanEngine.Common.psm1', 'ScanJson.psm1')
    $script:SchemaFile = 'stage-module-result.schema.json'
    # The registry name rule of the loader is wider than the stage-result measurement name.
    $script:Contract201Name = '\A[a-z][a-z0-9]*(\.[a-z0-9]+)+\z'

    function Initialize-MiniTree {
        # The repository's relative layout with only what the module needs: a copy of the module and its two imports, the stage-result schema and the
        # registry (the text given, or none). No docs folder. Returns the root.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Parent, [AllowNull()][string]$RegistryText, [switch]$NoRegistry)
        $root = Join-Path $Parent ([guid]::NewGuid().ToString('N'))
        $lib = Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib'
        $schema = Join-Path $root 'src' 'scripts' 'dr-pipeline' 'schema'
        $catalog = Join-Path $root 'src' 'manifests' 'catalog' 'stage-modules'
        foreach ($folder in @($lib, $schema, $catalog)) { $null = New-Item -ItemType Directory -Path $folder -Force }
        foreach ($file in $script:ModuleFile) { Copy-Item -LiteralPath (Join-Path $script:LibRoot $file) -Destination $lib }
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' $script:SchemaFile) -Destination $schema
        if (-not $NoRegistry) {
            $text = if ($PSBoundParameters.ContainsKey('RegistryText')) { $RegistryText } else { [System.IO.File]::ReadAllText($script:RegistryPath) }
            [System.IO.File]::WriteAllText((Join-Path $catalog 'canonical-registry.json'), $text, $script:Utf8)
        }
        $root
    }

    function Invoke-ChildPwsh {
        # Runs a script file in a child pwsh of the same version, from a working directory that is NOT the repository.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$WorkingDirectory, [string[]]$Argument = @())
        $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
        foreach ($item in @('-NoProfile', '-NonInteractive', '-File', $ScriptPath) + $Argument) { $start.ArgumentList.Add($item) }
        $start.WorkingDirectory = $WorkingDirectory
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($start)
        $standardOutput = $process.StandardOutput.ReadToEndAsync()
        $standardError = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(180000)) { $process.Kill($true); throw 'The child pwsh did not finish within 180 seconds.' }
        $process.WaitForExit()
        [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $standardOutput.GetAwaiter().GetResult(); ErrorText = $standardError.GetAwaiter().GetResult() }
    }

    function Get-SpecificationReference {
        # The pattern scan of the module text, by syntax tree: a string that names a Markdown file, the docs folder, the specs folder or the stage-module specification.
        # A comment is no hit, because it is no string constant.
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][string]$Text)
        $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseErrors)
        if (@($parseErrors).Count -gt 0) { throw 'The module text does not parse.' }
        $strings = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        $rule = [regex]::new('(\.md(\b|\z))|((\A|[\\/])docs([\\/]|\z))|((\A|[\\/])specs([\\/]|\z))|(stage-module-specification)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        [string[]]@($strings | Where-Object { $rule.IsMatch([string]$_.Value) } | ForEach-Object { 'line {0}' -f $_.Extent.StartLineNumber })
    }

    $script:RegistryOracle = Get-Content -LiteralPath $script:RegistryPath -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
    $script:ResultSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' $script:SchemaFile
    $script:ScanSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'schemas' 'stage-module-result'
    $script:ScanFixtureRoot = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures' 'engine-results'
    $script:Stage = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')

    # A text-preserving JSON reader for the tests: strings stay text (ConvertFrom-Json would turn a timestamp into a DateTime of one of three
    # kinds and lose its text), integers are [long], other numbers [double], an object is an ordered [pscustomobject], an array an [object[]].
    function ConvertFrom-JsonElementText {
        [CmdletBinding()]
        param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)
        switch ($Element.ValueKind.ToString()) {
            'Object' {
                $map = [ordered]@{}
                foreach ($property in $Element.EnumerateObject()) { $map[$property.Name] = ConvertFrom-JsonElementText -Element $property.Value }
                return [pscustomobject]$map
            }
            'Array' {
                $items = [System.Collections.Generic.List[object]]::new()
                foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-JsonElementText -Element $item)) }
                return , $items.ToArray()
            }
            'String' { return $Element.GetString() }
            'Number' { $whole = 0L; if ($Element.TryGetInt64([ref]$whole)) { return $whole }; return $Element.GetDouble() }
            'True' { return $true }
            'False' { return $false }
            default { return $null }
        }
    }

    function Read-JsonText {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Text)
        $document = [System.Text.Json.JsonDocument]::Parse($Text)
        try { ConvertFrom-JsonElementText -Element $document.RootElement } finally { $document.Dispose() }
    }

    # The canonical text of a value read by Read-JsonText: object keys in ordinal order, no white space, a string JSON-escaped, an integer as
    # digits and another number in its round-trip form. Two values are the same document exactly when their canonical texts are equal.
    function ConvertTo-CanonicalText {
        [CmdletBinding()]
        [OutputType([string])]
        param([AllowNull()][object]$Value)
        if ($null -eq $Value) { return 'null' }
        if ($Value -is [string]) { return [System.Text.Json.JsonSerializer]::Serialize($Value, [string]) }
        if ($Value -is [bool]) { return $(if ($Value) { 'true' } else { 'false' }) }
        if ($Value -is [long] -or $Value -is [int]) { return ([long]$Value).ToString([System.Globalization.CultureInfo]::InvariantCulture) }
        if ($Value -is [double]) { return $Value.ToString('R', [System.Globalization.CultureInfo]::InvariantCulture) }
        if ($Value -is [System.Collections.IList]) { return '[' + ((@($Value | ForEach-Object { ConvertTo-CanonicalText -Value $_ })) -join ',') + ']' }
        $names = [string[]]@($Value.PSObject.Properties.Name)
        [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
        '{' + ((@($names | ForEach-Object { (ConvertTo-CanonicalText -Value $_) + ':' + (ConvertTo-CanonicalText -Value $Value.$_) })) -join ',') + '}'
    }

    function ConvertTo-ResultText {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][object]$InputObject)
        ConvertTo-ScanJson -InputObject $InputObject -Depth 20 -Compress
    }

    function Test-AgainstSchema {
        # The independent oracle: the text against a schema file by Test-Json, never through the module under test.
        [CmdletBinding()]
        [OutputType([bool])]
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$SchemaPath)
        [bool](Test-Json -Json $Text -Schema ([System.IO.File]::ReadAllText($SchemaPath)) -ErrorAction SilentlyContinue)
    }

    function Get-BaseResultArgument {
        # The arguments of a valid complete result of a restore module, with fixed times so that two calls give the same text.
        [CmdletBinding()]
        [OutputType([hashtable])]
        param()
        @{
            Stage         = 'restore'
            ModuleId      = 'example-restore-provider'
            ModuleVersion = '0.1.0'
            CoverageState = 'complete'
            Scope         = @{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            StartedAt     = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc)
            CompletedAt   = [datetime]::new(2026, 10, 22, 8, 10, 12, [System.DateTimeKind]::Utc)
        }
    }

    function Invoke-NewResult {
        # New-StageModuleResult over the base arguments with the edits applied (a $null edit removes the argument).
        [CmdletBinding()]
        param([hashtable]$Override = @{})
        $arguments = Get-BaseResultArgument
        foreach ($key in @($Override.Keys)) { if ($null -eq $Override[$key]) { $arguments.Remove($key) } else { $arguments[$key] = $Override[$key] } }
        New-StageModuleResult @arguments
    }

    function Get-TokenText {
        # Token-shaped text built at run time from fragments that are not secret-shaped alone, so that no commit holds the literal.
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][ValidateSet('jwt', 'sig', 'key')][string]$Kind)
        switch ($Kind) {
            'jwt' { (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.') }
            'sig' { 'https://store.example/c/b?sv=2024-01-01&' + 'sig' + '=' + ('Xk3b9Qp2' + 'Lm7Zt5Vw' + '8Rj1Hs4D') }
            'key' { 'DefaultEndpointsProtocol=https;' + 'AccountKey' + '=' + ('QUJDREVGR0hJ' + 'SktMTU5PUFFS' + 'U1RVVldY') }
        }
    }

    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module $script:ModulePath -ErrorAction Stop
}

AfterAll {
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported unless they are in the top-level table.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'Get-CanonicalMeasurementName: the rows' {
    It 'returns every row of the registry, in the order of the file, with no -Name' {
        $rows = @(Get-CanonicalMeasurementName)
        $rows.Count | Should -Be @($script:RegistryOracle.measurements).Count
        for ($index = 0; $index -lt $rows.Count; $index++) {
            $rows[$index].Name | Should -BeExactly $script:RegistryOracle.measurements[$index].name
            $rows[$index].Unit | Should -BeExactly $script:RegistryOracle.measurements[$index].unit
            $rows[$index].Informational | Should -Be $script:RegistryOracle.measurements[$index].informational
        }
    }

    It 'gives a row exactly the members Name, Unit and Informational, with their types' {
        foreach ($row in @(Get-CanonicalMeasurementName)) {
            ($row.PSObject.Properties.Name -join '|') | Should -BeExactly 'Name|Unit|Informational'
            $row.Name | Should -BeOfType ([string])
            $row.Unit | Should -BeOfType ([string])
            $row.Informational | Should -BeOfType ([bool])
        }
    }

    It 'lists ingest.lag (unit s, informational) and restore.warmshell.swap (unit s, not informational)' {
        $byName = @{}
        foreach ($row in @(Get-CanonicalMeasurementName)) { $byName[$row.Name] = $row }
        $byName['ingest.lag'].Unit | Should -BeExactly 's'
        $byName['ingest.lag'].Informational | Should -BeTrue
        $byName['restore.warmshell.swap'].Unit | Should -BeExactly 's'
        $byName['restore.warmshell.swap'].Informational | Should -BeFalse
    }

    It 'marks no other row informational than ingest.lag' {
        @(Get-CanonicalMeasurementName | Where-Object { $_.Informational } | ForEach-Object { $_.Name }) | Should -Be @('ingest.lag')
    }

    It 'returns the one row of -Name ingest.lag, a single object' {
        $row = Get-CanonicalMeasurementName -Name 'ingest.lag'
        $row | Should -Not -BeNullOrEmpty
        @($row).Count | Should -Be 1
        $row.Name | Should -BeExactly 'ingest.lag'
        $row.Unit | Should -BeExactly 's'
        $row.Informational | Should -BeTrue
    }

    It 'returns the row of -Name restore.job.duration with the unit s' {
        $row = Get-CanonicalMeasurementName -Name 'restore.job.duration'
        $row.Unit | Should -BeExactly 's'
        $row.Informational | Should -BeFalse
    }

    It 'returns the row of -Name posture.items.neverdrilled with the unit count, and none for the spelling that had a capital D' {
        $row = Get-CanonicalMeasurementName -Name 'posture.items.neverdrilled'
        $row | Should -Not -BeNullOrEmpty
        $row.Name | Should -BeExactly 'posture.items.neverdrilled'
        $row.Unit | Should -BeExactly 'count'
        $row.Informational | Should -BeFalse
        $null -eq (Get-CanonicalMeasurementName -Name 'posture.items.neverDrilled') | Should -BeTrue
    }

    It 'returns $null for <Label>' -ForEach $script:NotCanonical {
        $candidate = if ($Candidate -ceq '<null>') { $null } else { $Candidate }
        $answer = Get-CanonicalMeasurementName -Name $candidate
        $null -eq $answer | Should -BeTrue -Because 'a name that is not canonical is never every row and never a row'
    }

    It 'asks whether -Name was bound, not whether it holds a value: a variable that is $null is no request for every row' {
        $nothing = $null
        $answer = Get-CanonicalMeasurementName -Name $nothing
        $null -eq $answer | Should -BeTrue
        $empty = ''
        $null -eq (Get-CanonicalMeasurementName -Name $empty) | Should -BeTrue
    }

    It 'compares the name ordinally: a letter case or a culture does not make a name canonical' {
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $null -eq (Get-CanonicalMeasurementName -Name 'INGEST.LAG') | Should -BeTrue
            (Get-CanonicalMeasurementName -Name 'ingest.lag').Name | Should -BeExactly 'ingest.lag'
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    }

    It 'hands out new objects on every call: editing a returned row changes nothing the next call returns' {
        $first = @(Get-CanonicalMeasurementName)
        $first[0].Unit = 'edited'
        $first[0].Informational = $true
        $first[0] | Add-Member -NotePropertyName Extra -NotePropertyValue 1
        $second = @(Get-CanonicalMeasurementName)
        $second[0].Unit | Should -Not -Be 'edited'
        $second[0].Informational | Should -BeFalse
        $second[0].PSObject.Properties.Name | Should -Not -Contain 'Extra'
        $one = Get-CanonicalMeasurementName -Name 'ingest.lag'
        $one.Unit = 'edited'
        (Get-CanonicalMeasurementName -Name 'ingest.lag').Unit | Should -BeExactly 's'
        [object]::ReferenceEquals($first[0], $second[0]) | Should -BeFalse
    }
}

Describe 'the registry loader: only the JSON registry, only from the module folder' {
    It 'is private: the module exports no loader and no second reader' {
        (Get-Module StageModule.Common).ExportedFunctions.Keys | Should -Not -Contain 'Read-CanonicalRegistry'
        (Get-Command -Module StageModule.Common -Name 'Read-CanonicalRegistry' -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
    }

    It 'holds no string that reaches the specification, the docs folder or a Markdown file (syntax-tree scan)' {
        @(Get-SpecificationReference -Text ([System.IO.File]::ReadAllText($script:ModulePath))).Count | Should -Be 0
    }

    It 'finds a planted copy of the module that opens the specification' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath) + "`n" + '$planted = Get-Content (Join-Path $PSScriptRoot ''..\..\..\..\src\docs\specs\stage-module-specification.md'')' + "`n"
        @(Get-SpecificationReference -Text $text).Count | Should -BeGreaterThan 0
    }

    It 'finds each way a copy can reach the specification: <Label>' -ForEach @(
        @{ Label = 'a Markdown file name'; Line = '$a = ''notes.md''' }
        @{ Label = 'the docs folder as a bare word'; Line = '$a = Join-Path $PSScriptRoot docs' }
        @{ Label = 'the docs folder inside a path'; Line = '$a = ''..\docs\x''' }
        @{ Label = 'the specs folder'; Line = '$a = "specs/$name"' }
        @{ Label = 'the specification name'; Line = '$a = ''stage-module-specification''' }
    ) {
        @(Get-SpecificationReference -Text ($Line + "`n")).Count | Should -BeGreaterThan 0
    }

    It 'takes a comment for no hit' {
        $text = "# reads docs\specs\stage-module-specification.md in a comment only`n" + '$a = 1' + "`n"
        @(Get-SpecificationReference -Text $text).Count | Should -Be 0
    }

    It 'builds its path from its own folder: a mini tree with no docs folder, used from an unrelated working directory, returns every row' {
        $root = Initialize-MiniTree -Parent $TestDrive
        Test-Path -LiteralPath (Join-Path $root 'docs') | Should -BeFalse
        $unrelated = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $unrelated
        $driver = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($driver, @'
param([string]$Module)
$ErrorActionPreference = 'Stop'
Import-Module -Name $Module
[pscustomobject]@{ Cwd = (Get-Location).Path; Count = @(Get-CanonicalMeasurementName).Count; One = (Get-CanonicalMeasurementName -Name 'ingest.lag').Unit } | ConvertTo-Json -Compress
'@, $script:Utf8)
        $run = Invoke-ChildPwsh -ScriptPath $driver -WorkingDirectory $unrelated -Argument @((Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1'))
        $run.ExitCode | Should -Be 0 -Because $run.ErrorText
        $answer = $run.Output | ConvertFrom-Json
        $answer.Cwd | Should -BeExactly $unrelated
        $answer.Count | Should -Be @($script:RegistryOracle.measurements).Count
        $answer.One | Should -BeExactly 's'
    }

    It 'reads the registry of its own tree and not the one of the repository: a planted registry changes the answer' {
        $text = ([System.IO.File]::ReadAllText($script:RegistryPath)) -replace '"name": "ingest.lag",\s*"unit": "s"', '"name": "ingest.lag", "unit": "ms"'
        $text | Should -Not -BeExactly ([System.IO.File]::ReadAllText($script:RegistryPath))
        $root = Initialize-MiniTree -Parent $TestDrive -RegistryText $text
        $driver = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($driver, "param([string]`$Module)`nImport-Module -Name `$Module`n(Get-CanonicalMeasurementName -Name 'ingest.lag').Unit`n", $script:Utf8)
        $run = Invoke-ChildPwsh -ScriptPath $driver -WorkingDirectory $TestDrive -Argument @((Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1'))
        $run.ExitCode | Should -Be 0 -Because $run.ErrorText
        $run.Output.Trim() | Should -BeExactly 'ms'
    }
}

Describe 'the registry: a missing or invalid file' -ForEach @(, @{ Cases = $script:RegistryCases }) {
    BeforeAll {
        # One child process for every case: the case table is written as JSON, the child rewrites the registry of a mini tree for each case,
        # calls the reader both ways and reports what it saw. No answer is a list: a case that returned rows fails below.
        $root = Initialize-MiniTree -Parent $TestDrive
        $registry = Join-Path $root 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'
        $caseFile = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '-cases.json')
        $items = @($Cases | ForEach-Object {
                $bytes = if ($_.Base64) { $_.Base64 } else { [System.Convert]::ToBase64String($script:Utf8.GetBytes([string]$_.Text)) }
                [ordered]@{ label = [string]$_.Label; missing = [bool]$_.Missing; bytes = $bytes }
            })
        [System.IO.File]::WriteAllText($caseFile, ($items | ConvertTo-Json -Depth 5 -Compress), $script:Utf8)
        $driver = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($driver, @'
param([string]$Module, [string]$Registry, [string]$Cases)
$ErrorActionPreference = 'Stop'
Import-Module -Name $Module
$answers = [System.Collections.Generic.List[object]]::new()
foreach ($case in @(Get-Content -LiteralPath $Cases -Raw | ConvertFrom-Json)) {
    if ($case.missing) { Remove-Item -LiteralPath $Registry -Force -ErrorAction SilentlyContinue }
    else { [System.IO.File]::WriteAllBytes($Registry, [System.Convert]::FromBase64String($case.bytes)) }
    foreach ($form in @('all', 'one')) {
        $threw = $false; $errorId = ''; $type = ''; $reason = ''; $member = ''; $message = ''; $count = -1
        try { $result = if ($form -eq 'all') { @(Get-CanonicalMeasurementName) } else { @(Get-CanonicalMeasurementName -Name 'ingest.lag') }; $count = $result.Count }
        catch {
            $threw = $true; $errorId = $_.FullyQualifiedErrorId; $type = $_.Exception.GetType().Name; $message = $_.Exception.Message
            $reason = [string]$_.Exception.Reason; $member = [string]$_.Exception.Member
        }
        $answers.Add([pscustomobject]@{ label = $case.label; form = $form; threw = $threw; errorId = $errorId; type = $type; reason = $reason; member = $member; message = $message; count = $count })
    }
}
$answers | ConvertTo-Json -Depth 4 -Compress
'@, $script:Utf8)
        $run = Invoke-ChildPwsh -ScriptPath $driver -WorkingDirectory $TestDrive -Argument @((Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1'), $registry, $caseFile)
        if ($run.ExitCode -ne 0) { throw "The child run failed: $($run.ErrorText)" }
        $script:Answer = @($run.Output | ConvertFrom-Json)
    }

    It 'raises CanonicalRegistryError and returns no list when <Label>' -ForEach $Cases {
        $own = @($script:Answer | Where-Object { $_.label -ceq $Label })
        $own.Count | Should -Be 2
        foreach ($answer in $own) {
            $answer.threw | Should -BeTrue -Because "the $($answer.form) form returned $($answer.count) row(s)"
            $answer.errorId | Should -BeExactly 'CanonicalRegistryError'
            $answer.type | Should -BeExactly 'CanonicalRegistryError'
            $answer.reason | Should -BeExactly $Reason
            $answer.member | Should -BeExactly $Member
            $answer.count | Should -Be -1
            if ($Planted) { $answer.message | Should -Not -Match $Planted }
        }
    }
}

BeforeDiscovery {
    # The valid corpus, one case for each file: a file that is added later becomes a test of its own.
    $script:ValidCorpus = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'schemas' 'stage-module-result' 'valid') -Filter '*.json' -File | Sort-Object Name | ForEach-Object { @{ Name = $_.Name } })
    # label | name | unit | value | the member that the refusal must name. Every row is one edit of a valid measurement.
    $script:MeasurementRefusal = @(
        @{ Label = 'a name with a capital'; Name = 'Restore.job.duration'; Unit = 's'; Value = 5; Member = 'name' }
        @{ Label = 'a name with no dot'; Name = 'restore'; Unit = 's'; Value = 5; Member = 'name' }
        @{ Label = 'a name with an empty segment'; Name = 'restore..duration'; Unit = 's'; Value = 5; Member = 'name' }
        @{ Label = 'a name that ends with a dot'; Name = 'restore.job.'; Unit = 's'; Value = 5; Member = 'name' }
        @{ Label = 'a name with a hyphen'; Name = 'restore.job-duration'; Unit = 's'; Value = 5; Member = 'name' }
        @{ Label = 'a name that ends with a line feed'; Name = "restore.job.duration`n"; Unit = 's'; Value = 5; Member = 'name' }
        @{ Label = 'the posture name with the capital D that it had before it was renamed to lowercase'; Name = 'posture.items.neverDrilled'; Unit = 'count'; Value = 3; Member = 'name' }
        @{ Label = 'a canonical duration with the unit ms'; Name = 'restore.job.duration'; Unit = 'ms'; Value = 5; Member = 'unit' }
        @{ Label = 'a canonical timestamp with the unit s and a number'; Name = 'restore.requested'; Unit = 's'; Value = 5; Member = 'unit' }
        @{ Label = 'a canonical count with the unit s'; Name = 'posture.items.protected'; Unit = 's'; Value = 5; Member = 'unit' }
        @{ Label = 'a canonical unit in capitals'; Name = 'restore.job.duration'; Unit = 'S'; Value = 5; Member = 'unit' }
        @{ Label = 'a utc value that is a number'; Name = 'restore.requested'; Unit = 'utc'; Value = 5; Member = 'value' }
        @{ Label = 'a utc value with an offset'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-10-22T10:00:00+02:00'; Member = 'value' }
        @{ Label = 'a utc value with the zero offset'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-10-22T08:00:00+00:00'; Member = 'value' }
        @{ Label = 'a utc value that is not a real date'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-02-30T00:00:00Z'; Member = 'value' }
        @{ Label = 'a utc value that is only a date'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-10-22'; Member = 'value' }
        @{ Label = 'a utc value that ends with a line feed'; Name = 'restore.requested'; Unit = 'utc'; Value = "2026-10-22T08:00:00Z`n"; Member = 'value' }
        @{ Label = 'a utc value with a lower-case z'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-10-22T08:00:00z'; Member = 'value' }
        @{ Label = 'a utc value with a leap second'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-10-22T08:00:60Z'; Member = 'value' }
        @{ Label = 'a text value with the unit s'; Name = 'restore.job.duration'; Unit = 's'; Value = '612.4'; Member = 'value' }
        @{ Label = 'a text value with a unit that no registry names'; Name = 'ingest.latency'; Unit = 'ms'; Value = '5'; Member = 'value' }
        @{ Label = 'a boolean value'; Name = 'ingest.latency'; Unit = 'ms'; Value = $true; Member = 'value' }
        @{ Label = 'a value that is not a number (NaN)'; Name = 'ingest.latency'; Unit = 'ms'; Value = [double]::NaN; Member = 'value' }
        @{ Label = 'a value that is infinite'; Name = 'ingest.latency'; Unit = 'ms'; Value = [double]::PositiveInfinity; Member = 'value' }
        @{ Label = 'the unit written UTC with a timestamp text'; Name = 'ingest.latency'; Unit = 'UTC'; Value = '2026-10-22T08:00:00Z'; Member = 'value' }
        @{ Label = 'the unit written Utc with a timestamp text'; Name = 'ingest.latency'; Unit = 'Utc'; Value = '2026-10-22T08:00:00Z'; Member = 'value' }
        @{ Label = 'the unit written utc and a space with a timestamp text'; Name = 'ingest.latency'; Unit = 'utc '; Value = '2026-10-22T08:00:00Z'; Member = 'value' }
    )
    # name | unit | value: a measurement that must be accepted.
    $script:MeasurementAccept = @(
        @{ Label = 'a canonical duration'; Name = 'restore.job.duration'; Unit = 's'; Value = 612.4 }
        @{ Label = 'a canonical timestamp'; Name = 'restore.requested'; Unit = 'utc'; Value = '2026-10-22T08:00:00Z' }
        @{ Label = 'a canonical timestamp with seven fractional digits'; Name = 'restore.job.completed'; Unit = 'utc'; Value = '2026-10-22T08:10:12.1234567Z' }
        @{ Label = 'a canonical timestamp with nine fractional digits'; Name = 'restore.job.started'; Unit = 'utc'; Value = '2026-10-22T08:00:20.123456789Z' }
        @{ Label = 'a canonical count'; Name = 'posture.items.protected'; Unit = 'count'; Value = 0 }
        @{ Label = 'the posture name that was renamed to lowercase'; Name = 'posture.items.neverdrilled'; Unit = 'count'; Value = 3 }
        @{ Label = 'the informational lag'; Name = 'ingest.lag'; Unit = 's'; Value = 120 }
        @{ Label = 'a well-formed name that is not canonical, with any unit'; Name = 'ingest.latency'; Unit = 'MB/s'; Value = 12 }
        @{ Label = 'a name that is not canonical, with the unit written UTC and a number'; Name = 'ingest.latency'; Unit = 'UTC'; Value = 12 }
        @{ Label = 'a name that is not canonical, with the unit utc and a space and a number'; Name = 'ingest.latency'; Unit = 'utc '; Value = 12 }
        @{ Label = 'a name that is not canonical, with the exact unit utc and a timestamp'; Name = 'ingest.latency'; Unit = 'utc'; Value = '2026-10-22T08:00:00Z' }
        @{ Label = 'a value of type int'; Name = 'ingest.latency'; Unit = 'count'; Value = [int]7 }
        @{ Label = 'a value of type decimal'; Name = 'ingest.latency'; Unit = 'count'; Value = [decimal]7.5 }
        @{ Label = 'a value of type single'; Name = 'ingest.latency'; Unit = 'count'; Value = [single]0.5 }
        @{ Label = 'a value above the range of a long'; Name = 'ingest.latency'; Unit = 'count'; Value = [System.Numerics.BigInteger]::Pow(2, 70) }
    )
    # label | the mutation of the base arguments | whether PowerShell refuses it before the function runs (a parameter rule) or the function does.
    $script:ResultRefusal = @(
        @{ Label = 'an unknown stage'; Edit = @{ Stage = 'recover' }; Binding = $true }
        @{ Label = 'a stage in another letter case'; Edit = @{ Stage = 'Restore' }; Binding = $true }
        @{ Label = 'a module id with a capital'; Edit = @{ ModuleId = 'Example' }; Binding = $true }
        @{ Label = 'a module id of 65 characters'; Edit = @{ ModuleId = ('a' * 65) }; Binding = $true }
        @{ Label = 'a module id that ends with a line feed'; Edit = @{ ModuleId = "example`n" }; Binding = $true }
        @{ Label = 'a mode that is neither gate nor advisory'; Edit = @{ Mode = 'both' }; Binding = $true }
        @{ Label = 'an unknown coverage state'; Edit = @{ CoverageState = 'done' }; Binding = $true }
        @{ Label = 'an empty module version'; Edit = @{ ModuleVersion = '' }; Binding = $true }
        @{ Label = 'an unknown maturity'; Edit = @{ Maturity = 'alpha' }; Binding = $true }
        @{ Label = 'a module class that is not a token'; Edit = @{ ModuleClass = 'Bad Class' }; Binding = $true }
        @{ Label = 'a fraction above 1'; Edit = @{ Fraction = 1.5 }; Binding = $true }
        @{ Label = 'a negative estimated cost'; Edit = @{ EstimatedUsd = -1 }; Binding = $true }
        @{ Label = 'a negative measured cost'; Edit = @{ MeasuredUsd = -0.5 }; Binding = $true }
        @{ Label = 'a start after the end'; Edit = @{ StartedAt = [datetime]::new(2026, 10, 22, 9, 0, 0, [System.DateTimeKind]::Utc) }; Binding = $false }
        @{ Label = 'a skipped state with no reason'; Edit = @{ CoverageState = 'skipped'; Scope = $null }; Binding = $false }
        @{ Label = 'an unavailable state with no reason'; Edit = @{ CoverageState = 'unavailable'; Scope = $null }; Binding = $false }
        @{ Label = 'a complete state with no scope'; Edit = @{ Scope = $null }; Binding = $false }
        @{ Label = 'a partial state with no scope'; Edit = @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = $null }; Binding = $false }
        @{ Label = 'a complete state that inspected fewer than the total'; Edit = @{ Scope = @{ unit = 'restored-ref'; total = 2; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }; Binding = $false }
        @{ Label = 'a complete state with a fraction below 1'; Edit = @{ Fraction = 0.5 }; Binding = $false }
        @{ Label = 'a scope with a missing member'; Edit = @{ Scope = @{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = 0; timedOut = 0 } }; Binding = $false }
        @{ Label = 'a scope with a negative count'; Edit = @{ Scope = @{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = -1; timedOut = 0; failed = 0 } }; Binding = $false }
        @{ Label = 'a not-applicable result that carries a finding'; Edit = @{ CoverageState = 'not-applicable'; Reason = 'no-matching-workload'; Scope = $null; Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'posture'; title = 'x' }) }; Binding = $false }
        @{ Label = 'a finding with an unknown severity'; Edit = @{ Finding = @(@{ id = 'f-1'; severity = 'urgent'; category = 'posture'; title = 'x' }) }; Binding = $false }
        @{ Label = 'a finding with an unknown category'; Edit = @{ Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'storage'; title = 'x' }) }; Binding = $false }
        @{ Label = 'an advisory finding that is not info'; Edit = @{ Finding = @(@{ id = 'f-1'; severity = 'high'; category = 'advisory'; title = 'x' }) }; Binding = $false }
        @{ Label = 'a finding with a member that the stage-result contract does not define'; Edit = @{ Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'posture'; title = 'x'; note = 'y' }) }; Binding = $false }
        @{ Label = 'a finding with no title'; Edit = @{ Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'posture' }) }; Binding = $false }
        @{ Label = 'a finding with an empty id'; Edit = @{ Finding = @(@{ id = ''; severity = 'low'; category = 'posture'; title = 'x' }) }; Binding = $false }
        @{ Label = 'a finding with a confidence above 1'; Edit = @{ Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'posture'; title = 'x'; confidence = 1.5 }) }; Binding = $false }
        @{ Label = 'a measurement with a bad name'; Edit = @{ Measurement = @(@{ name = 'Bad'; value = 1; unit = 's'; source = 'platform'; observedAt = '2026-10-22T08:00:00Z' }) }; Binding = $false }
        @{ Label = 'a measurement with a member that the stage-result contract does not define'; Edit = @{ Measurement = @(@{ name = 'ingest.lag'; value = 1; unit = 's'; source = 'platform'; observedAt = '2026-10-22T08:00:00Z'; tag = 'x' }) }; Binding = $false }
        @{ Label = 'a measurement with no observedAt'; Edit = @{ Measurement = @(@{ name = 'ingest.lag'; value = 1; unit = 's'; source = 'platform' }) }; Binding = $false }
        @{ Label = 'a canonical measurement with the wrong unit'; Edit = @{ Measurement = @(@{ name = 'restore.job.duration'; value = 1; unit = 'ms'; source = 'platform'; observedAt = '2026-10-22T08:00:00Z' }) }; Binding = $false }
        @{ Label = 'an in-guest measurement from a restore module'; Edit = @{ Measurement = @(@{ name = 'ingest.lag'; value = 1; unit = 's'; source = 'in-guest'; observedAt = '2026-10-22T08:00:00Z' }) }; Binding = $false }
        @{ Label = 'a measurement whose source is human'; Edit = @{ Measurement = @(@{ name = 'ingest.lag'; value = 1; unit = 's'; source = 'human'; observedAt = '2026-10-22T08:00:00Z' }) }; Binding = $false }
    )
    # label | the mutation of the base arguments | the words of the builder's own check, which names the member at fault (the final check of the
    # built result refuses the same results with other words).
    $script:BuilderMessageCase = @(
        @{ Label = 'a skipped state with no reason'; Edit = @{ CoverageState = 'skipped'; Scope = $null }; Message = "*'skipped' needs a reason*" }
        @{ Label = 'an unavailable state with no reason'; Edit = @{ CoverageState = 'unavailable'; Scope = $null }; Message = "*'unavailable' needs a reason*" }
        @{ Label = 'a complete state with a fraction below 1'; Edit = @{ Fraction = 0.5 }; Message = '*A complete result has a fraction of 1*' }
        @{ Label = 'a scope with a negative count'; Edit = @{ Scope = @{ unit = 'restored-ref'; total = 1; inspected = 1; skipped = -1; timedOut = 0; failed = 0 } }; Message = "*The scope 'skipped' must be a non-negative whole number*" }
    )
}

Describe 'New-StageMeasurement' {
    It 'builds {name, value, unit, source, observedAt}, in that order, with the text of the timestamp in UTC with a Z' {
        $offset = [datetimeoffset]::new(2026, 10, 22, 10, 10, 12, 123, [timespan]::FromHours(2)).AddTicks(4567)
        $measurement = New-StageMeasurement -Name 'restore.job.duration' -Value 612.4 -Unit 's' -Source platform -ObservedAt $offset
        ($measurement.PSObject.Properties.Name -join '|') | Should -BeExactly 'name|value|unit|source|observedAt'
        $measurement.name | Should -BeExactly 'restore.job.duration'
        $measurement.value | Should -Be 612.4
        $measurement.unit | Should -BeExactly 's'
        $measurement.source | Should -BeExactly 'platform'
        $measurement.observedAt | Should -BeExactly '2026-10-22T08:10:12.1234567Z'
    }

    It 'stamps the current time when -ObservedAt is not given' {
        $before = [datetimeoffset]::UtcNow
        $measurement = New-StageMeasurement -Name 'ingest.lag' -Value 1 -Unit 's' -Source forge-timer
        $stamp = [datetimeoffset]::ParseExact($measurement.observedAt, 'o', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None)
        $stamp | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        $stamp | Should -BeLessOrEqual ([datetimeoffset]::UtcNow.AddSeconds(1))
        $measurement.observedAt | Should -Match '\Z' -Because 'the text is UTC'
        $measurement.observedAt | Should -Match 'Z\z'
    }

    It 'accepts <Label>' -ForEach $script:MeasurementAccept {
        $measurement = New-StageMeasurement -Name $Name -Value $Value -Unit $Unit -Source platform -ObservedAt ([datetimeoffset]::new(2026, 10, 22, 8, 0, 0, [timespan]::Zero))
        $measurement.name | Should -BeExactly $Name
        $measurement.unit | Should -BeExactly $Unit
        if ($Value -is [string]) { $measurement.value | Should -BeExactly $Value } else { $measurement.value | Should -Be $Value }
    }

    It 'refuses <Label>, naming the member <Member>' -ForEach $script:MeasurementRefusal {
        $failure = $null
        try { $null = New-StageMeasurement -Name $Name -Value $Value -Unit $Unit -Source platform }
        catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty -Because 'the measurement is invalid'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageModuleResultInvalid'
        $failure.Exception.Message | Should -Match ('member ' + $Member)
    }

    It 'refuses the old spelling posture.items.neverDrilled as a malformed name, not as a canonical one' {
        $failure = $null
        try { $null = New-StageMeasurement -Name 'posture.items.neverDrilled' -Value 3 -Unit 'count' -Source platform }
        catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageModuleResultInvalid'
        $failure.Exception.Message | Should -Match 'member name must be lowercase letters and digits in dotted segments'
        $failure.Exception.Message | Should -Not -Match 'canonical name'
    }

    It 'accepts posture.items.neverdrilled with its canonical unit count and refuses another unit for it, naming the member unit' {
        $measurement = New-StageMeasurement -Name 'posture.items.neverdrilled' -Value 3 -Unit 'count' -Source platform
        $measurement.name | Should -BeExactly 'posture.items.neverdrilled'
        $measurement.value | Should -Be 3
        $measurement.unit | Should -BeExactly 'count'
        $failure = $null
        try { $null = New-StageMeasurement -Name 'posture.items.neverdrilled' -Value 3 -Unit 's' -Source platform }
        catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty -Because 'the unit of a canonical name is the registry unit'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageModuleResultInvalid'
        $failure.Exception.Message | Should -Match 'member unit'
    }

    It 'refuses a source that is not platform, forge-timer or in-guest' -ForEach @(
        @{ Source = 'human' }
        @{ Source = 'Platform' }
        @{ Source = 'forge-timer ' }
    ) {
        { New-StageMeasurement -Name 'ingest.lag' -Value 1 -Unit 's' -Source $Source } | Should -Throw
    }

    It 'refuses a source that is a valid one with <Label> added, with StageModuleResultInvalid naming the member source: the ordinal check after ValidateSet' -ForEach @(
        @{ Label = 'a soft hyphen at the end'; Source = ('platform' + [char]0x00AD) }
        @{ Label = 'a zero-width space at the end'; Source = ('platform' + [char]0x200B) }
        @{ Label = 'a soft hyphen inside'; Source = ('forge' + [char]0x00AD + '-timer') }
        @{ Label = 'a zero-width space at the start'; Source = ([char]0x200B + 'in-guest') }
    ) {
        # The premise: ValidateSet compares with the culture, so on a runtime with ICU it lets such a source through and only the ordinal check of
        # the function refuses it. With the invariant-globalization mode every compare is ordinal and ValidateSet refuses first, with a binding error.
        $standIn = & { param([ValidateSet('platform', 'forge-timer', 'in-guest', IgnoreCase = $false)][string]$Source) $Source } -Source 'platform'
        $standIn | Should -BeExactly 'platform'
        $letsThrough = $true
        try { $null = & { param([ValidateSet('platform', 'forge-timer', 'in-guest', IgnoreCase = $false)][string]$Source) $Source } -Source $Source }
        catch { $letsThrough = $false }

        $failure = $null
        try { $null = New-StageMeasurement -Name 'ingest.lag' -Value 1 -Unit 's' -Source $Source }
        catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty -Because 'a source with an invisible character is not one of the three'
        if ($letsThrough) {
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageModuleResultInvalid' -Because 'ValidateSet let it through here, so the function must refuse it'
            $failure.Exception.Message | Should -Match 'member source'
        }
    }

    It 'refuses a missing value and an empty unit before the function runs' {
        { New-StageMeasurement -Name 'ingest.lag' -Value $null -Unit 's' -Source platform } | Should -Throw
        { New-StageMeasurement -Name 'ingest.lag' -Value 1 -Unit '' -Source platform } | Should -Throw
    }

    It 'writes a value above the range of a long with its exact digits' {
        $measurement = New-StageMeasurement -Name 'ingest.latency' -Value ([System.Numerics.BigInteger]::Pow(2, 70)) -Unit 'count' -Source platform
        (ConvertTo-ResultText -InputObject $measurement) | Should -Match '"value":1180591620717411303424,'
    }

    It 'does not echo what the caller passed: a unit that is refused is not in the message' {
        $failure = $null
        try { $null = New-StageMeasurement -Name 'restore.job.duration' -Value 1 -Unit 'planted-unit-q9x' -Source platform }
        catch { $failure = $_ }
        $failure.Exception.Message | Should -Not -Match 'q9x'
    }

    It 'builds its timestamps with the invariant culture and calendar, whatever the culture of the thread' -ForEach @(
        @{ Culture = 'th-TH' }
        @{ Culture = 'ar-SA' }
        @{ Culture = 'tr-TR' }
    ) {
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $measurement = New-StageMeasurement -Name 'ingest.lag' -Value 1.5 -Unit 's' -Source platform -ObservedAt ([datetimeoffset]::new(2026, 10, 22, 8, 0, 0, [timespan]::Zero))
            $measurement.observedAt | Should -BeExactly '2026-10-22T08:00:00.0000000Z'
            (ConvertTo-ResultText -InputObject $measurement) | Should -Match '"value":1\.5,'
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    }
}

Describe 'New-StageModuleResult' {
    It 'builds a complete native result that Test-StageModuleResult and the stage-result schema both accept' {
        $result = Invoke-NewResult
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
        $check.Warnings.Count | Should -Be 0
        Test-AgainstSchema -Text (ConvertTo-ResultText -InputObject $result) -SchemaPath $script:ResultSchemaPath | Should -BeTrue
    }

    It 'gives the members in the order of the contract, with findings and measurements always arrays and no scores' {
        $result = Invoke-NewResult
        ($result.PSObject.Properties.Name -join '|') | Should -BeExactly 'schemaVersion|stage|module|mode|required|startedAt|completedAt|durationMs|coverage|findings|measurements'
        $result.schemaVersion | Should -BeExactly '2.0'
        ($result.module.PSObject.Properties.Name -join '|') | Should -BeExactly 'id|version|sources'
        $text = ConvertTo-ResultText -InputObject $result
        $text | Should -Match '"findings":\[\],"measurements":\[\]'
        $text | Should -Not -Match 'scores'
    }

    It 'stamps the mode and the required flag, and defaults to advisory and not required' {
        $default = Invoke-NewResult
        $default.mode | Should -BeExactly 'advisory'
        $default.required | Should -BeFalse
        $stamped = Invoke-NewResult -Override @{ Mode = 'gate'; Required = $true }
        $stamped.mode | Should -BeExactly 'gate'
        $stamped.required | Should -BeTrue
    }

    It 'writes the times in UTC with a Z and derives durationMs from them' {
        $result = Invoke-NewResult
        $result.startedAt | Should -BeExactly '2026-10-22T08:00:00.0000000Z'
        $result.completedAt | Should -BeExactly '2026-10-22T08:10:12.0000000Z'
        $result.durationMs | Should -Be 612000
        $result.durationMs | Should -BeOfType ([long])
    }

    It 'converts a local time and an offset time to the same instant in UTC' {
        $arguments = Get-BaseResultArgument
        $arguments.StartedAt = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime()
        $result = New-StageModuleResult @arguments
        $result.startedAt | Should -BeExactly '2026-10-22T08:00:00.0000000Z'
    }

    It 'gives two calls with the same input the same text' {
        $first = ConvertTo-ResultText -InputObject (Invoke-NewResult)
        $second = ConvertTo-ResultText -InputObject (Invoke-NewResult)
        $second | Should -BeExactly $first
    }

    It 'accepts every stage' -ForEach @(
        @{ StageName = 'protect' }, @{ StageName = 'deploy' }, @{ StageName = 'restore' }, @{ StageName = 'integrity' },
        @{ StageName = 'scan' }, @{ StageName = 'functional' }, @{ StageName = 'score' }, @{ StageName = 'respond' }
    ) {
        $arguments = Get-BaseResultArgument
        $arguments.Stage = $StageName
        $result = New-StageModuleResult @arguments
        $result.stage | Should -BeExactly $StageName
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'builds every coverage state with the members the stage-result contract needs for it' {
        $partial = Invoke-NewResult -Override @{ CoverageState = 'partial'; Reason = 'timeout'; Scope = @{ unit = 'blobs'; total = 40; inspected = 30; skipped = 2; timedOut = 6; failed = 2 } }
        $partial.coverage.state | Should -BeExactly 'partial'
        $partial.coverage.fraction | Should -Be 0.75
        $partial.coverage.reason | Should -BeExactly 'timeout'
        foreach ($state in 'skipped', 'unavailable', 'not-applicable') {
            $arguments = Get-BaseResultArgument
            $arguments.CoverageState = $state
            $arguments.Reason = 'customer-config'
            $arguments.Scope = $null
            $result = New-StageModuleResult @arguments
            $result.coverage.state | Should -BeExactly $state
            $result.coverage.fraction | Should -Be 0
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }
    }

    It 'lets -Fraction set the fraction of a partial result' {
        $arguments = Get-BaseResultArgument
        $arguments.CoverageState = 'partial'
        $arguments.Reason = 'timeout'
        $arguments.Fraction = 0.4
        (New-StageModuleResult @arguments).coverage.fraction | Should -Be 0.4
    }

    It 'accepts a finding in each of the six categories that the stage-result contract adds to the scan-result contract' -ForEach @(
        @{ Category = 'integrity' }, @{ Category = 'availability' }, @{ Category = 'performance' },
        @{ Category = 'configuration' }, @{ Category = 'recovery' }, @{ Category = 'compliance' }
    ) {
        $arguments = Get-BaseResultArgument
        $arguments.Finding = @(@{ id = 'f-1'; severity = 'medium'; category = $Category; title = 'a finding'; resourceRef = 'r'; evidenceRef = 'e'; remediation = 'fix it'; confidence = 0.5 })
        $result = New-StageModuleResult @arguments
        $result.findings[0].category | Should -BeExactly $Category
        ($result.findings[0].PSObject.Properties.Name -join '|') | Should -BeExactly 'id|severity|category|title|resourceRef|evidenceRef|remediation|confidence'
    }

    It 'carries a measurement, evidence pointers and the four members of cost' {
        $arguments = Get-BaseResultArgument
        $arguments.Measurement = @(New-StageMeasurement -Name 'restore.job.duration' -Value 612 -Unit 's' -Source platform -ObservedAt ([datetimeoffset]::new(2026, 10, 22, 8, 10, 12, [timespan]::Zero)))
        $arguments.ArtifactPath = 'stage-modules/restore/example.json'
        $arguments.QueryId = @('q-1', 'q-2')
        $arguments.EstimatedUsd = 1.5
        $arguments.MeasuredUsd = 1.25
        $arguments.MeteredUnits = 12
        $arguments.CostUnit = 'GB'
        $result = New-StageModuleResult @arguments
        $result.measurements.Count | Should -Be 1
        $result.evidence.artifactPath | Should -BeExactly 'stage-modules/restore/example.json'
        $result.evidence.queryIds | Should -Be @('q-1', 'q-2')
        ($result.cost.PSObject.Properties.Name -join '|') | Should -BeExactly 'estimatedUsd|measuredUsd|meteredUnits|unit'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $arguments.Remove('EstimatedUsd'); $arguments.Remove('MeteredUnits'); $arguments.Remove('CostUnit')
        (New-StageModuleResult @arguments).cost.PSObject.Properties.Name | Should -Be @('measuredUsd')
    }

    It 'carries the module class, maturity and sources when given' {
        $arguments = Get-BaseResultArgument
        $arguments.ModuleClass = 'restore-provider'
        $arguments.Maturity = 'ga'
        $arguments.Source = @('backup rest api 2026-10-01')
        $module = (New-StageModuleResult @arguments).module
        ($module.PSObject.Properties.Name -join '|') | Should -BeExactly 'id|version|class|maturity|sources'
        $module.sources | Should -Be @('backup rest api 2026-10-01')
    }

    It 'refuses <Label>' -ForEach $script:ResultRefusal {
        $arguments = Get-BaseResultArgument
        foreach ($key in $Edit.Keys) { if ($null -eq $Edit[$key]) { $arguments.Remove($key) } else { $arguments[$key] = $Edit[$key] } }
        if ($Binding) { { New-StageModuleResult @arguments } | Should -Throw }
        else { { New-StageModuleResult @arguments } | Should -Throw -ErrorId 'StageModuleResultInvalid' }
    }

    # The final check of the built result refuses these too, with other words; the builder's own check is the one that names the member at fault.
    It 'refuses <Label> in the words of the builder, not of the final check of the result' -ForEach $script:BuilderMessageCase {
        $arguments = Get-BaseResultArgument
        foreach ($key in $Edit.Keys) { if ($null -eq $Edit[$key]) { $arguments.Remove($key) } else { $arguments[$key] = $Edit[$key] } }
        $failure = $null
        try { $null = New-StageModuleResult @arguments } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageModuleResultInvalid'
        $failure.Exception.Message | Should -BeLike $Message
    }

    It 'refuses a string shaped like a token in a finding, naming the place and never the text' -ForEach @(
        @{ Kind = 'jwt' }, @{ Kind = 'sig' }, @{ Kind = 'key' }
    ) {
        $arguments = Get-BaseResultArgument
        $text = Get-TokenText -Kind $Kind
        $arguments.Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'posture'; title = "leaked $text" })
        $failure = $null
        try { $null = New-StageModuleResult @arguments } catch { $failure = $_ }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageModuleResultInvalid'
        $failure.Exception.Message | Should -Match 'findings'
        foreach ($fragment in ($text -split '[.&;=?]')) { if ($fragment.Length -gt 12) { $failure.Exception.Message | Should -Not -Match ([regex]::Escape($fragment)) } }
    }

    It 'does not change the arguments it was given' {
        $finding = @{ id = 'f-1'; severity = 'low'; category = 'posture'; title = 'x' }
        $arguments = Get-BaseResultArgument
        $arguments.Finding = @($finding)
        $null = New-StageModuleResult @arguments
        ($finding.Keys | Sort-Object) -join '|' | Should -BeExactly 'category|id|severity|title'
        ($arguments.Scope.Keys | Sort-Object) -join '|' | Should -BeExactly 'failed|inspected|skipped|timedOut|total|unit'
    }
}

Describe 'Test-StageModuleResult' {
    It 'returns Valid, Errors and Warnings, and never throws on a value that is no result' -ForEach @(
        @{ Label = 'null'; Json = 'null' }
        @{ Label = 'a number'; Json = '5' }
        @{ Label = 'a string'; Json = '"text"' }
        @{ Label = 'an empty array'; Json = '[]' }
        @{ Label = 'an empty object'; Json = '{}' }
        @{ Label = 'broken JSON'; Json = '{"schemaVersion": ' }
        @{ Label = 'an empty text'; Json = '' }
    ) {
        $check = Test-StageModuleResult -Json $Json
        $check.PSObject.Properties.Name | Should -Be @('Valid', 'Errors', 'Warnings')
        $check.Valid | Should -BeFalse
        @($check.Errors).Count | Should -BeGreaterThan 0
    }

    It 'returns Valid false and one error for a $null object' {
        $check = Test-StageModuleResult -Result $null
        $check.Valid | Should -BeFalse
        @($check.Errors).Count | Should -BeGreaterThan 0
    }

    It 'accepts <Name>, a valid fixture, by path, by text and as an object (no valid fixture is refused)' -ForEach $script:ValidCorpus {
        $path = Join-Path $script:FixtureRoot 'valid' $Name
        $text = [System.IO.File]::ReadAllText($path)
        $byPath = Test-StageModuleResult -Path $path
        $byPath.Valid | Should -BeTrue -Because ($byPath.Errors -join '; ')
        $byText = Test-StageModuleResult -Json $text
        $byText.Valid | Should -BeTrue -Because ($byText.Errors -join '; ')
        $byObject = Test-StageModuleResult -Result (Read-JsonText -Text $text)
        $byObject.Valid | Should -BeTrue -Because ($byObject.Errors -join '; ')
    }

    It 'has run the test above for every file of the valid corpus, and the corpus is not empty' -ForEach @(@{ Discovered = @($script:ValidCorpus).Count }) {
        $onDisk = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'valid') -Filter '*.json' -File)
        $onDisk.Count | Should -BeGreaterOrEqual 11 -Because 'the valid corpus holds eleven files'
        $Discovered | Should -Be $onDisk.Count -Because 'the files found at discovery are the files on disk'
    }

    It 'accepts every valid legacy scan fixture as a legacy result' {
        $problem = [System.Collections.Generic.List[string]]::new()
        $files = @(Get-ChildItem -LiteralPath $script:ScanFixtureRoot -Filter 'valid-*.json')
        $files.Count | Should -BeGreaterThan 5
        foreach ($file in $files) {
            $check = Test-StageModuleResult -Path $file.FullName
            if (-not $check.Valid) { $problem.Add("$($file.Name): $($check.Errors -join '; ')") }
        }
        $problem | Should -BeNullOrEmpty -Because ($problem -join ' | ')
    }

    It 'still refuses a not-applicable result that carries a finding: the fixture was edited, not the rule' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-respond.json'))
        $planted = $text -replace '"findings": \[\]', '"findings": [ { "id": "f-001", "severity": "low", "category": "compliance", "title": "planted" } ]'
        $planted | Should -Not -BeExactly $text -Because 'the fixture holds an empty findings array that the test fills'
        Test-AgainstSchema -Text $planted -SchemaPath $script:ResultSchemaPath | Should -BeTrue -Because 'the schema has no rule about findings'
        $check = Test-StageModuleResult -Json $planted
        $check.Valid | Should -BeFalse
        @($check.Errors) | Should -HaveCount 1
        $check.Errors[0] | Should -Match '^findings: a not-applicable result carries no finding'
    }

    It 'refuses every invalid fixture, whichever way it is passed' {
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'invalid') -Filter '*.json') + @(Get-ChildItem -LiteralPath $script:ScanFixtureRoot -Filter 'invalid-*.json')) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            (Test-StageModuleResult -Path $file.FullName).Valid | Should -BeFalse -Because "$($file.Name) by path"
            (Test-StageModuleResult -Json $text).Valid | Should -BeFalse -Because "$($file.Name) by text"
            (Test-StageModuleResult -Result (Read-JsonText -Text $text)).Valid | Should -BeFalse -Because "$($file.Name) by object"
        }
    }

    It 'gives the same verdict for a result as an object, as text and as a path' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
        (Test-StageModuleResult -Json $text).Valid | Should -BeTrue
        (Test-StageModuleResult -Result (Read-JsonText -Text $text)).Valid | Should -BeTrue
        (Test-StageModuleResult -Result ([hashtable](Read-JsonText -Text $text | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable))).Valid | Should -BeTrue
    }

    It 'reads a timestamp with seven fractional digits and an offset as text, and keeps the 7-digit utc value' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-minimal.json'))
        $edited = $text -replace '"startedAt": "[^"]+"', '"startedAt": "2026-10-26T10:00:00.1234567+02:00"' -replace '"completedAt": "[^"]+"', '"completedAt": "2026-10-26T10:00:07.9876543+02:00"'
        $edited | Should -Not -BeExactly $text
        (Test-StageModuleResult -Json $edited).Valid | Should -BeTrue
    }

    It 'fails a result whose start is after its end, comparing the instants and not the text' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-minimal.json'))
        $edited = $text -replace '"startedAt": "[^"]+"', '"startedAt": "2026-10-26T10:00:00+00:00"' -replace '"completedAt": "[^"]+"', '"completedAt": "2026-10-26T11:59:59+02:00"'
        $check = Test-StageModuleResult -Json $edited
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'startedAt'
        $same = $text -replace '"startedAt": "[^"]+"', '"startedAt": "2026-10-26T10:00:00Z"' -replace '"completedAt": "[^"]+"', '"completedAt": "2026-10-26T12:00:00+02:00"'
        (Test-StageModuleResult -Json $same).Valid | Should -BeTrue -Because 'the two instants are equal'
    }

    It 'fails a timestamp that matches the pattern and is no real instant' -ForEach @(
        @{ Field = 'startedAt'; Bad = '2026-02-30T00:00:00Z' }
        @{ Field = 'completedAt'; Bad = '2026-13-01T00:00:00Z' }
        @{ Field = 'startedAt'; Bad = '2026-10-26T24:00:00Z' }
    ) {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-minimal.json'))
        $edited = $text -replace ('"' + $Field + '": "[^"]+"'), ('"' + $Field + '": "' + $Bad + '"')
        Test-AgainstSchema -Text $edited -SchemaPath $script:ResultSchemaPath | Should -BeTrue -Because 'Test-Json does not read a date'
        $check = Test-StageModuleResult -Json $edited
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match $Field
    }

    It 'fails a complete result that inspected less than the total, and a not-applicable result with a finding' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-restore.json'))
        $complete = $text -replace '"inspected": [0-9]+', '"inspected": 0'
        Test-AgainstSchema -Text $complete -SchemaPath $script:ResultSchemaPath | Should -BeTrue
        $check = Test-StageModuleResult -Json $complete
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'inspected'
        $notApplicable = '{"schemaVersion":"2.0","stage":"scan","module":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"not-applicable","reason":"no-matching-workload","fraction":0},"findings":[{"id":"f","severity":"low","category":"posture","title":"t"}],"measurements":[]}'
        Test-AgainstSchema -Text $notApplicable -SchemaPath $script:ResultSchemaPath | Should -BeTrue
        $check = Test-StageModuleResult -Json $notApplicable
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'not-applicable'
    }

    It 'fails a complete result whose inspected is <Relation> its total, naming coverage/scope: the check is "equal", not "not below"' -ForEach @(
        @{ Relation = 'above'; Total = 1; Inspected = 2; Valid = $false }
        @{ Relation = 'far above'; Total = 3; Inspected = 300; Valid = $false }
        @{ Relation = 'below'; Total = 2; Inspected = 1; Valid = $false }
        @{ Relation = 'equal to'; Total = 5; Inspected = 5; Valid = $true }
    ) {
        $result = Invoke-NewResult
        $result.coverage.scope.total = [long]$Total
        $result.coverage.scope.inspected = [long]$Inspected
        Test-AgainstSchema -Text (ConvertTo-ResultText -InputObject $result) -SchemaPath $script:ResultSchemaPath | Should -BeTrue -Because 'the schema has no rule that ties the two counts, so only the cross-field rule can refuse'
        $byObject = Test-StageModuleResult -Result $result
        $byText = Test-StageModuleResult -Json (ConvertTo-ResultText -InputObject $result)
        foreach ($check in @($byObject, $byText)) {
            $check.Valid | Should -Be $Valid -Because ($check.Errors -join '; ')
            if (-not $Valid) {
                @($check.Errors | Where-Object { $_ -match '^coverage/scope:' }) | Should -HaveCount 1
                $check.Errors | Should -HaveCount 1
            }
        }
    }

    It 'fails an in-guest measurement from a module that is not of stage integrity or functional, and accepts it from those' -ForEach @(
        @{ StageName = 'restore'; Expected = $false }
        @{ StageName = 'scan'; Expected = $false }
        @{ StageName = 'integrity'; Expected = $true }
        @{ StageName = 'functional'; Expected = $true }
    ) {
        $arguments = Get-BaseResultArgument
        $arguments.Stage = $StageName
        $measurement = [pscustomobject][ordered]@{ name = 'ingest.latency'; value = 1; unit = 's'; source = 'in-guest'; observedAt = '2026-10-22T08:00:00.0000000Z' }
        $check = $null
        if ($Expected) {
            $arguments.Measurement = @($measurement)
            $check = Test-StageModuleResult -Result (New-StageModuleResult @arguments)
        }
        else {
            $result = Invoke-NewResult -Override @{ Stage = $StageName }
            $result.measurements = @($measurement)
            $check = Test-StageModuleResult -Result $result
        }
        $check.Valid | Should -Be $Expected -Because ($check.Errors -join '; ')
        if (-not $Expected) { ($check.Errors -join "`n") | Should -Match 'in-guest' }
    }

    It 'is schema-valid and registry-invalid for restore.requested with the unit s and a number, and says so' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
        $edited = $text -replace '\{ "name": "restore.requested", "value": "[^"]+", "unit": "utc"', '{ "name": "restore.requested", "value": 5, "unit": "s"'
        $edited | Should -Not -BeExactly $text
        Test-AgainstSchema -Text $edited -SchemaPath $script:ResultSchemaPath | Should -BeTrue
        $check = Test-StageModuleResult -Json $edited
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'measurements/0: member unit'
        ($check.Errors -join "`n") | Should -Match 'unit'
    }

    It 'is schema-valid and registry-invalid for a canonical duration with the unit ms' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
        $edited = $text -replace '"value": 612.4, "unit": "s"', '"value": 612.4, "unit": "ms"'
        $edited | Should -Not -BeExactly $text
        Test-AgainstSchema -Text $edited -SchemaPath $script:ResultSchemaPath | Should -BeTrue
        (Test-StageModuleResult -Json $edited).Valid | Should -BeFalse
    }

    It 'fails a utc value that is schema-valid and names no real instant' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
        $edited = $text -replace '"value": "2026-10-22T08:00:00Z", "unit": "utc"', '"value": "2026-02-30T00:00:00Z", "unit": "utc"'
        $edited | Should -Not -BeExactly $text
        Test-AgainstSchema -Text $edited -SchemaPath $script:ResultSchemaPath | Should -BeTrue -Because 'Test-Json accepts 2026-02-30T00:00:00Z'
        $check = Test-StageModuleResult -Json $edited
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'measurements/0: member value'
    }

    It 'accepts the utc values of the fixture with three, seven and no fractional digits, read from the text' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
        $text | Should -Match '08:00:20\.123Z'
        $text | Should -Match '08:10:12\.1234567Z'
        $check = Test-StageModuleResult -Json $text
        $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
    }

    It 'warns, and does not fail, for a well-formed measurement name that is not in the registry' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
        $check = Test-StageModuleResult -Json $text
        $check.Valid | Should -BeTrue
        ($check.Warnings -join "`n") | Should -Match 'integrity\.check\.duration'
        @($check.Warnings).Count | Should -Be 1
    }

    It 'warns for an unavailable reason that the registry does not list, and not for one it lists' {
        $arguments = Get-BaseResultArgument
        $arguments.CoverageState = 'unavailable'
        $arguments.Scope = $null
        $arguments.Reason = 'reason-not-in-the-registry'
        $unknown = Test-StageModuleResult -Result (New-StageModuleResult @arguments)
        $unknown.Valid | Should -BeTrue
        ($unknown.Warnings -join "`n") | Should -Match 'reason-not-in-the-registry'
        $arguments.Reason = 'timeout'
        $known = Test-StageModuleResult -Result (New-StageModuleResult @arguments)
        $known.Valid | Should -BeTrue
        @($known.Warnings).Count | Should -Be 0
    }

    It 'gives no warning for <Reason>, a reason that the framework assigns itself' -ForEach @(
        @{ Reason = 'not-implemented' }
        @{ Reason = 'no-restored-refs' }
        @{ Reason = 'target-vnet' }
        @{ Reason = 'timeout' }
        @{ Reason = 'engine-error' }
    ) {
        $arguments = Get-BaseResultArgument
        $arguments.CoverageState = 'unavailable'
        $arguments.Scope = $null
        $arguments.Reason = $Reason
        $check = Test-StageModuleResult -Result (New-StageModuleResult @arguments)
        $check.Valid | Should -BeTrue
        @($check.Warnings).Count | Should -Be 0
    }

    It 'checks the reason of an unavailable result only, not the reason of a partial, skipped or not-applicable one' {
        foreach ($state in 'skipped', 'not-applicable') {
            $arguments = Get-BaseResultArgument
            $arguments.CoverageState = $state
            $arguments.Scope = $null
            $arguments.Reason = 'some-module-reason'
            @((Test-StageModuleResult -Result (New-StageModuleResult @arguments)).Warnings).Count | Should -Be 0
        }
    }

    It 'fails a string shaped like a token anywhere in the result, naming the place and never the text' -ForEach @(
        @{ Kind = 'jwt'; Place = 'module/sources/0' }
        @{ Kind = 'sig'; Place = 'evidence/artifactPath' }
        @{ Kind = 'key'; Place = 'findings/0/remediation' }
    ) {
        $text = Get-TokenText -Kind $Kind
        $base = Get-BaseResultArgument
        $result = New-StageModuleResult @base
        switch ($Place) {
            'module/sources/0' { $result.module.sources = @($text) }
            'evidence/artifactPath' { $result | Add-Member -NotePropertyName evidence -NotePropertyValue ([pscustomobject]@{ artifactPath = $text }) }
            'findings/0/remediation' { $result.findings = @([pscustomobject][ordered]@{ id = 'f'; severity = 'low'; category = 'posture'; title = 't'; remediation = $text }) }
        }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match ([regex]::Escape($Place))
        foreach ($fragment in ($text -split '[.&;=?]')) { if ($fragment.Length -gt 12) { ($check.Errors -join "`n") | Should -Not -Match ([regex]::Escape($fragment)) } }
    }

    It 'does not take a harmless text for a token: <Label>' -ForEach @(
        @{ Label = 'the word sig in a sentence'; Text = 'The sig= parameter of a SAS URL is a signature' }
        @{ Label = 'a short eyJ prefix'; Text = 'eyJ is the start of a JSON web token' }
        @{ Label = 'a key name without a value'; Text = 'rotate the AccountKey of the storage account' }
        @{ Label = 'a bearer scheme named in words'; Text = 'the service uses bearer authentication' }
    ) {
        $arguments = Get-BaseResultArgument
        $arguments.Finding = @(@{ id = 'f-1'; severity = 'low'; category = 'posture'; title = $Text })
        (Test-StageModuleResult -Result (New-StageModuleResult @arguments)).Valid | Should -BeTrue
    }

    It 'accepts a result and refuses a copy of it with an extra member, whatever the branch' {
        $result = Invoke-NewResult
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result | Add-Member -NotePropertyName owner -NotePropertyValue 'x'
        (Test-StageModuleResult -Result $result).Valid | Should -BeFalse
    }
}

Describe 'Test-StageModuleResult: the place of a violation, the JSON it reads, the culture and the files it needs' {
    BeforeAll {
        $script:BaseJson = '{"schemaVersion":"2.0","stage":"restore","module":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[],"measurements":[]}'
        $script:Planted = 'planted-value-q9x'
    }

    It 'names the place of a violation and never a value: <Label>' -ForEach @(
        @{ Label = 'a skipped coverage with no reason'; From = '"reason":"x",'; To = ''; Expected = '^coverage: the value does not satisfy the stage-result schema' }
        @{ Label = 'a member that the stage-result contract does not define'; From = '"measurements":[]}'; To = '"measurements":[],"owner":"planted-value-q9x"}'; Expected = "^the result: member 'owner' is not defined by the stage-result contract" }
        @{ Label = 'a name that is no identifier'; From = '"measurements":[]}'; To = '"measurements":[],"a b c":1}'; Expected = "^the result: member '\?' is not defined by the stage-result contract" }
        @{ Label = 'a required member that is absent'; From = '"module":{"id":"m","version":"1"},'; To = ''; Expected = "^the result: member 'module' is required" }
        @{ Label = 'a stage that is not one of the eight'; From = '"stage":"restore"'; To = '"stage":"planted-value-q9x"'; Expected = '^stage: the value does not satisfy the stage-result schema' }
        @{ Label = 'a finding with an unknown severity'; From = '"findings":[]'; To = '"findings":[{"id":"f","severity":"urgent","category":"posture","title":"planted-value-q9x"}]'; Expected = '^findings/0/severity: the value does not satisfy the stage-result schema' }
        @{ Label = 'a measurement with a bad name'; From = '"measurements":[]'; To = '"measurements":[{"name":"Bad","value":1,"unit":"s","source":"platform","observedAt":"2026-10-26T10:00:00Z"}]'; Expected = '^measurements/0/name: the value does not satisfy the stage-result schema' }
        @{ Label = 'a module with a bad id'; From = '"id":"m"'; To = '"id":"Planted-Value-Q9x"'; Expected = '^module/id: the value does not satisfy the stage-result schema' }
    ) {
        $edited = $script:BaseJson.Replace($From, $To)
        $edited | Should -Not -BeExactly $script:BaseJson
        $check = Test-StageModuleResult -Json $edited
        $check.Valid | Should -BeFalse
        @($check.Errors | Where-Object { $_ -match $Expected }) | Should -HaveCount 1 -Because ($check.Errors -join ' | ')
        ($check.Errors -join "`n") | Should -Not -Match 'q9x'
        ($check.Errors -join "`n") | Should -Not -Match 'Planted'
    }

    It 'names the legacy branch for a scan result that lacks its engine, and says what schemaVersion must be' {
        $scan = '{"schemaVersion":"1.0","mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[]}'
        @((Test-StageModuleResult -Json $scan).Errors) | Should -Contain "the result: member 'engine' is required"
        ((Test-StageModuleResult -Json '{"schemaVersion":"3.0"}').Errors -join "`n") | Should -Match "schemaVersion must be '2\.0'.*'1\.0'"
        ((Test-StageModuleResult -Json '{"schemaVersion":2.0}').Errors -join "`n") | Should -Match 'schemaVersion must be'
        ((Test-StageModuleResult -Json '[]').Errors -join "`n") | Should -Match 'is not a JSON object'
    }

    It 'refuses a JSON text that writes a member twice, or in two letter cases, and says so without naming a value' -ForEach @(
        @{ Text = '{"schemaVersion":"2.0","schemaVersion":"2.0"}' }
        @{ Text = '{"a":1,"A":2}' }
        @{ Text = '{"measurements":[{"name":"ingest.lag","name":"ingest.lag"}]}' }
    ) {
        $check = Test-StageModuleResult -Json $Text
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'writes a member twice'
    }

    It 'refuses a JSON text with a comment or a trailing comma, and one that is too deep' -ForEach @(
        @{ Text = '{ /* c */ "schemaVersion": "2.0" }' }
        @{ Text = '{"schemaVersion":"2.0",}' }
        @{ Text = ('[' * 40) + (']' * 40) }
    ) {
        (Test-StageModuleResult -Json $Text).Valid | Should -BeFalse
    }

    It 'gives Valid false for a file that does not exist and never throws for it' {
        $check = Test-StageModuleResult -Path (Join-Path $TestDrive 'no-such-file.json')
        $check.Valid | Should -BeFalse
        ($check.Errors -join "`n") | Should -Match 'cannot be read'
    }

    It 'reads a relative -Path from the current PowerShell location' {
        Copy-Item -LiteralPath (Join-Path $script:FixtureRoot 'valid' 'native-minimal.json') -Destination (Join-Path $TestDrive 'result-here.json')
        Push-Location -LiteralPath $TestDrive
        try { (Test-StageModuleResult -Path 'result-here.json').Valid | Should -BeTrue }
        finally { Pop-Location }
    }

    It 'checks a result with the invariant culture and calendar, whatever the culture of the thread: <Culture>' -ForEach @(
        @{ Culture = 'th-TH' }
        @{ Culture = 'ar-SA' }
        @{ Culture = 'tr-TR' }
    ) {
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $utc = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'valid' 'native-utc-measurements.json'))
            $check = Test-StageModuleResult -Json $utc
            $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
            $built = Invoke-NewResult
            $built.startedAt | Should -BeExactly '2026-10-22T08:00:00.0000000Z'
            (Test-StageModuleResult -Result $built).Valid | Should -BeTrue
            $late = $script:BaseJson.Replace('"startedAt":"2026-10-26T10:00:00Z"', '"startedAt":"2026-10-26T10:00:02Z"')
            (Test-StageModuleResult -Json $late).Valid | Should -BeFalse
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    }
}

Describe 'New-StageMeasurement: a date for the unit utc' {
    It 'writes a <Kind> value as text in UTC with seven fractional digits and the letter Z' -ForEach @(
        @{ Kind = 'datetime' }
        @{ Kind = 'datetimeoffset' }
    ) {
        $instant = [datetimeoffset]::new(2026, 10, 22, 10, 0, 0, 500, [timespan]::FromHours(2))
        $given = if ($Kind -eq 'datetime') { $instant.UtcDateTime } else { $instant }
        $measurement = New-StageMeasurement -Name 'restore.requested' -Value $given -Unit 'utc' -Source forge-timer -ObservedAt $instant
        $measurement.value | Should -BeExactly '2026-10-22T08:00:00.5000000Z'
        (Test-StageModuleResult -Result (Invoke-NewResult -Override @{ Measurement = @($measurement) })).Valid | Should -BeTrue
    }

    It 'still refuses a date for a unit that is not utc, because a date is no number' {
        { New-StageMeasurement -Name 'ingest.latency' -Value ([datetime]::UtcNow) -Unit 's' -Source platform } | Should -Throw -ErrorId 'StageModuleResultInvalid'
    }
}

Describe 'the consumers need the schema and, for a measurement or a reason, the registry' {
    BeforeAll {
        $schemaWithAll = Initialize-MiniTree -Parent $TestDrive
        [System.IO.File]::WriteAllText((Join-Path $schemaWithAll 'src' 'scripts' 'dr-pipeline' 'schema' $script:SchemaFile), '{}', $script:Utf8)
        $noSchema = Initialize-MiniTree -Parent $TestDrive
        Remove-Item -LiteralPath (Join-Path $noSchema 'src' 'scripts' 'dr-pipeline' 'schema' $script:SchemaFile)
        $noRegistry = Initialize-MiniTree -Parent $TestDrive -NoRegistry
        $driver = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($driver, @'
param([string]$Module)
$ErrorActionPreference = 'Stop'
Import-Module -Name $Module
function Try-Call([scriptblock]$Block) { try { $value = & $Block; if ($value -is [bool]) { "valid:$value" } else { 'no error' } } catch { $_.FullyQualifiedErrorId + '|' + $_.Exception.Message } }
$plain = '{"schemaVersion":"2.0","stage":"restore","module":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[],"measurements":[]}'
$unavailable = $plain.Replace('"state":"skipped"', '"state":"unavailable"')
[pscustomobject]@{
    Plain = Try-Call { (Test-StageModuleResult -Json $plain).Valid }
    Unavailable = Try-Call { (Test-StageModuleResult -Json $unavailable).Valid }
    Measurement = Try-Call { $null = New-StageMeasurement -Name 'ingest.lag' -Value 1 -Unit 's' -Source platform }
} | ConvertTo-Json -Compress
'@, $script:Utf8)
        $script:Outcome = @{}
        foreach ($case in @{ Name = 'accepts-all-schema'; Tree = $schemaWithAll }, @{ Name = 'no-schema'; Tree = $noSchema }, @{ Name = 'no-registry'; Tree = $noRegistry }) {
            $run = Invoke-ChildPwsh -ScriptPath $driver -WorkingDirectory $TestDrive -Argument @((Join-Path $case.Tree 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1'))
            if ($run.ExitCode -ne 0) { throw "The child run failed: $($run.ErrorText)" }
            $script:Outcome[$case.Name] = $run.Output | ConvertFrom-Json
        }
    }

    It 'throws StageModuleSchemaInvalid for a schema that accepts an empty object, instead of passing every result' {
        $script:Outcome['accepts-all-schema'].Plain | Should -Match '^StageModuleSchemaInvalid\|'
        $script:Outcome['accepts-all-schema'].Plain | Should -Match 'accepts an empty object'
    }

    It 'throws StageModuleSchemaInvalid for a schema that is missing' {
        $script:Outcome['no-schema'].Plain | Should -Match '^StageModuleSchemaInvalid\|'
        $script:Outcome['no-schema'].Plain | Should -Match 'was not found'
    }

    It 'needs no registry for a result with no measurement and no unavailable state, and says CanonicalRegistryError for the others' {
        $script:Outcome['no-registry'].Plain | Should -BeExactly 'valid:True'
        $script:Outcome['no-registry'].Unavailable | Should -Match '^CanonicalRegistryError\|'
        $script:Outcome['no-registry'].Measurement | Should -Match '^CanonicalRegistryError\|'
    }
}

Describe 'the unit check and the reasons follow the registry, with no copy in the consumers' {
    BeforeAll {
        # A mini tree whose registry gives restore.job.duration the unit ms and does not list timeout: the consumers must answer from it.
        $registryText = ([System.IO.File]::ReadAllText($script:RegistryPath)) -replace '"name": "restore.job.duration", "unit": "s"', '"name": "restore.job.duration", "unit": "ms"' -replace '"timeout",', '"custom-reason",'
        $root = Initialize-MiniTree -Parent $TestDrive -RegistryText $registryText
        $driver = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($driver, @'
param([string]$Module)
$ErrorActionPreference = 'Stop'
Import-Module -Name $Module
function Try-Call([scriptblock]$Block) { try { & $Block; $null } catch { $_.Exception.Message } }
$when = [datetimeoffset]::new(2026, 10, 22, 8, 0, 0, [timespan]::Zero)
$ms = New-StageMeasurement -Name 'restore.job.duration' -Value 5 -Unit 'ms' -Source platform -ObservedAt $when
$refusedSeconds = Try-Call { $null = New-StageMeasurement -Name 'restore.job.duration' -Value 5 -Unit 's' -Source platform -ObservedAt $when }
$latency = New-StageMeasurement -Name 'ingest.latency' -Value 5 -Unit 's' -Source platform -ObservedAt $when
$base = @{ Stage = 'restore'; ModuleId = 'm'; CoverageState = 'unavailable'; Reason = 'timeout'; StartedAt = $when.UtcDateTime; CompletedAt = $when.UtcDateTime }
$withMs = New-StageModuleResult @base -Measurement @($ms)
$bad = [pscustomobject][ordered]@{ name = 'restore.job.duration'; value = 5; unit = 's'; source = 'platform'; observedAt = '2026-10-22T08:00:00.0000000Z' }
$withS = New-StageModuleResult @base
$withS.measurements = @($bad)
$checkMs = Test-StageModuleResult -Result $withMs
$checkS = Test-StageModuleResult -Result $withS
$checkLatency = Test-StageModuleResult -Result (New-StageModuleResult @base -Measurement @($latency))
$custom = $base.Clone(); $custom.Reason = 'custom-reason'
$checkCustom = Test-StageModuleResult -Result (New-StageModuleResult @custom)
[pscustomobject]@{
    MsAccepted = ($ms.unit -ceq 'ms'); RefusedSeconds = $refusedSeconds
    LatencyBuilt = ($latency.name -ceq 'ingest.latency')
    ResultMsValid = $checkMs.Valid; ResultSecondsValid = $checkS.Valid; ResultSecondsErrors = ($checkS.Errors -join '; ')
    LatencyValid = $checkLatency.Valid; LatencyWarnings = @($checkLatency.Warnings | Where-Object { $_ -match 'ingest\.latency' }).Count
    TimeoutWarnings = ($checkMs.Warnings -join '; '); CustomWarnings = @($checkCustom.Warnings).Count
} | ConvertTo-Json -Compress
'@, $script:Utf8)
        $run = Invoke-ChildPwsh -ScriptPath $driver -WorkingDirectory $TestDrive -Argument @((Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1'))
        if ($run.ExitCode -ne 0) { throw "The child run failed: $($run.ErrorText)" }
        $script:Planted = $run.Output | ConvertFrom-Json
    }

    It 'makes New-StageMeasurement refuse the unit s for restore.job.duration, naming the member unit, and accept ms' {
        $script:Planted.MsAccepted | Should -BeTrue
        $script:Planted.RefusedSeconds | Should -Match 'member unit'
    }

    It 'makes Test-StageModuleResult fail a result that carries s and accept one that carries ms' {
        $script:Planted.ResultMsValid | Should -BeTrue
        $script:Planted.ResultSecondsValid | Should -BeFalse
        $script:Planted.ResultSecondsErrors | Should -Match 'unit'
    }

    It 'still accepts the well-formed name ingest.latency and warns for it without an error' {
        $script:Planted.LatencyBuilt | Should -BeTrue
        $script:Planted.LatencyValid | Should -BeTrue
        $script:Planted.LatencyWarnings | Should -Be 1
    }

    It 'reads the unavailable reasons from the same loader: timeout is no longer listed and custom-reason is' {
        $script:Planted.TimeoutWarnings | Should -Match 'timeout'
        $script:Planted.CustomWarnings | Should -Be 0
    }
}

Describe 'a registry row that the stage-result contract cannot carry says so (a planted registry; the real one holds none)' {
    BeforeAll {
        $original = [System.IO.File]::ReadAllText($script:RegistryPath)
        $registryText = $original -replace '"name": "posture\.items\.neverdrilled"', '"name": "posture.items.neverDrilled"'
        if ($registryText -ceq $original) { throw 'The planted edit did not apply: the registry has no row posture.items.neverdrilled.' }
        $root = Initialize-MiniTree -Parent $TestDrive -RegistryText $registryText
        $driver = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($driver, @'
param([string]$Module)
$ErrorActionPreference = 'Stop'
Import-Module -Name $Module
try { $null = New-StageMeasurement -Name 'posture.items.neverDrilled' -Value 3 -Unit 'count' -Source platform; 'no error' } catch { $_.FullyQualifiedErrorId + '|' + $_.Exception.Message }
'@, $script:Utf8)
        $run = Invoke-ChildPwsh -ScriptPath $driver -WorkingDirectory $TestDrive -Argument @((Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1'))
        if ($run.ExitCode -ne 0) { throw "The child run failed: $($run.ErrorText)" }
        $script:PlantedName = ([string]$run.Output).Trim()
    }

    It 'says that the name is a canonical name that a measurement cannot carry, because the stage-result contract takes lowercase letters and digits only' {
        $script:PlantedName | Should -Match '^StageModuleResultInvalid\|'
        $script:PlantedName | Should -Match 'is a canonical name that a measurement cannot carry'
        $script:PlantedName | Should -Match 'lowercase'
    }
}

Describe 'the adapters between a legacy scan result and a stage result' {
    BeforeAll {
        # Read every the scan foundation fixture as text-preserving objects (a string stays a string) and send it through both adapters.
        $script:ScanFixture = @(Get-ChildItem -LiteralPath $script:ScanFixtureRoot -Filter 'valid-*.json' | Sort-Object Name | ForEach-Object {
                [pscustomobject]@{ Name = $_.Name; Text = [System.IO.File]::ReadAllText($_.FullName) }
            })
    }

    It 'converts every legacy engine-result fixture to a valid native result and back to a scan result that differs from the fixture only in scores' {
        $script:ScanFixture.Count | Should -BeGreaterThan 3
        foreach ($fixture in $script:ScanFixture) {
            $scan = Read-JsonText -Text $fixture.Text
            $native = ConvertTo-StageModuleResultFromScan -ScanResult $scan
            $check = Test-StageModuleResult -Result $native
            $check.Valid | Should -BeTrue -Because "$($fixture.Name): $($check.Errors -join '; ')"
            $native.schemaVersion | Should -BeExactly '2.0'
            $native.stage | Should -BeExactly 'scan'
            $backText = ConvertTo-ResultText -InputObject (ConvertTo-ScanEngineResultFromStage -Result $native)
            $expected = Read-JsonText -Text $fixture.Text
            if ($null -ne $expected.PSObject.Properties['scores']) { $expected.PSObject.Properties.Remove('scores') }
            (ConvertTo-CanonicalText -Value (Read-JsonText -Text $backText)) | Should -BeExactly (ConvertTo-CanonicalText -Value $expected) -Because "$($fixture.Name) must survive the round trip as text, scores aside"
        }
    }

    It 'loses exactly one member: the derived scores.securityScore, which the native contract does not carry' {
        $withScores = @($script:ScanFixture | Where-Object { $_.Text -match '"scores"' })
        $withScores.Count | Should -BeGreaterThan 0 -Because 'valid-complete-clean.json has a scores member'
        $without = @($script:ScanFixture | Where-Object { $_.Text -notmatch '"scores"' })
        foreach ($fixture in $withScores) {
            $back = ConvertTo-ScanEngineResultFromStage -Result (ConvertTo-StageModuleResultFromScan -ScanResult (Read-JsonText -Text $fixture.Text))
            $back.PSObject.Properties.Name | Should -Not -Contain 'scores'
        }
        foreach ($fixture in $without) {
            $back = ConvertTo-ScanEngineResultFromStage -Result (ConvertTo-StageModuleResultFromScan -ScanResult (Read-JsonText -Text $fixture.Text))
            (ConvertTo-CanonicalText -Value (Read-JsonText -Text (ConvertTo-ResultText -InputObject $back))) | Should -BeExactly (ConvertTo-CanonicalText -Value (Read-JsonText -Text $fixture.Text))
        }
    }

    It 'validates the converted scan result as a legacy result, against the scan schema and against the stage-result contract' {
        foreach ($fixture in $script:ScanFixture) {
            $back = ConvertTo-ScanEngineResultFromStage -Result (ConvertTo-StageModuleResultFromScan -ScanResult (Read-JsonText -Text $fixture.Text))
            $text = ConvertTo-ResultText -InputObject $back
            Test-AgainstSchema -Text $text -SchemaPath $script:ScanSchemaPath | Should -BeTrue -Because $fixture.Name
            $back.schemaVersion | Should -BeExactly '1.0'
            (Test-StageModuleResult -Json $text).Valid | Should -BeTrue -Because $fixture.Name
        }
    }

    It 'keeps the text of a timestamp with seven fractional digits and an offset, and of a number, through both adapters' {
        $text = ($script:ScanFixture | Where-Object { $_.Name -eq 'valid-partial-timeouts.json' }).Text
        $edited = $text -replace '"startedAt": "[^"]+"', '"startedAt": "2026-10-26T10:00:00.1234567+02:00"' -replace '"completedAt": "[^"]+"', '"completedAt": "2026-10-26T10:30:00.9876543+02:00"'
        $edited | Should -Not -BeExactly $text
        $scan = Read-JsonText -Text $edited
        $native = ConvertTo-StageModuleResultFromScan -ScanResult $scan
        $native.startedAt | Should -BeExactly '2026-10-26T10:00:00.1234567+02:00'
        $native.completedAt | Should -BeExactly '2026-10-26T10:30:00.9876543+02:00'
        $native.coverage.fraction | Should -Be 0.75
        $native.durationMs | Should -Be 1800000
        $backText = ConvertTo-ResultText -InputObject (ConvertTo-ScanEngineResultFromStage -Result $native)
        (ConvertTo-CanonicalText -Value (Read-JsonText -Text $backText)) | Should -BeExactly (ConvertTo-CanonicalText -Value (Read-JsonText -Text $edited))
        $backText | Should -Match ([regex]::Escape('"startedAt":"2026-10-26T10:00:00.1234567+02:00"'))
    }

    It 'converts what New-ScanEngineResult builds, with its own types, and gives back the same scan result' {
        Import-Module -Name (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
        $finding = New-ScanFinding -Id 'f-001' -Severity high -Category malware -Title 'Malicious file detected' -ResourceRef 'restored/invoice.zip' -Confidence 0.9
        $scope = @{ unit = 'files'; total = 12; inspected = 12; skipped = 0; timedOut = 0; failed = 0 }
        $scan = New-ScanEngineResult -EngineId 'defender-malware' -EngineVersion '2.1.0' -Source @('definitions 2026.10.20') -Mode gate -Required $true `
            -StartedAt ([datetime]::new(2026, 10, 22, 8, 0, 0, 123, [System.DateTimeKind]::Utc)) -CompletedAt ([datetime]::new(2026, 10, 22, 8, 5, 0, 456, [System.DateTimeKind]::Utc)) `
            -CoverageState complete -Scope $scope -Finding @($finding) -ArtifactPath 'scan/defender.json' -QueryId @('q-1') -EstimatedUsd 0.5 -MeteredUnits 2 -CostUnit 'GB'
        $native = ConvertTo-StageModuleResultFromScan -ScanResult $scan -ModuleClass malware -Maturity ga
        $check = Test-StageModuleResult -Result $native
        $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
        $native.startedAt | Should -BeExactly '2026-10-22T08:00:00.123Z'
        $native.durationMs | Should -Be 300333
        $back = ConvertTo-ScanEngineResultFromStage -Result $native
        (ConvertTo-CanonicalText -Value (Read-JsonText -Text (ConvertTo-ResultText -InputObject $back))) | Should -BeExactly (ConvertTo-CanonicalText -Value (Read-JsonText -Text (ConvertTo-ResultText -InputObject $scan)))
    }

    It 'shows why the text must be read as text: ConvertFrom-Json loses the zone of the same timestamp' {
        $text = ($script:ScanFixture | Where-Object { $_.Name -eq 'valid-complete-clean.json' }).Text
        $edited = $text -replace '"startedAt": "[^"]+"', '"startedAt": "2026-10-26T10:00:00.1234567+02:00"'
        $lossy = $edited | ConvertFrom-Json
        $lossy.startedAt | Should -BeOfType ([datetime])
        $native = ConvertTo-StageModuleResultFromScan -ScanResult $lossy
        $native.startedAt | Should -Not -BeExactly '2026-10-26T10:00:00.1234567+02:00'
        $native.startedAt | Should -Match 'Z\z'
    }

    It 'carries the module class and maturity that the caller gives, and the sources that the engine has' {
        $scan = Read-JsonText -Text ($script:ScanFixture | Where-Object { $_.Name -eq 'valid-complete-high-finding.json' }).Text
        $native = ConvertTo-StageModuleResultFromScan -ScanResult $scan -ModuleClass 'malware' -Maturity 'ga'
        $native.module.id | Should -BeExactly 'example-malware'
        $native.module.version | Should -BeExactly '1.0.0'
        $native.module.class | Should -BeExactly 'malware'
        $native.module.maturity | Should -BeExactly 'ga'
        $native.module.sources | Should -Be @('definitions 2026.10.20')
    }

    It 'adds no sources to a scan result that has none, and no class or maturity unless they are given' {
        $text = '{"schemaVersion":"1.0","engine":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[]}'
        $native = ConvertTo-StageModuleResultFromScan -ScanResult (Read-JsonText -Text $text)
        ($native.module.PSObject.Properties.Name -join '|') | Should -BeExactly 'id|version'
        $back = ConvertTo-ScanEngineResultFromStage -Result $native
        ($back.engine.PSObject.Properties.Name -join '|') | Should -BeExactly 'id|version'
    }

    It 'refuses an input that is not a version 1.0 scan result' -ForEach @(
        @{ Label = 'null'; Json = 'null' }
        @{ Label = 'a string'; Json = '"x"' }
        @{ Label = 'a native result'; Json = '{"schemaVersion":"2.0"}' }
        @{ Label = 'an object with no engine'; Json = '{"schemaVersion":"1.0"}' }
        @{ Label = 'a scan result with an unknown category'; Json = '{"schemaVersion":"1.0","engine":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[{"id":"f","severity":"low","category":"storage","title":"t"}]}' }
    ) {
        $scan = Read-JsonText -Text $Json
        { ConvertTo-StageModuleResultFromScan -ScanResult $scan } | Should -Throw
    }

    It 'refuses a valid native result as the input, in the words of the adapter: the input must be a scan result of schemaVersion 1.0' {
        $arguments = Get-BaseResultArgument
        $arguments.Stage = 'scan'
        $failure = $null
        try { $null = ConvertTo-StageModuleResultFromScan -ScanResult (New-StageModuleResult @arguments) } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageResultConversionRefused'
        $failure.Exception.Message | Should -BeLike '*is not a valid scan result (schemaVersion 1.0)*'
    }

    Context 'the other direction, from a stage result to a scan result' {
        It 'drops cost.measuredUsd, the one native cost member that the scan-result contract cannot hold, and the result still validates as a legacy result' {
            $native = Read-JsonText -Text '{"schemaVersion":"2.0","stage":"scan","module":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[],"measurements":[],"cost":{"estimatedUsd":1.5,"measuredUsd":1.25,"meteredUnits":12,"unit":"GB"}}'
            (Test-StageModuleResult -Result $native).Valid | Should -BeTrue
            $back = ConvertTo-ScanEngineResultFromStage -Result $native
            ($back.cost.PSObject.Properties.Name -join '|') | Should -BeExactly 'estimatedUsd|meteredUnits|unit'
            $text = ConvertTo-ResultText -InputObject $back
            Test-AgainstSchema -Text $text -SchemaPath $script:ScanSchemaPath | Should -BeTrue
            (Test-StageModuleResult -Json $text).Valid | Should -BeTrue
        }

        It 'drops the cost altogether when measuredUsd was its only member' {
            $native = Read-JsonText -Text '{"schemaVersion":"2.0","stage":"scan","module":{"id":"m","version":"1"},"mode":"advisory","required":false,"startedAt":"2026-10-26T10:00:00Z","completedAt":"2026-10-26T10:00:01Z","durationMs":1000,"coverage":{"state":"skipped","reason":"x","fraction":0},"findings":[],"measurements":[],"cost":{"measuredUsd":2}}'
            $back = ConvertTo-ScanEngineResultFromStage -Result $native
            $back.PSObject.Properties.Name | Should -Not -Contain 'cost'
        }

        It 'drops the module class and maturity, which are descriptor metadata that the scan-result contract has no member for' {
            $arguments = Get-BaseResultArgument
            $arguments.Stage = 'scan'
            $arguments.ModuleClass = 'malware'
            $arguments.Maturity = 'ga'
            $back = ConvertTo-ScanEngineResultFromStage -Result (New-StageModuleResult @arguments)
            ($back.engine.PSObject.Properties.Name -join '|') | Should -BeExactly 'id|version|sources'
        }

        It 'refuses what the scan-result contract cannot hold: <Label>' -ForEach @(
            @{ Label = 'a result of another stage'; Stage = 'restore'; Measurement = $false; Category = 'posture'; Message = '*Only a result of the stage scan*' }
            @{ Label = 'a measurement'; Stage = 'scan'; Measurement = $true; Category = 'posture'; Message = '*has no measurements*' }
            @{ Label = 'a finding in a category that only the stage-result contract has'; Stage = 'scan'; Measurement = $false; Category = 'integrity'; Message = '*category that only the stage-result contract has*' }
        ) {
            $arguments = Get-BaseResultArgument
            $arguments.Stage = $Stage
            $arguments.Finding = @(@{ id = 'f-1'; severity = 'low'; category = $Category; title = 'x' })
            if ($Measurement) { $arguments.Measurement = @(New-StageMeasurement -Name 'ingest.lag' -Value 1 -Unit 's' -Source platform) }
            $native = New-StageModuleResult @arguments
            $failure = $null
            try { $null = ConvertTo-ScanEngineResultFromStage -Result $native } catch { $failure = $_ }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageResultConversionRefused'
            $failure.Exception.Message | Should -BeLike $Message
        }

        It 'refuses a result that is not a valid native result' -ForEach @(
            @{ Label = 'null'; Json = 'null' }
            @{ Label = 'a scan result'; Json = '{"schemaVersion":"1.0"}' }
            @{ Label = 'a native result without coverage'; Json = '{"schemaVersion":"2.0","stage":"scan"}' }
        ) {
            $value = Read-JsonText -Text $Json
            { ConvertTo-ScanEngineResultFromStage -Result $value } | Should -Throw
        }
    }
}

Describe 'the module surface that this file relies on' {
    It 'exports exactly the six functions of the pinned surface' {
        $fixture = [System.IO.File]::ReadAllText($script:SurfacePath) | ConvertFrom-Json -AsHashtable
        $exports = @($fixture.exports['StageModule.Common.psm1'])
        $exports.Count | Should -Be 6
        (@((Get-Module StageModule.Common).ExportedFunctions.Keys) | Sort-Object -CaseSensitive) | Should -Be (@($exports) | Sort-Object -CaseSensitive)
    }
}
