#Requires -Version 7.4
#Requires -Modules Pester

# The hybrid-connect coherence suite holds the fake az of the kit under a provider script. The rule families prove that the six
# slices fit are in this file and in the part files beside it (Coherence.<Part>.Tests.ps1), each with a proof that its rule refuses made-up bad input.
# Nothing here reaches Azure: az is faked underneath the real wrappers, and every secret-shaped sample is built at run time.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    # What the file loads or changes is put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:AzBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    function global:az { throw 'az was called by a test that must never call it' }
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzBefore)`n}")) }
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'the fake az of the kit answers for a call that has a script file on its call stack' {

    BeforeAll {
        # A script FILE puts its own script scope between the test and the module that the fake az stands in for: that is what a stage script does when it calls Invoke-ScanAzRest.
        $script:CallProbe = Join-Path $TestDrive 'probe-call.ps1'
        [System.IO.File]::WriteAllText($script:CallProbe, @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Uri, [hashtable]$UriParameter)
Set-StrictMode -Version Latest
if ($PSBoundParameters.ContainsKey('UriParameter')) { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri $Uri -UriParameter $UriParameter }
else { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri $Uri }
'@)
        $script:RouteProbe = Join-Path $TestDrive 'probe-route.ps1'
        [System.IO.File]::WriteAllText($script:RouteProbe, @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Mock, [string]$Method = 'GET', [int]$Status = 0)
Set-StrictMode -Version Latest
if ($Status -gt 0) { Add-ConnectMockRoute -Mock $Mock -Method $Method -PathPattern 'probe-route' -Status $Status -Code 'ProbeCode' }
else { Add-ConnectMockRoute -Mock $Mock -Method $Method -PathPattern 'probe-route' -Body @{ ok = $true } }
'@)
    }

    It 'answers a body route to a call that a script file makes' {
        $mock = New-ConnectMock -Route @(@{ Method = 'GET'; PathPattern = 'probe-call'; Body = @{ answered = 'yes' } })
        $answer = & $script:CallProbe -Uri '/probe-call?api-version=2025-01-01'
        $answer.answered | Should -BeExactly 'yes'
        @(Get-ConnectMockCall -Mock $mock) | Should -HaveCount 1
        @(Get-ConnectMockCall -Mock $mock)[0].Matched | Should -BeTrue
        @(Get-ConnectMockCall -Mock $mock)[0].Method | Should -BeExactly 'GET'
        Assert-NoUnmatchedCall -Mock $mock
    }

    It 'reads the options of the call that it records (the query parameters of a call that a script file makes)' {
        $mock = New-ConnectMock -Route @(@{ Method = 'GET'; PathPattern = 'probe-call.*skiptoken=page2'; Body = @{ page = 2 } })
        $answer = & $script:CallProbe -Uri '/probe-call?api-version=2025-01-01' -UriParameter @{ '$skiptoken' = 'page2' }
        $answer.page | Should -Be 2
        @(Get-ConnectMockCall -Mock $mock)[0].UriParameter['$skiptoken'] | Should -BeExactly 'page2'
    }

    It 'answers a failure route in the error form of az, with the phrase of the status, to a call that a script file makes' {
        $null = New-ConnectMock -Route @(@{ Method = 'GET'; PathPattern = 'probe-call'; Status = 404; Code = 'ResourceNotFound' })
        { & $script:CallProbe -Uri '/probe-call?api-version=2025-01-01' } | Should -Throw -ErrorId 'ScanAzRestFailed' -ExpectedMessage '*status 404, service code ResourceNotFound*'
    }

    It 'throws for a call that no route names, from a script file as from the test, and records it' {
        $mock = New-ConnectMock -Route @(@{ Method = 'GET'; PathPattern = 'a-route-that-is-never-called'; Body = @{} })
        { & $script:CallProbe -Uri '/probe-call?api-version=2025-01-01' } | Should -Throw
        $mock.Unmatched | Should -HaveCount 1
        { Assert-NoUnmatchedCall -Mock $mock } | Should -Throw
    }

    It 'adds a body route from a script file (the table of verbs is not read from the scope of the script)' {
        $mock = New-ConnectMock
        & $script:RouteProbe -Mock $mock
        $mock.Routes | Should -HaveCount 1
        $mock.Routes[0].Method | Should -BeExactly 'GET'
    }

    It 'adds a failure route from a script file (the table of phrases is not read from the scope of the script)' {
        $mock = New-ConnectMock
        & $script:RouteProbe -Mock $mock -Status 429
        $mock.Routes | Should -HaveCount 1
        $mock.Routes[0].Status | Should -Be 429
    }

    It 'still refuses a verb that is not one of the five and a status with no phrase, from a script file, with the reason of each' {
        $mock = New-ConnectMock
        { & $script:RouteProbe -Mock $mock -Method TRACE } | Should -Throw -ExpectedMessage '*names one of GET, PUT, POST, PATCH or DELETE*'
        { & $script:RouteProbe -Mock $mock -Status 418 } | Should -Throw -ExpectedMessage '*no phrase in the error form of az*'
        $mock.Routes | Should -HaveCount 0
    }
}

Describe 'what the group repeats on purpose, and the knowledge in each copy that must not drift' {

    BeforeAll {
        . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
        foreach ($name in @('ConnectCommon', 'ConnectDiscovery', 'ConnectRecommend', 'IngestPath', 'EgressCostModel', 'ConnectInstall', 'MarsRestore', 'ConnectPackage')) {
            Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
        }
        $script:HostScriptText = [System.IO.File]::ReadAllText((Join-Path $script:LibDir 'MarsHostRestore.ps1'))
    }

    It 'the private error builder <Builder> of <Module> gives the id, category, message and exception type that the shared builder gives' -ForEach @(
        @{ Module = 'ConnectDiscovery'; Builder = 'Get-ConnectErrorRecord'; Form = 'IdMessage' }
        @{ Module = 'ConnectRecommend'; Builder = 'Get-ConnectErrorRecord'; Form = 'IdMessage' }
        @{ Module = 'ConnectRecommend'; Builder = 'New-ReportError'; Form = 'ReasonMessage' }
        @{ Module = 'IngestPath'; Builder = 'Get-IngestErrorRecord'; Form = 'Message' }
        @{ Module = 'EgressCostModel'; Builder = 'Get-EgressErrorRecord'; Form = 'Message' }
    ) {
        $shared = Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'A fixed message.'
        $copy = & (Get-Module -Name $Module) {
            param([string]$Builder, [string]$Form)
            switch -CaseSensitive ($Form) {
                'IdMessage' { & $Builder -Id 'ConnectConfigError' -Message 'A fixed message.' }
                'ReasonMessage' { & $Builder -Reason 'bad-path' -Message 'A fixed message.' }
                default { & $Builder -Message 'A fixed message.' }
            }
        } $Builder $Form
        $copy | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $copy.FullyQualifiedErrorId | Should -BeExactly $shared.FullyQualifiedErrorId
        $copy.CategoryInfo.Category | Should -Be $shared.CategoryInfo.Category
        $copy.Exception.Message | Should -BeExactly $shared.Exception.Message
        $copy.Exception.GetType().FullName | Should -BeExactly $shared.Exception.GetType().FullName
        $copy.TargetObject | Should -BeNullOrEmpty
    }

    It 'the two builders that take a name give the same record for ConnectSecretError as the shared builder' -ForEach @(
        @{ Module = 'ConnectDiscovery'; Builder = 'Get-ConnectErrorRecord' }
        @{ Module = 'ConnectRecommend'; Builder = 'Get-ConnectErrorRecord' }
    ) {
        $shared = Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'A secret was found.'
        $copy = & (Get-Module -Name $Module) { param([string]$Builder) & $Builder -Id 'ConnectSecretError' -Message 'A secret was found.' } $Builder
        $copy.FullyQualifiedErrorId | Should -BeExactly $shared.FullyQualifiedErrorId
        $copy.Exception.Message | Should -BeExactly $shared.Exception.Message
    }

    It 'the context recipe <Function> of <Module> hands New-StageContext the placeholder values of the others: protect, a run id that starts with connect-, global, connect-scope, connect-no-twin, validation-twin' -ForEach @(
        @{ Module = 'ConnectDiscovery'; Function = 'New-ConnectStandaloneContext' }
        @{ Module = 'ConnectInstall'; Function = 'Get-ConnectStepContext' }
        @{ Module = 'ConnectPackage'; Function = 'Get-ConnectPackageContext' }
    ) {
        $path = (Get-Module -Name $Module).Path
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $function = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $Function }, $true))
        $function | Should -HaveCount 1
        $call = @($function[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'New-StageContext' }, $true))
        $call | Should -HaveCount 1
        $argument = @{}
        $element = @($call[0].CommandElements)
        for ($index = 1; $index -lt $element.Count; $index++) {
            if ($element[$index] -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
            $value = $element[$index + 1]
            $argument[$element[$index].ParameterName] = $(if ($value -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $value.Value } else { '<expression>' })
            $index++
        }
        $argument['Stage'] | Should -BeExactly 'protect'
        $argument['Region'] | Should -BeExactly 'global'
        $argument['SourceCellRg'] | Should -BeExactly 'connect-scope'
        $argument['TwinRg'] | Should -BeExactly 'connect-no-twin'
        $argument['CellType'] | Should -BeExactly 'validation-twin'
        $argument['RunId'] | Should -BeExactly '<expression>'
        $call[0].Extent.Text | Should -Match "-RunId \(?['""]connect-"
        (@($argument.Keys | Sort-Object) -join ',') | Should -BeExactly 'ArtifactsDir,CellType,Region,RunId,SourceCellRg,Stage,SubscriptionId,TwinRg'
    }

    It 'the Key Vault data-plane api-version of the host script is the one of the key keyvaultdata' {
        $found = [regex]::Match($script:HostScriptText, "(?m)^\`$script:KeyVaultApiVersion\s*=\s*'(?<v>[^']+)'")
        $found.Success | Should -BeTrue
        $found.Groups['v'].Value | Should -BeExactly (Get-ConnectApiVersion -Service keyvaultdata)
    }

    It 'the Key Vault audience of ConnectInstall, MarsRestore and ConnectPackage is https:// plus the DNS suffix that ConnectInstall holds, and the three are the same text' {
        $install = & (Get-Module -Name ConnectInstall) { [pscustomobject]@{ Resource = $script:KeyVaultResource; Suffix = $script:KeyVaultDnsSuffix } }
        $mars = & (Get-Module -Name MarsRestore) { $script:KeyVaultResource }
        $package = & (Get-Module -Name ConnectPackage) { $script:KeyVaultResource }
        $install.Resource | Should -BeExactly ('https://' + $install.Suffix)
        $mars | Should -BeExactly $install.Resource
        $package | Should -BeExactly $install.Resource
        (Get-ConnectKeyVaultUri -VaultName 'kv-synthetic' -SecretName 'a-secret').StartsWith($install.Resource.Replace('https://', 'https://kv-synthetic.'), [System.StringComparison]::Ordinal) | Should -BeTrue
    }
}
