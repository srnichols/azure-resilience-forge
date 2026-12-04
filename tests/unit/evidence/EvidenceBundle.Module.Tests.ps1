#Requires -Version 7.4
#Requires -Modules Pester

# the stage module evidence-bundle (stage score, class evidence-exporter): Invoke-EvidenceBundle of EvidenceBundle.psm1, the thin entrypoint
# src/scripts/dr-pipeline/stage-modules/score/evidence-bundle.ps1 (the entrypoint: -Context, -Options, -Preflight) and its descriptor src/manifests/catalog/stage-modules/score/evidence-bundle.json (off in every CELL
# type, advisory, no role, no egress). The module is named by its id: no test here enumerates the folder of the catalog.
# Part of the EvidenceBundle suite: EvidenceBundle.Tests.ps1 (the writer), EvidenceBundle.Run.Tests.ps1, EvidenceBundle.Verify.Tests.ps1, EvidenceBundle.Schema.Tests.ps1 and EvidenceBundle.Common.Tests.ps1.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    # A folder that makes the module answer unavailable(customer-config): the change that is made to the sample artifacts folder (the change is in BeforeAll under the same key).
    $script:NotReady = @(
        @{ Key = 'no-records'; Label = 'no stage record holds a result' }
        @{ Key = 'no-work'; Label = 'the folder evidence/work is not there' }
        @{ Key = 'no-folder'; Label = 'the folder does not exist' }
        @{ Key = 'no-member'; Label = 'the context names no ArtifactsDir' }
        @{ Key = 'option'; Label = 'an option is given' }
    )
    # A folder that the writer or the Run reader refuses: the typed error that the finding names.
    $script:Refused = @(
        @{ Key = 'canary'; Label = 'a result holds a private key block'; Title = 'EvidenceContentRejected (private-key)' }
        @{ Key = 'not-empty'; Label = 'the bundle folder already holds a file'; Title = 'EvidenceOutDirNotEmpty (not-empty)' }
        @{ Key = 'corrupt-record'; Label = 'a stage record is not JSON'; Title = 'EvidenceBundleInvalid (stage-record)' }
        @{ Key = 'duplicate'; Label = 'two results name one module'; Title = 'EvidenceBundleInvalid (duplicate-result)' }
    )
    # The five CELL types of the descriptor.
    $script:CellType = @(
        @{ Name = 'validation-twin' }
        @{ Name = 'recovery-twin-ephemeral' }
        @{ Name = 'recovery-twin-persistent' }
        @{ Name = 'forensic' }
        @{ Name = 'analytics' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    # Commands that the module and its entrypoint never call: Azure, the web, a process, an expression, a file written from text and the host (a variable of BeforeAll: an It reads it at run time).
    $script:Forbidden = @('az', 'azd', 'gh', 'git', 'curl', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'iex', 'Connect-AzAccount', 'Write-Host', 'Set-Content', 'Out-File', 'Add-Content')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'EvidenceBundle.psm1'
    $script:EntryPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'evidence-bundle.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'evidence-bundle.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:SamplePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json'
    Import-Module (Join-Path $script:LibDir 'EvidenceCommon.psm1')
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module $script:ModulePath
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('evidence-module-' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($script:Temp)
    $script:Marker = 'zz-marker-7f3a'

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function Get-ForbiddenCall {
        param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
        $Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
            Where-Object { $null -ne $_.GetCommandName() -and $_.GetCommandName() -in $script:Forbidden } |
            ForEach-Object { $_.GetCommandName() + ' at line ' + $_.Extent.StartLineNumber }
    }

    function Write-ByteFile {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllBytes($Path, $Bytes)
    }

    function Write-Json {
        param([Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Value)
        Write-ByteFile -Path $Path -Bytes (ConvertTo-CanonicalJson -InputObject $Value -AsBytes)
    }

    function Write-Text {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        Write-ByteFile -Path $Path -Bytes $script:Utf8.GetBytes($Text)
    }

    function Get-StageRecord {
        param([AllowNull()][object[]]$ModuleResult, [AllowNull()][object[]]$Engine)
        $record = [ordered]@{ schemaVersion = '2.0'; runId = 'drill-synthetic-0001'; status = 'success' }
        if ($null -ne $ModuleResult) { $record['moduleResults'] = [object[]]$ModuleResult }
        if ($null -ne $Engine) { $record['engines'] = [object[]]$Engine }
        $record
    }

    # An artifacts folder of a run with everything that the module reads: the stage records, evidence/work and the two files of Stage 6.
    function Get-FolderCase {
        $dir = Join-Path $script:Temp ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $artifacts = Join-Path $dir 'artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        $sample = Initialize-EvidenceRunSample -Directory $dir -SamplePath $script:SamplePath
        $results = $sample['Results']
        Write-Json -Path (Join-Path $artifacts 'stage-0-protect-result.json') -Value (Get-StageRecord -ModuleResult @($results[3]))
        Write-Json -Path (Join-Path $artifacts 'stage-2-result.json') -Value (Get-StageRecord -ModuleResult @($results[2]))
        Write-Json -Path (Join-Path $artifacts 'stage-4-result.json') -Value (Get-StageRecord -Engine @($results[1]))
        Write-Json -Path (Join-Path $artifacts 'stage-6-result.json') -Value (Get-StageRecord -ModuleResult @($results[0]))
        Write-Json -Path (Join-Path $artifacts 'measured-recovery.json') -Value $sample['Measured']
        Write-Json -Path (Join-Path $artifacts 'score-v2-result.json') -Value $sample['Score']
        $work = Join-Path (Join-Path $artifacts 'evidence') 'work'
        Write-Json -Path (Join-Path $work 'export-state.json') -Value $sample['Export']
        Write-Json -Path (Join-Path $work 'compliance-mapping.json') -Value $sample['Mappings']
        foreach ($relative in 'report.html', 'cloudevents.ndjson', 'oscal/assessment-results.json') {
            $local = $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)
            Write-ByteFile -Path (Join-Path $work $local) -Bytes ([System.IO.File]::ReadAllBytes((Join-Path (Join-Path $dir 'work') $local)))
        }
        $context = [pscustomobject]@{ RunId = 'drill-synthetic-0001'; CellType = 'validation-twin'; ArtifactsDir = $artifacts; Manifest = [pscustomobject]@{ metadata = [pscustomobject]@{ name = 'synthetic-validation-cell' } } }
        [pscustomobject]@{ Dir = $dir; Artifacts = $artifacts; Work = $work; Bundle = (Join-Path (Join-Path $artifacts 'evidence') 'bundle'); Context = $context; Options = @{} }
    }

    # What makes the module say customer-config, and what makes the writer refuse.
    $script:Break = @{
        'no-records'     = { param($c) foreach ($file in @(Get-ChildItem -LiteralPath $c.Artifacts -Filter 'stage-*-result.json')) { Remove-Item -LiteralPath $file.FullName -Force } }
        'no-work'        = { param($c) Remove-Item -LiteralPath (Join-Path (Join-Path $c.Artifacts 'evidence') 'work') -Recurse -Force }
        'no-folder'      = { param($c) $c.Context.ArtifactsDir = Join-Path $c.Dir 'nothing-here' }
        'no-member'      = { param($c) $c.Context = [pscustomobject]@{ RunId = 'drill-synthetic-0001' } }
        'option'         = { param($c) $c.Options = @{ anything = 1 } }
        'canary'         = { param($c) $r = Read-EvidenceJson -Path (Join-Path $c.Artifacts 'stage-2-result.json'); $r['moduleResults'][0]['findings'] = [object[]]@([ordered]@{ id = 'f-1'; severity = 'low'; category = 'recovery'; title = ('-----BEGIN ' + 'PRIVATE KEY-----') }); Write-Json -Path (Join-Path $c.Artifacts 'stage-2-result.json') -Value $r }
        'not-empty'      = { param($c) Write-Text -Path (Join-Path $c.Bundle 'keep.txt') -Text 'keep' }
        'corrupt-record' = { param($c) Write-Text -Path (Join-Path $c.Artifacts 'stage-2-result.json') -Text '{ not json' }
        'duplicate'      = { param($c) Write-Json -Path (Join-Path $c.Artifacts 'stage-3-result.json') -Value (Get-StageRecord -ModuleResult @((Read-EvidenceJson -Path (Join-Path $c.Artifacts 'stage-2-result.json'))['moduleResults'][0])) }
    }
}

AfterAll {
    if (Test-Path -LiteralPath $script:Temp) { Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Invoke-EvidenceBundle: the result of the module' {
    It 'writes the bundle and returns one complete stage-module result for the module evidence-bundle in the stage score' {
        $case = Get-FolderCase
        $result = Invoke-EvidenceBundle -Context $case.Context
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.schemaVersion | Should -BeExactly '2.0'
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'evidence-bundle'
        $result.module.class | Should -BeExactly 'evidence-exporter'
        $result.module.maturity | Should -BeExactly 'ga'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'bundle'
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        @($result.measurements).Count | Should -Be 0
    }

    It 'adds one info finding of the category compliance that names evidence/bundle/bundle.json and holds the SHA-256 of the bundle' {
        $case = Get-FolderCase
        $result = Invoke-EvidenceBundle -Context $case.Context
        @($result.findings).Count | Should -Be 1
        $finding = $result.findings[0]
        $finding.id | Should -BeExactly 'evidence-bundle-written'
        $finding.severity | Should -BeExactly 'info'
        $finding.category | Should -BeExactly 'compliance'
        $finding.evidenceRef | Should -BeExactly 'evidence/bundle/bundle.json'
        $hash = Get-EvidenceHash -Path (Join-Path $case.Bundle 'bundle.json')
        $finding.title | Should -BeLike ('*' + $hash + '*')
        $result.evidence.artifactPath | Should -BeExactly 'evidence/bundle/bundle.json'
    }

    It 'writes the bundle that Test-EvidenceBundle verifies, from the files of the folder, and nothing outside evidence/bundle' {
        $case = Get-FolderCase
        $before = Get-EvidenceTreeSnapshot -Directory $case.Dir
        $null = Invoke-EvidenceBundle -Context $case.Context
        $verdict = Test-EvidenceBundle -Path $case.Bundle
        $verdict.Valid | Should -BeTrue
        $verdict.Export | Should -BeExactly 'verified'
        $now = @(Get-EvidenceTreeSnapshot -Directory $case.Dir) -split "`n"
        $added = @($now | Where-Object { $_ -notin (@($before) -split "`n") })
        @($added | Where-Object { $_ -notmatch '\Aartifacts/evidence/bundle/' }).Count | Should -Be 0
    }

    It 'answers unavailable(customer-config) with no finding when <Label>' -ForEach $script:NotReady {
        $case = Get-FolderCase
        & $script:Break[$Key] $case
        $result = Invoke-EvidenceBundle -Context $case.Context -Options $case.Options
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.findings).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path (Join-Path $case.Artifacts 'evidence') 'bundle') | Should -BeFalse
    }

    It 'answers unavailable(engine-error) with one info finding that names the typed error and never a message, when <Label>' -ForEach $script:Refused {
        $case = Get-FolderCase
        & $script:Break[$Key] $case
        $result = Invoke-EvidenceBundle -Context $case.Context
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'evidence-bundle-refused'
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'compliance'
        $result.findings[0].title | Should -BeExactly ('The evidence bundle was not written: ' + $Title + '.')
        $text = ConvertTo-Json -InputObject $result -Depth 10
        $text | Should -Not -Match 'PRIVATE KEY'
        $text | Should -Not -Match ([regex]::Escape($case.Dir))
    }

    It 'writes nothing when the writer refuses a result that holds a canary' {
        $case = Get-FolderCase
        & $script:Break['canary'] $case
        $null = Invoke-EvidenceBundle -Context $case.Context
        Test-Path -LiteralPath $case.Bundle | Should -BeFalse
    }

    It 'answers not-applicable(whatif) under -WhatIf, writes nothing and adds no finding' {
        $case = Get-FolderCase
        $before = Get-EvidenceTreeSnapshot -Directory $case.Dir
        $result = Invoke-EvidenceBundle -Context $case.Context -WhatIf
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.coverage.reason | Should -BeExactly 'whatif'
        @($result.findings).Count | Should -Be 0
        (Get-EvidenceTreeSnapshot -Directory $case.Dir) | Should -BeExactly $before
        Test-Path -LiteralPath $case.Bundle | Should -BeFalse
    }

    It 'answers -Preflight with one row { id, ok, kind, message }: the work directory exists, and nothing is written' {
        $case = Get-FolderCase
        $before = Get-EvidenceTreeSnapshot -Directory $case.Dir
        $row = Invoke-EvidenceBundle -Context $case.Context -Preflight
        (@($row.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,ok,kind,message'
        $row.id | Should -BeExactly 'customer-config'
        $row.kind | Should -BeExactly 'customer-config'
        $row.ok | Should -BeTrue
        (Get-EvidenceTreeSnapshot -Directory $case.Dir) | Should -BeExactly $before
        Test-Path -LiteralPath $case.Bundle | Should -BeFalse
    }

    It 'answers -Preflight with ok false and a remediation when <Label>' -ForEach @($script:NotReady | Where-Object { $_.Key -cin @('no-work', 'no-folder', 'no-member', 'option') }) {
        $case = Get-FolderCase
        & $script:Break[$Key] $case
        $row = Invoke-EvidenceBundle -Context $case.Context -Options $case.Options -Preflight
        (@($row.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,ok,kind,message,remediation'
        $row.ok | Should -BeFalse
        $row.remediation | Should -Not -BeNullOrEmpty
        $row.message | Should -Not -Match ([regex]::Escape($case.Dir))
    }

    It 'reads the clock in one place only, for the times of the result, and a completion before the start is the start' {
        $case = Get-FolderCase
        $env:EVIDENCE_NOW = '0'
        Mock -ModuleName EvidenceBundle -CommandName Get-EvidenceBundleNow -MockWith {
            $call = [int]$env:EVIDENCE_NOW
            $env:EVIDENCE_NOW = [string]($call + 1)
            if ($call -eq 0) { [datetime]::new(2026, 10, 20, 12, 0, 0, [System.DateTimeKind]::Utc) } else { [datetime]::new(2026, 10, 20, 11, 0, 0, [System.DateTimeKind]::Utc) }
        }
        try { $result = Invoke-EvidenceBundle -Context $case.Context }
        finally { Remove-Item -LiteralPath Env:\EVIDENCE_NOW -ErrorAction SilentlyContinue }
        $result.startedAt | Should -BeLike '2026-10-20T12:00:00*Z'
        $result.completedAt | Should -BeLike '2026-10-20T12:00:00*Z'
        $result.durationMs | Should -Be 0
        (Read-EvidenceJson -Path (Join-Path $case.Bundle 'bundle.json'))['run']['completedAt'] | Should -BeExactly '2026-10-20T10:38:02Z'
    }

    It 'has the surface of Invoke-EvidenceBundle: -Context mandatory, -Options a hashtable, -Preflight a switch, SupportsShouldProcess, nothing positional' {
        (Get-EvidenceSurfaceText -Command (Get-Command Invoke-EvidenceBundle -Module EvidenceBundle)) | Should -BeExactly (@(
                'name=Invoke-EvidenceBundle'
                'shouldProcess=True'
                'set=__AllParameterSets default=False'
                '  Context:System.Management.Automation.PSObject:mandatory=True:position=-:pipeline=False'
                '  Options:System.Collections.Hashtable:mandatory=False:position=-:pipeline=False'
                '  Preflight:System.Management.Automation.SwitchParameter:mandatory=False:position=-:pipeline=False'
            ) -join "`n")
    }
}

Describe 'evidence-bundle.ps1: the entrypoint of the module' {
    It 'has the form of an entrypoint: -Context, -Options and -Preflight, SupportsShouldProcess, strict mode, a plain import of the library and one call' {
        Test-Path -LiteralPath $script:EntryPath -PathType Leaf | Should -BeTrue
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:EntryPath, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
        $text = [System.IO.File]::ReadAllText($script:EntryPath)
        $text | Should -Match '(?m)^#Requires -Version 7\.4'
        $text | Should -Match 'Set-StrictMode -Version Latest'
        $text | Should -Match "Import-Module \(Join-Path \`$libDir 'EvidenceBundle\.psm1'\)"
        $text | Should -Not -Match 'Import-Module[^\r\n]*-Force'
        $parameter = @($tree.ParamBlock.Parameters)
        ($parameter | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
        $parameter[0].StaticType.FullName | Should -BeExactly 'System.Management.Automation.PSObject'
        $parameter[1].StaticType.FullName | Should -BeExactly 'System.Collections.Hashtable'
        $parameter[2].StaticType.FullName | Should -BeExactly 'System.Management.Automation.SwitchParameter'
        $text | Should -Match 'SupportsShouldProcess'
        @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-EvidenceBundle' }, $true)).Count | Should -Be 1
    }

    It 'calls neither Azure nor the web nor a process, and writes the host nothing' {
        $planted = [System.Management.Automation.Language.Parser]::ParseInput('az account show; Write-Host x; & $dynamic', [ref]$null, [ref]$null)
        @(Get-ForbiddenCall -Tree $planted).Count | Should -Be 2
        foreach ($path in $script:EntryPath, $script:ModulePath) {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            (@(Get-ForbiddenCall -Tree $tree) -join '; ') | Should -BeExactly ''
        }
    }

    It 'has no non-ASCII character in the entrypoint or in the descriptor' {
        foreach ($path in $script:EntryPath, $script:DescriptorPath) { @([System.IO.File]::ReadAllBytes($path) | Where-Object { $_ -gt 127 }).Count | Should -Be 0 }
    }

    It 'returns the result of the module when it is run as a script, and the row under -Preflight, and nothing is written under -WhatIf' {
        $case = Get-FolderCase
        $row = & $script:EntryPath -Context $case.Context -Preflight
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeTrue
        $null = & $script:EntryPath -Context $case.Context -WhatIf
        Test-Path -LiteralPath $case.Bundle | Should -BeFalse
        $result = & $script:EntryPath -Context $case.Context
        $result.module.id | Should -BeExactly 'evidence-bundle'
        $result.coverage.state | Should -BeExactly 'complete'
        Test-Path -LiteralPath (Join-Path $case.Bundle 'bundle.json') | Should -BeTrue
    }
}

Describe 'evidence-bundle.json: the descriptor of the module' {
    BeforeAll {
        $script:Descriptor = Read-EvidenceJson -Path $script:DescriptorPath
        $script:DescriptorSchemaText = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath)
    }

    It 'validates against stage-module-descriptor.schema.json, which refuses an empty object' {
        [bool](Test-Json -Json '{}' -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        [bool](Test-Json -Json ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'names the module: id, stage, group, class, maturity, tier, status and the verdict source' {
        $script:Descriptor['id'] | Should -BeExactly 'evidence-bundle'
        $script:Descriptor['stage'] | Should -BeExactly 'score'
        $script:Descriptor['group'] | Should -BeExactly 'evidence'
        $script:Descriptor['class'] | Should -BeExactly 'evidence-exporter'
        $script:Descriptor['maturity'] | Should -BeExactly 'ga'
        $script:Descriptor['native'] | Should -BeTrue
        $script:Descriptor['status'] | Should -BeExactly 'in-development'
        $script:Descriptor['tier'] | Should -BeExactly 'P1'
        $script:Descriptor['verdictSource'] | Should -BeExactly 'control-plane'
        @($script:Descriptor['appliesTo']) | Should -Be @('environment')
        $script:Descriptor['weight'] | Should -Be 0
        $script:Descriptor['implementation']['script'] | Should -BeExactly 'evidence-bundle.ps1'
        @($script:Descriptor['docs']) | Should -Be @('S05', 'S06', 'S07')
        @($script:Descriptor['retires']).Count | Should -Be 0
        @($script:Descriptor['reasons']) | Should -Be @('whatif')
    }

    It 'is off in <Name>, advisory and not required: nothing runs unless an operator turns it on' -ForEach $script:CellType {
        $default = $script:Descriptor['defaults']['byCellType'][$Name]
        $default['enabled'] | Should -BeFalse
        $default['mode'] | Should -BeExactly 'advisory'
        $default['required'] | Should -BeFalse
    }

    It 'has exactly the five CELL types in its defaults' {
        (@($script:Descriptor['defaults']['byCellType'].Keys) | Sort-Object) -join ',' | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
    }

    It 'needs no role, makes no egress and bills nothing: it writes local files' {
        @($script:Descriptor['identityRoles']).Count | Should -Be 0
        @($script:Descriptor['egress']).Count | Should -Be 0
        $script:Descriptor['billing']['model'] | Should -BeExactly 'none'
        $script:Descriptor['billing']['unit'] | Should -BeExactly 'none'
    }

    It 'has one prerequisite, customer-config, and takes no option' {
        @($script:Descriptor['prerequisites']).Count | Should -Be 1
        $script:Descriptor['prerequisites'][0]['id'] | Should -BeExactly 'customer-config'
        $script:Descriptor['prerequisites'][0]['kind'] | Should -BeExactly 'customer-config'
        $script:Descriptor['options']['defaults'].Count | Should -Be 0
        $script:Descriptor['options']['schema']['additionalProperties'] | Should -BeFalse
        $script:Descriptor['options']['schema']['properties'].Count | Should -Be 0
    }

    It 'has the script that it names, in the folder of its stage' {
        Test-Path -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:EntryPath))) 'stage-modules' 'score' $script:Descriptor['implementation']['script']) -PathType Leaf | Should -BeTrue
    }

    It 'is the only descriptor of its id in the catalog and sits in the folder of its stage' {
        $stageModules = Split-Path -Parent (Split-Path -Parent $script:DescriptorPath)
        $found = @(Get-ChildItem -LiteralPath $stageModules -Recurse -Filter 'evidence-bundle.json' -File)
        $found.Count | Should -Be 1
        $found[0].Directory.Name | Should -BeExactly $script:Descriptor['stage']
    }
}
