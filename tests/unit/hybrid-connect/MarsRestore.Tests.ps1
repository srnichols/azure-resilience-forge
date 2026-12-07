#Requires -Version 7.4
#Requires -Modules Pester

# The mars-restore provider (src/scripts/dr-pipeline/stage-modules/restore/mars-restore.ps1) and its library (MarsRestore.psm1).
#
# The REAL wrappers run (Invoke-ScanAzRest, Invoke-ScanAzGraph, Test-RestorePreflight, Get-ConnectProtectedResourceId, Assert-NotProtectedResource, Add-RestoreCleanupRef,
# ConvertTo-ContainerMetadata, Assert-ContainerMetadataName, ConvertTo-RestoreModuleResult); the only things that are faked are the native az (a route table that records every call,
# and answers an unmatched call with an error, so nothing reaches Azure), the role helper Invoke-WithRestoreRole and the cleanup executor Invoke-RestoreCleanup (each
# records its calls and then does what the case says), Get-ForgeRunTag (a fixed -Now) and a thin recorder around Add-RestoreCleanupRef. No host, no Azure, no network.
#
# No test spells a container metadata name: each case builds its metadata with Get-ForgeRunTag and ConvertTo-ContainerMetadata. Every id and message is ASCII.

BeforeDiscovery {
    $script:HostFailureCase = @(
        @{ Name = 'a host run that failed'; Answer = @{ state = 'failed'; reason = 'restore-failed'; stagingRemoved = $true; stagingRemaining = 0 }; Reason = 'engine-error' }
        @{ Name = 'a host run that failed and gave no reason'; Answer = @{ state = 'failed'; reason = ''; stagingRemoved = $true; stagingRemaining = 0 }; Reason = 'engine-error' }
        @{ Name = 'a host without the credential'; Answer = @{ state = 'unavailable'; reason = 'credential-unavailable'; stagingRemoved = $true; stagingRemaining = 0 }; Reason = 'credential-unavailable' }
        @{ Name = 'a host that is not a restore host'; Answer = @{ state = 'unavailable'; reason = 'restore-host'; stagingRemoved = $true; stagingRemaining = 0 }; Reason = 'restore-host' }
        @{ Name = 'a host that is not Windows'; Answer = @{ state = 'unavailable'; reason = 'os'; stagingRemoved = $true; stagingRemaining = 0 }; Reason = 'os' }
        @{ Name = 'a host that gives a reason that is not one of the three'; Answer = @{ state = 'unavailable'; reason = 'some-other-reason'; stagingRemoved = $true; stagingRemaining = 0 }; Reason = 'restore-host' }
        @{ Name = 'a host that kept its staging folder'; Answer = @{ state = 'failed'; reason = 'restore-failed'; stagingRemoved = $false; stagingRemaining = 4 }; Reason = 'engine-error' }
    )
    $script:BadOptionCase = @(
        @{ Name = 'no restore host'; Key = 'restoreHost'; Value = $null; Reason = 'restore-host' }
        @{ Name = 'a restore host of an unknown kind'; Key = 'restoreHost'; Value = @{ kind = 'laptop'; resourceId = 'x'; principalId = '33333333-3333-3333-3333-333333333333' }; Reason = 'restore-host' }
        @{ Name = 'a restore host with no principal'; Key = 'restoreHost'; Value = @{ kind = 'operator'; resourceId = 'x'; principalId = 'not-a-guid' }; Reason = 'restore-host' }
        @{ Name = 'a restore host of kind azure-vm that is no virtual machine'; Key = 'restoreHost'; Value = @{ kind = 'azure-vm'; resourceId = '/subscriptions/x/resourceGroups/y'; principalId = '33333333-3333-3333-3333-333333333333' }; Reason = 'restore-host' }
        @{ Name = 'no target storage account'; Key = 'targetStorageAccountId'; Value = $null; Reason = 'customer-config' }
        @{ Name = 'items that is not a list'; Key = 'items'; Value = 'C:\Data'; Reason = 'customer-config' }
        @{ Name = 'an empty items list'; Key = 'items'; Value = @(); Reason = 'customer-config' }
        @{ Name = 'a relative item path'; Key = 'items'; Value = @('Data\Projects'); Reason = 'customer-config' }
        @{ Name = 'an item path with a wildcard'; Key = 'items'; Value = @('C:\Data\*'); Reason = 'customer-config' }
        @{ Name = 'an item path with a dot-dot segment'; Key = 'items'; Value = @('C:\Data\..\Other'); Reason = 'customer-config' }
        @{ Name = 'an item that is not text'; Key = 'items'; Value = @(42); Reason = 'customer-config' }
        @{ Name = 'a target account that is not an account id'; Key = 'targetStorageAccountId'; Value = 'sttwin01'; Reason = 'customer-config' }
        @{ Name = 'a secret URI that is not a secret URI'; Key = 'passphraseSecretUri'; Value = 'https://example.invalid/secrets/x'; Reason = 'customer-config' }
        @{ Name = 'a source vault that is not a vault id'; Key = 'sourceVaultId'; Value = '/subscriptions/x/resourceGroups/y'; Reason = 'customer-config' }
    )

    # The five characters that end a single-quoted string in PowerShell (its tokenizer takes each of them for a single quote), and values that must stay inert inside one.
    $script:QuoteMark = @(
        @{ Mark = 'U+0027 APOSTROPHE'; Char = [string][char]0x27 }
        @{ Mark = 'U+2018 LEFT SINGLE QUOTATION MARK'; Char = [string][char]0x2018 }
        @{ Mark = 'U+2019 RIGHT SINGLE QUOTATION MARK'; Char = [string][char]0x2019 }
        @{ Mark = 'U+201A SINGLE LOW-9 QUOTATION MARK'; Char = [string][char]0x201A }
        @{ Mark = 'U+201B SINGLE HIGH-REVERSED-9 QUOTATION MARK'; Char = [string][char]0x201B }
    )
    $quoteRun = (@($script:QuoteMark | ForEach-Object { $_.Char })) -join ''
    $hostileText = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($entry in $script:QuoteMark) { $hostileText.Add(@{ Case = $entry.Mark; Hostile = ('x' + $entry.Char + '; Write-Output INJECTED; #') }) }
    $hostileText.Add(@{ Case = 'a mark at the start and at the end of the value'; Hostile = ([string][char]0x2019 + 'x' + [string][char]0x2019) })
    $hostileText.Add(@{ Case = 'all five marks in a row, then a command'; Hostile = ('x' + $quoteRun + '; Write-Output INJECTED; #') })
    $hostileText.Add(@{ Case = 'all five marks in a row, twice'; Hostile = ($quoteRun + $quoteRun) })
    $hostileText.Add(@{ Case = 'a backtick'; Hostile = 'x`; Write-Output INJECTED; #' })
    $hostileText.Add(@{ Case = 'a subexpression'; Hostile = 'x$(Write-Output INJECTED)' })
    $hostileText.Add(@{ Case = 'a variable'; Hostile = 'x$env:COMPUTERNAME' })
    $hostileText.Add(@{ Case = 'a semicolon'; Hostile = 'x; Write-Output INJECTED; #' })
    $hostileText.Add(@{ Case = 'a double quote'; Hostile = 'x"; Write-Output INJECTED; #' })
    $hostileText.Add(@{ Case = 'a pipe and an ampersand'; Hostile = 'x | Write-Output INJECTED & whoami' })
    $script:QuoteRow = @(foreach ($target in @('SourceMachine', 'VaultFilePath', 'Item')) { foreach ($row in $hostileText) { @{ Target = $target; Case = $row.Case; Hostile = $row.Hostile } } })
    # CR, LF and NUL at the start, in the middle and at the end of an item (every entry of options.items is refused like a named value).
    $script:ItemBreakRow = @(foreach ($breakMark in @(@{ Label = 'a line feed'; Char = [string][char]10 }, @{ Label = 'a carriage return'; Char = [string][char]13 }, @{ Label = 'a null character'; Char = [string][char]0 })) {
            @{ Name = ($breakMark.Label + ' at the start'); Bad = ($breakMark.Char + 'C:\Data\x') }
            @{ Name = ($breakMark.Label + ' in the middle'); Bad = ('C:\Data\' + $breakMark.Char + 'x') }
            @{ Name = ($breakMark.Label + ' at the end'); Bad = ('C:\Data\x' + $breakMark.Char) }
        })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'hybrid-connect' '_common.ps1')
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'mars-restore.ps1'
    $script:ModulePath = Join-Path $script:LibDir 'MarsRestore.psm1'
    $script:HostScriptPath = Join-Path $script:LibDir 'MarsHostRestore.ps1'
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:AzBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    $script:StartedAt = [datetime]::UtcNow
    function global:az { throw 'az was called by a test that must never call it' }

    # RestoreProvider loads first, followed by the wrapper module and then the mocks.
    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreRole.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop
    $script:Surface = Register-ContainerMetadataSurface
    $script:RealAddRef = Get-Command -Name Add-RestoreCleanupRef -CommandType Function

    $script:Sub = '11111111-1111-1111-1111-111111111111'
    $script:OtherSub = '22222222-2222-2222-2222-222222222222'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:TwinRg = 'rg-forge-conn-twin'
    $script:SourceRg = 'rg-cell-source'
    $script:HostRg = 'rg-restore-host'
    $script:Principal = '33333333-3333-3333-3333-333333333333'
    $script:VaultId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:SourceRg)/providers/Microsoft.RecoveryServices/vaults/rsv-source"
    $script:AccountId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/sttwin01"
    $script:HostId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:HostRg)/providers/Microsoft.Compute/virtualMachines/vm-mars-01"
    $script:SecretUri = 'https://kv-forge-test.vault.azure.net/secrets/mars-passphrase'
    $script:KeyVaultId = "/subscriptions/$($script:Sub)/resourceGroups/rg-keys/providers/Microsoft.KeyVault/vaults/kv-forge-test"
    $script:ItemId = "$($script:VaultId)/backupFabrics/Azure/protectionContainers/mab-vm-mars-01/protectedItems/files-01"
    $script:ContainerName = "restore-$($script:Run)"
    $script:ContainerId = "$($script:AccountId)/blobServices/default/containers/$($script:ContainerName)"
    $script:StagingPath = "C:\ProgramData\ForgeConnect\restore-staging\$($script:Run)"
    $script:FixedNow = [datetime]::new(2026, 11, 10, 18, 0, 0, [System.DateTimeKind]::Utc)
    $script:Tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 120 -Now $script:FixedNow
    $script:Mapped = ConvertTo-ContainerMetadata -RunTag $script:Tag
    $script:Canary = 'CANARY-' + [guid]::NewGuid().ToString('N')
    $script:CanaryJwt = New-ConnectCanary -Kind jwt
    $script:ProtectedGroup = $script:SourceRg
    $script:ProtectedHostId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:ProtectedGroup)/providers/Microsoft.Compute/virtualMachines/vm-protected"
    $script:WindowsPowerShell = $(if ($IsWindows) { (Get-Command -Name powershell.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source) } else { $null })
    # One value that holds all five single-quote marks of PowerShell and then a second command. Its first typographic mark stands before a plain character, so a quoting that does not double
    # that mark lets the second command out; the marks after it show that none of the five is lost on the way.
    $script:HostileAll = 'x' + [string][char]0x2019 + '; ' + ((@(0x27, 0x2018, 0x2019, 0x201A, 0x201B) | ForEach-Object { [string][char]$_ }) -join '') + '; Write-Output INJECTED; #'

    # The line that the Run Command action (or the operator) runs is only PARSED here, never run: how many commands it holds, how many parse errors, and what each parameter of the
    # host script is given as a string. A value that leaves its quotes makes a second command.
    function Get-ParsedHostLine {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Line, [ref]$null, [ref]$errors)
        $commands = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $named = @{}
        if ($commands.Count -ge 1) {
            $elements = @($commands[0].CommandElements)
            for ($index = 0; $index -lt $elements.Count - 1; $index++) {
                if ($elements[$index] -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
                $next = $elements[$index + 1]
                if ($next -is [System.Management.Automation.Language.ArrayLiteralAst]) {
                    $named[$elements[$index].ParameterName] = @($next.Elements | ForEach-Object { if ($_ -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Value } else { '<' + $_.GetType().Name + '>' } })
                }
                elseif ($next -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $named[$elements[$index].ParameterName] = @($next.Value) }
                else { $named[$elements[$index].ParameterName] = @('<' + $next.GetType().Name + '>') }
            }
        }
        [pscustomobject]@{ ErrorCount = @($errors).Count; CommandCount = $commands.Count; Named = $named }
    }

    # The one-line script of the single Run Command call of a mode that a provider run sent to the virtual machine.
    function Get-SentHostLine {
        param([Parameter(Mandatory)]$Az, [Parameter(Mandatory)][string]$Mode)
        $posts = @($Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Url -match 'virtualMachines/vm-mars-01/runCommand' -and $_.Body -match "-Mode $Mode" })
        if ($posts.Count -ne 1) { throw "expected one $Mode Run Command call, found $($posts.Count)" }
        [string](($posts[0].Body | ConvertFrom-Json).script[0])
    }

    function New-Ctx {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Run = $script:Run, [hashtable]$Extension = @{ TtlMinutes = 120 }, [pscustomobject]$Manifest = $null, [ValidateSet('', 'plan')][string]$PreflightMode = '')
        $vnet = "/subscriptions/$($script:Sub)/resourcegroups/$($script:TwinRg)/providers/microsoft.network/virtualnetworks/vnet-twin"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        $arguments = @{
            Stage = 'restore'; RunId = $Run; SubscriptionId = $script:Sub; Region = 'westus'; SourceCellRg = $script:SourceRg; TwinRg = $script:TwinRg; CellType = 'validation-twin'
            ArtifactsDir = (Join-Path ([System.IO.Path]::GetTempPath()) 'forge-hybrid-connect-never-created'); Stage1Result = $stage1; Extension = $Extension
        }
        if ($null -ne $Manifest) { $arguments['Manifest'] = $Manifest }
        $context = New-StageContext @arguments
        if ($PreflightMode.Length -gt 0) { Add-Member -InputObject $context -NotePropertyName 'PreflightMode' -NotePropertyValue $PreflightMode }
        $context
    }

    function New-Option {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Override = @{}, [string[]]$Remove = @())
        $option = @{
            sourceVaultId          = $script:VaultId
            restoreHost            = @{ kind = 'azure-vm'; resourceId = $script:HostId; principalId = $script:Principal }
            items                  = @('C:\Data\Projects', 'D:\Archive')
            targetStorageAccountId = $script:AccountId
            passphraseSecretUri    = $script:SecretUri
        }
        foreach ($name in $Override.Keys) { $option[$name] = $Override[$name] }
        foreach ($name in $Remove) { $option.Remove($name) }
        $option
    }

    function New-HostJson {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Mode = 'Restore', [hashtable]$Override = @{})
        $answer = [ordered]@{
            mode = $Mode; state = 'completed'; reason = ''; recoveryPointTime = '2026-11-08T01:00:00Z'
            jobStartedAt = '2026-11-10T18:01:00Z'; jobCompletedAt = '2026-11-10T18:06:00Z'; uploadCompletedAt = '2026-11-10T18:07:30Z'
            fileCount = 12; bytes = 3456; stagingPath = $script:StagingPath; stagingRemoved = $true; stagingRemaining = 0
        }
        if ($Mode -ceq 'Check') {
            $answer['state'] = 'ok'; $answer['windows'] = $true; $answer['serverCore'] = $false; $answer['agentPresent'] = $true; $answer['agentVersion'] = '2.0.9262.0'; $answer['credentialSource'] = 'none'
        }
        foreach ($name in $Override.Keys) { $answer[$name] = $Override[$name] }
        ConvertTo-Json -InputObject $answer -Compress
    }

    function New-RunCommandAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Json)
        @{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; level = 'Info'; message = "a line of noise`n$Json" }) }
    }

    # The routes of one healthy world; a case puts its own routes first (the first route that matches answers).
    function Get-StandardRoute {
        [CmdletBinding()]
        param([switch]$ContainerExists)
        $points = @(
            @{ id = "$($script:ItemId)/recoveryPoints/20261106"; properties = @{ recoveryPointTime = '2026-11-06T01:00:00Z' } }
            @{ id = "$($script:ItemId)/recoveryPoints/20261108"; properties = @{ recoveryPointTime = '2026-11-08T01:00:00Z' } }
            @{ id = "$($script:ItemId)/recoveryPoints/20261107"; properties = @{ recoveryPointTime = '2026-11-07T01:00:00Z' } }
        )
        $container = $(if ($ContainerExists) {
                @{ Method = 'GET'; PathPattern = "containers/$($script:ContainerName)\?api-version"; Body = @{ properties = @{ metadata = $script:Mapped } } }
            }
            else { @{ Method = 'GET'; PathPattern = "containers/$($script:ContainerName)\?api-version"; Status = 404; Code = 'ContainerNotFound' } })
        @(
            @{ Method = 'GET'; PathPattern = 'vaults/rsv-source\?api-version'; Body = @{ location = 'westus'; properties = @{ publicNetworkAccess = 'Enabled'; privateEndpointConnections = @() } } }
            @{ Method = 'GET'; PathPattern = 'Microsoft\.Resources/tags/default'; Body = @{ properties = @{ tags = @{} } } }
            @{ Method = 'GET'; PathPattern = 'Microsoft\.Authorization/permissions'; Body = @{ value = @(@{ actions = @('*'); notActions = @() }) } }
            @{ Method = 'GET'; PathPattern = '/backupProtectionContainers'; Body = @{ value = @(@{ properties = @{ friendlyName = 'vm-mars-01.contoso.com' } }) } }
            @{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $script:ItemId; properties = @{ friendlyName = 'vm-mars-01.contoso.com' } }) } }
            @{ Method = 'GET'; PathPattern = '/recoveryPoints'; Body = @{ value = $points } }
            @{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mars-01\?api-version'; Body = @{ properties = @{ storageProfile = @{ osDisk = @{ osType = 'Windows' } }; instanceView = @{ statuses = @(@{ code = 'PowerState/running' }) } } } }
            @{ Method = 'GET'; PathPattern = 'kv-forge-test\.vault\.azure\.net/secrets/mars-passphrase/versions'; Body = @{ value = @(@{ id = 'v1'; attributes = @{ enabled = $true; exp = ([DateTimeOffset]::UtcNow.AddDays(30).ToUnixTimeSeconds()) } }) } }
            @{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; BodyPattern = 'microsoft\.keyvault/vaults'; Body = @{ data = @(@{ id = $script:KeyVaultId }); resultTruncated = 'false' } }
            @{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; BodyPattern = 'microsoft\.recoveryservices/vaults'; Body = @{ data = @(@{ id = $script:VaultId }); resultTruncated = 'false' } }
            @{ Method = 'GET'; PathPattern = 'roleDefinitions\?api-version.*Storage Blob Data Contributor'; Body = @{ value = @(@{ id = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleDefinitions/aaaaaaaa-0000-0000-0000-000000000001" }) } }
            @{ Method = 'GET'; PathPattern = 'roleDefinitions\?api-version.*Key Vault Secrets User'; Body = @{ value = @(@{ id = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleDefinitions/aaaaaaaa-0000-0000-0000-000000000002" }) } }
            $container
            @{ Method = 'PUT'; PathPattern = "containers/$($script:ContainerName)\?api-version"; Body = @{ properties = @{} } }
            @{ Method = 'POST'; PathPattern = 'virtualMachines/vm-mars-01/runCommand'; BodyPattern = '-Mode Check'; Body = (New-RunCommandAnswer -Json (New-HostJson -Mode Check)) }
            @{ Method = 'POST'; PathPattern = 'virtualMachines/vm-mars-01/runCommand'; BodyPattern = '-Mode Restore'; Body = (New-RunCommandAnswer -Json (New-HostJson)) }
        )
    }

    # The recorder over the routes of one case (the case's own first), and nothing else; the real shared helpers run.
    function Initialize-Az {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable[]]$Override = @(), [switch]$ContainerExists)
        $script:Az = New-ConnectMock -Route (@($Override) + @(Get-StandardRoute -ContainerExists:$ContainerExists))
    }

    # The fake of the role helper: it records the call and then does what the case says (Initialize-Case -Role). The provider holds the container role and, inside the script block of that call, the secret role, so the helper is called again
    # from the script block that this fake runs. That is why the fake is a function that Initialize-Case puts in front of the helper with an alias (the place where Pester puts a mock) and not the body of a Mock: since Pester 6.3.0 a call
    # that reaches a mock from inside the body of the same mock runs the real command (pester/Pester#3097), so a Mock would send the second role to the real helper and the case would not see it.
    function Invoke-RoleHelperFake {
        param([string]$PrincipalId, [string]$Scope, [object]$RoleDefinition, [scriptblock]$Probe, [scriptblock]$ScriptBlock)
        $script:RoleCall.Add([pscustomobject]@{ PrincipalId = $PrincipalId; Scope = $Scope; RoleDefinition = $RoleDefinition; HasProbe = ($null -ne $Probe); Probe = $Probe })
        if ($script:RoleMode -ceq 'unavailable') { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'budget'; Value = $null } }
        if ($script:RoleMode -ceq 'throws') { throw "$($script:Canary) thrown by the role helper" }
        $value = & $ScriptBlock
        if ($script:RoleMode -ceq 'revoke-fails') { throw [RestoreRoleRevokeError]::new('service-error', "$Scope/providers/Microsoft.Authorization/roleAssignments/x", 'The revoke failed.', $null) }
        [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $value }
    }

    # One case: the recorder and the fakes of this file (a role helper and a cleanup executor that record what they are given, a fixed tag, a recorder around the ref call).
    function Initialize-Case {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable[]]$Override = @(), [switch]$ContainerExists, [ValidateSet('ok', 'unavailable', 'revoke-fails', 'throws')][string]$Role = 'ok')
        Initialize-Az -Override $Override -ContainerExists:$ContainerExists
        $script:RoleMode = $Role
        $script:RoleCall = [System.Collections.Generic.List[object]]::new()
        $script:CleanupCall = [System.Collections.Generic.List[object]]::new()
        $script:CleanupBound = [System.Collections.Generic.List[object]]::new()
        $script:TagCall = [System.Collections.Generic.List[object]]::new()
        Mock Get-ForgeRunTag { $script:TagCall.Add(@{ RunId = $RunId; TtlMinutes = $TtlMinutes; HasNow = $PesterBoundParameters.ContainsKey('Now') }); $script:Tag }
        Mock Add-RestoreCleanupRef {
            $script:Az.Calls.Add([pscustomobject]@{ Method = 'REF'; Url = $ResourceId; UriParameter = $null; Body = $null; Headers = @(); Resource = ''; Matched = $true })
            & $script:RealAddRef @PesterBoundParameters
        }
        Mock Invoke-RestoreCleanup {
            $script:CleanupCall.Add(@($CleanupRefs))
            # The parameters that the call did not pass have no variable under strict mode, so the spy reads the bound ones.
            $script:CleanupBound.Add([pscustomobject]@{
                    Confirm = $(if ($PesterBoundParameters.ContainsKey('Confirm')) { [bool]$PesterBoundParameters['Confirm'] } else { $null })
                    WhatIf  = $(if ($PesterBoundParameters.ContainsKey('WhatIf')) { [bool]$PesterBoundParameters['WhatIf'] } else { $null })
                })
            [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
        }
        Set-Alias -Name Invoke-WithRestoreRole -Value Invoke-RoleHelperFake -Scope Script
    }

    # The provider is dot-sourced inside this function, so it runs in this scope: a $script: variable of this file then means the same thing to the code of the provider and to the
    # mocks that it reaches (a function called under a script file of its own reads the $script: scope of that file). The executor, which runs it with & and its own scope, is
    # exercised in the last Describe but one.
    function Invoke-Provider {
        param([pscustomobject]$Context = (New-Ctx), [hashtable]$Option = (New-Option), [switch]$Preflight)
        $providerArgument = @{ Context = $Context; Options = $Option }
        if ($Preflight) { $providerArgument['Preflight'] = $true }
        . $script:ProviderPath @providerArgument
    }

    function Get-Write {
        param([Parameter(Mandatory)]$Az)
        @($Az.Calls | Where-Object { $_.Method -cin @('PUT', 'POST', 'PATCH', 'DELETE') })
    }

    # Runs a script block with TMP, TEMP and TMPDIR naming a folder that the block has to itself, and puts the three variables back in finally, also when the block throws; a variable that was
    # not set is removed again (on .NET 9 and later, pwsh 7.5 and later, setting it to an empty text leaves an empty variable, which is not the same; .NET 8 removes it). The temp folder of
    # .NET follows these variables, so a file that the block writes to "the temp folder" lands in -Folder, and a read of -Folder sees what the block wrote and nothing that another process left
    # in the shared temp folder (on Linux that folder holds the named pipes of every .NET process, and reading an idle named pipe can block).
    function Invoke-WithPrivateTemp {
        param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][scriptblock]$ScriptBlock)
        $variable = @('TMP', 'TEMP', 'TMPDIR')
        $before = @{}
        foreach ($name in $variable) { $before[$name] = [System.Environment]::GetEnvironmentVariable($name) }
        [void](New-Item -ItemType Directory -Path $Folder -Force)
        try {
            foreach ($name in $variable) { Set-Item -LiteralPath "Env:$name" -Value $Folder }
            & $ScriptBlock
        }
        finally {
            foreach ($name in $variable) {
                if ($null -eq $before[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
                else { Set-Item -LiteralPath "Env:$name" -Value $before[$name] }
            }
        }
    }

    function Get-AllText {
        param([Parameter(Mandatory)]$Result)
        $parts = @(ConvertTo-Json -InputObject $Result -Depth 12 -Compress)
        $parts += @($script:Az.Calls | ForEach-Object { "$($_.Url) $($_.Body)" })
        $parts -join "`n"
    }
}

AfterAll {
    Remove-Item -LiteralPath Alias:\Invoke-WithRestoreRole -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzBefore)`n}")) }
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'Resolve-MarsRestoreSource: what a restore needs, and a detail that names the option and never its value' {

    BeforeEach { Initialize-Case }

    It 'resolves a complete set of options and reads nothing when the vault is named' {
        $source = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option)
        $source.Ok | Should -BeTrue
        $source.SourceVaultId | Should -BeExactly $script:VaultId
        $source.HostKind | Should -BeExactly 'azure-vm'
        $source.TargetAccountName | Should -BeExactly 'sttwin01'
        $source.Item | Should -HaveCount 2
        $source.RecoveryPointAt | Should -BeExactly 'latest'
        @($script:Az.Calls).Count | Should -Be 0
    }

    It 'finds the single vault of the source group of the context when no vault is named' {
        $source = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option -Remove 'sourceVaultId')
        $source.Ok | Should -BeTrue
        $source.SourceVaultId | Should -BeExactly $script:VaultId
        @($script:Az.Calls).Count | Should -Be 1
        $script:Az.Calls[0].Method | Should -BeExactly 'POST'
    }

    It 'says customer-config and names the option when the source group holds no vault, or several' {
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; Body = @{ data = @(); resultTruncated = 'false' } })
        $none = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option -Remove 'sourceVaultId')
        $none.Ok | Should -BeFalse
        $none.Reason | Should -BeExactly 'customer-config'
        $none.Detail | Should -Match 'sourceVaultId'
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; Body = @{ data = @(@{ id = $script:VaultId }, @{ id = "$($script:VaultId)2" }); resultTruncated = 'false' } })
        $many = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option -Remove 'sourceVaultId')
        $many.Reason | Should -BeExactly 'customer-config'
        $many.Detail | Should -Match 'sourceVaultId'
    }

    It 'refuses <Name> and names the reason <Reason>, with the option in the detail' -ForEach $script:BadOptionCase {
        $source = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option -Override @{ $Key = $Value })
        $source.Ok | Should -BeFalse
        $source.Reason | Should -BeExactly $Reason
        $source.Detail | Should -Match $Key
    }

    It 'says customer-config and names the option when no vault is named and the context holds no usable source group, and reads nothing' {
        $context = New-Ctx
        $context.SourceCellRg = 'not a group name'
        $source = Resolve-MarsRestoreSource -Context $context -Options (New-Option -Remove 'sourceVaultId')
        $source.Ok | Should -BeFalse
        $source.Reason | Should -BeExactly 'customer-config'
        $source.Detail | Should -Match 'sourceVaultId'
        @($script:Az.Calls).Count | Should -Be 0
    }

    It 'never repeats a value that it refuses' {
        $source = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option -Override @{ items = @("C:\$($script:Canary)\*") })
        $source.Ok | Should -BeFalse
        $source.Detail | Should -Not -Match 'CANARY'
    }

    It 'says target-group for a storage account of another group or another subscription' {
        $otherGroup = "/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/stother01"
        $otherSub = "/subscriptions/$($script:OtherSub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/sttwin01"
        foreach ($id in @($otherGroup, $otherSub)) {
            $source = Resolve-MarsRestoreSource -Context (New-Ctx) -Options (New-Option -Override @{ targetStorageAccountId = $id })
            $source.Reason | Should -BeExactly 'target-group'
        }
    }

    It 'takes an operator host with no call to its resource id' {
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal } }
        $source = Resolve-MarsRestoreSource -Context (New-Ctx) -Options $option
        $source.Ok | Should -BeTrue
        $source.HostKind | Should -BeExactly 'operator'
        @($script:Az.Calls).Count | Should -Be 0
    }
}

Describe 'the pre-flight: only { checks[] }, a plan defers the guest Check, and a run checks the host; a not-applicable check is a pass' {

    BeforeEach { Initialize-Case }

    It 'answers exactly one object whose checks are the core ids and then the host checks, in order, all passing' {
        $answer = @(Invoke-Provider -Preflight)
        $answer | Should -HaveCount 1
        @($answer[0].PSObject.Properties.Name) | Should -Be @('checks')
        @($answer[0].checks | ForEach-Object { $_.id }) | Should -Be @('target-group', 'key-access', 'role', 'region', 'private-endpoint', 'private-dns', 'restore-host', 'mars-registration', 'credential-unavailable', 'passphrase', 'cmk-vault')
        @($answer[0].checks | Where-Object { $_.state -cne 'pass' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'a real preflight sends one Run Command Check to the host and creates nothing' {
        $null = Invoke-Provider -Preflight
        $writes = @(Get-Write -Az $script:Az)
        $writes | Should -HaveCount 1
        $writes[0].Url | Should -Match 'virtualMachines/vm-mars-01/runCommand'
        $writes[0].Body | Should -Match '-Mode Check'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'REF' }) | Should -HaveCount 0
        $script:RoleCall | Should -HaveCount 0
    }

    It 'defers the host Check in a plan context and leaves restore-host unavailable, without sending a Run Command POST' {
        $answer = Invoke-Provider -Preflight -Context (New-Ctx -PreflightMode plan)
        $hostCheck = @($answer.checks | Where-Object { $_.id -ceq 'restore-host' })
        $hostCheck | Should -HaveCount 1
        $hostCheck[0].state | Should -BeExactly 'unavailable'
        $hostCheck[0].reason | Should -BeExactly 'restore-host'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Url -match 'virtualMachines/vm-mars-01/runCommand' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
        $script:RoleCall | Should -HaveCount 0
    }

    It 'runs the host Check in a run preflight, as the real orchestrator marks the context' {
        $null = Invoke-Provider -Preflight -Context (New-Ctx)
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Url -match 'virtualMachines/vm-mars-01/runCommand' -and $_.Body -match '-Mode Check' }) | Should -HaveCount 1
    }

    It 'reports credential-unavailable and the operator host checks as pass with the reason not-applicable' {
        $answer = Invoke-Provider -Preflight
        ($answer.checks | Where-Object { $_.id -ceq 'credential-unavailable' }).reason | Should -BeExactly 'not-applicable'
        Initialize-Case
        $operator = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal } }
        $answer = Invoke-Provider -Preflight -Option $operator
        foreach ($id in @('restore-host', 'mars-registration', 'credential-unavailable', 'passphrase')) {
            $check = $answer.checks | Where-Object { $_.id -ceq $id }
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeExactly 'not-applicable'
        }
        @($answer.checks | Where-Object { $_.state -cnotin @('pass', 'unavailable') }) | Should -HaveCount 0
        Get-Write -Az $script:Az | Should -HaveCount 0
    }

    It 'says unavailable(<Id>) when <Name>' -ForEach @(
        @{ Name = 'the host is Server Core'; Id = 'restore-host'; Route = @{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Check'; Body = (@{ value = @(@{ message = '{"mode":"Check","state":"unavailable","reason":"restore-host","windows":true,"serverCore":true,"agentPresent":true}' }) }) } }
        @{ Name = 'the MARS agent is missing'; Id = 'restore-host'; Route = @{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Check'; Body = (@{ value = @(@{ message = '{"mode":"Check","state":"unavailable","reason":"restore-host","windows":true,"serverCore":false,"agentPresent":false}' }) }) } }
        @{ Name = 'the virtual machine is not running'; Id = 'restore-host'; Route = @{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mars-01\?api-version'; Body = @{ properties = @{ storageProfile = @{ osDisk = @{ osType = 'Windows' } }; instanceView = @{ statuses = @(@{ code = 'PowerState/deallocated' }) } } } } }
        @{ Name = 'the virtual machine is Linux'; Id = 'restore-host'; Route = @{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mars-01\?api-version'; Body = @{ properties = @{ storageProfile = @{ osDisk = @{ osType = 'Linux' } }; instanceView = @{ statuses = @(@{ code = 'PowerState/running' }) } } } } }
        @{ Name = 'the virtual machine cannot be read'; Id = 'restore-host'; Route = @{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mars-01\?api-version'; Status = 500; Code = 'InternalServerError' } }
        @{ Name = 'the registered machines of the vault cannot be read'; Id = 'mars-registration'; Route = @{ Method = 'GET'; PathPattern = '/backupProtectionContainers'; Status = 500; Code = 'InternalServerError' } }
        @{ Name = 'the vault cannot be read'; Id = 'cmk-vault'; Route = @{ Method = 'GET'; PathPattern = 'vaults/rsv-source\?api-version'; Status = 500; Code = 'InternalServerError' } }
        @{ Name = 'the host is not a registered machine of the vault'; Id = 'mars-registration'; Route = @{ Method = 'GET'; PathPattern = '/backupProtectionContainers'; Body = @{ value = @(@{ properties = @{ friendlyName = 'another-machine.contoso.com' } }) } } }
        @{ Name = 'the vault uses a customer-managed key'; Id = 'cmk-vault'; Route = @{ Method = 'GET'; PathPattern = 'vaults/rsv-source\?api-version'; Body = @{ location = 'westus'; properties = @{ publicNetworkAccess = 'Enabled'; privateEndpointConnections = @(); encryption = @{ keyVaultProperties = @{ keyUri = 'https://kv-x.vault.azure.net/keys/k' } } } } } }
        @{ Name = 'the passphrase secret is disabled'; Id = 'passphrase'; Route = @{ Method = 'GET'; PathPattern = 'secrets/mars-passphrase/versions'; Body = @{ value = @(@{ id = 'v1'; attributes = @{ enabled = $false } }) } } }
        @{ Name = 'the passphrase secret has expired'; Id = 'passphrase'; Route = @{ Method = 'GET'; PathPattern = 'secrets/mars-passphrase/versions'; Body = @{ value = @(@{ id = 'v1'; attributes = @{ enabled = $true; exp = 1000 } }) } } }
        @{ Name = 'the passphrase secret cannot be read'; Id = 'passphrase'; Route = @{ Method = 'GET'; PathPattern = 'secrets/mars-passphrase/versions'; Status = 403; Code = 'Forbidden' } }
    ) {
        Initialize-Case -Override @($Route)
        $answer = Invoke-Provider -Preflight
        ($answer.checks | Where-Object { $_.id -ceq $Id }).state | Should -BeExactly 'unavailable'
        ($answer.checks | Where-Object { $_.id -ceq $Id }).reason | Should -Not -BeNullOrEmpty
    }

    It 'says unavailable(target-group) with the reason check-error when the shared core checks cannot be run, and goes on with the host checks' {
        Mock Test-RestorePreflight -ModuleName MarsRestore { throw 'the core checks exploded' }
        $answer = Invoke-Provider -Preflight
        $core = @($answer.checks | Where-Object { $_.id -ceq 'target-group' })
        $core | Should -HaveCount 1
        $core[0].state | Should -BeExactly 'unavailable'
        $core[0].reason | Should -BeExactly 'check-error'
        @($answer.checks | Where-Object { $_.id -ceq 'restore-host' }) | Should -HaveCount 1
        (Get-AllText -Result $answer) | Should -Not -Match 'exploded'
    }

    It 'says unavailable(credential-unavailable) for an alternate machine that has no usable credential, and pass when the host finds a file' {
        $option = New-Option -Override @{ sourceMachine = 'old-fileserver' }
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $script:ItemId; properties = @{ friendlyName = 'old-fileserver.contoso.com' } }) } })
        $answer = Invoke-Provider -Preflight -Option $option
        $check = $answer.checks | Where-Object { $_.id -ceq 'credential-unavailable' }
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'credential-unavailable'
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Check'; Body = (New-RunCommandAnswer -Json (New-HostJson -Mode Check -Override @{ credentialSource = 'file' })) })
        $answer = Invoke-Provider -Preflight -Option $option
        ($answer.checks | Where-Object { $_.id -ceq 'credential-unavailable' }).state | Should -BeExactly 'pass'
    }

    It 'passes a path of the owner-placed credential file to the Check run and never its content' {
        $file = Join-Path $TestDrive 'vault-one.vaultcredentials'
        [System.IO.File]::WriteAllText($file, "<RSAKeyVaultCredentials>$($script:Canary)</RSAKeyVaultCredentials>")
        $option = New-Option -Override @{ sourceMachine = 'old-fileserver'; vaultCredentialPath = $file }
        $null = Invoke-Provider -Preflight -Option $option
        $post = @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Url -match 'runCommand' })
        $post | Should -HaveCount 1
        $post[0].Body | Should -Match ([regex]::Escape('vault-one.vaultcredentials'))
        $post[0].Body | Should -Not -Match 'CANARY'
    }

    It 'says unavailable(customer-config) with one check when an option is missing, and creates nothing' {
        $answer = Invoke-Provider -Preflight -Option (New-Option -Remove 'items')
        $answer.checks | Should -HaveCount 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        Get-Write -Az $script:Az | Should -HaveCount 0
    }

    It 'says unavailable(restore-host) for an option of a host that is missing, and unavailable(target-group) for an account outside the twin group' {
        (Invoke-Provider -Preflight -Option (New-Option -Remove 'restoreHost')).checks[0].id | Should -BeExactly 'restore-host'
        $outside = New-Option -Override @{ targetStorageAccountId = "/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/stother01" }
        (Invoke-Provider -Preflight -Option $outside).checks[0].id | Should -BeExactly 'target-group'
    }

    It 'fails closed for a <Name> SourceVaultId without reading Azure' -ForEach @(
        @{ Name = 'malformed'; Value = '/subscriptions/x/resourceGroups/y'; Reason = 'customer-config' }
        @{ Name = 'mismatched'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-other/providers/Microsoft.RecoveryServices/vaults/rsv-source'; Reason = 'engine-error' }
    ) {
        Initialize-Case
        $answer = @(Invoke-Provider -Preflight -Option (New-Option -Override @{ sourceVaultId = $Value }))
        $answer | Should -HaveCount 1
        $answer[0].checks[0].id | Should -BeExactly $Reason
        $answer[0].checks[0].state | Should -BeExactly 'unavailable'
        @($script:Az.Calls) | Should -HaveCount 0
    }
}

Describe 'Get-MarsRecoveryPoint: latest, or the newest point not after the requested time' {

    BeforeEach { Initialize-Case }

    It 'chooses the newest point for latest, as { id, createdAt, tier vault, consistency unknown, source }' {
        $answer = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01'
        $answer.Ok | Should -BeTrue
        $answer.RecoveryPoint.createdAt | Should -BeExactly '2026-11-08T01:00:00Z'
        $answer.RecoveryPoint.id | Should -Match '20261108$'
        $answer.RecoveryPoint.tier | Should -BeExactly 'vault'
        $answer.RecoveryPoint.consistency | Should -BeExactly 'unknown'
        $answer.RecoveryPoint.source | Should -BeExactly 'azure-backup'
        Get-Write -Az $script:Az | Should -HaveCount 0
    }

    It 'chooses the newest point that is not after the requested time' {
        $answer = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01' -At '2026-11-07T12:00:00Z'
        $answer.RecoveryPoint.createdAt | Should -BeExactly '2026-11-07T01:00:00Z'
        $exact = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01' -At '2026-11-06T01:00:00Z'
        $exact.RecoveryPoint.createdAt | Should -BeExactly '2026-11-06T01:00:00Z'
    }

    It 'says retention and names the earliest point when no point is that old' {
        $answer = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01' -At '2026-10-01T00:00:00Z'
        $answer.Ok | Should -BeFalse
        $answer.Reason | Should -BeExactly 'retention'
        $answer.Detail | Should -Match '2026-11-06T01:00:00Z'
    }

    It 'says retention when the item holds no point, and customer-config when no single item matches the machine' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/recoveryPoints'; Body = @{ value = @() } })
        (Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01').Reason | Should -BeExactly 'retention'
        Initialize-Case
        $unknown = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'no-such-machine'
        $unknown.Reason | Should -BeExactly 'customer-config'
        $unknown.Detail | Should -Match 'sourceMachine'
    }

    It 'says customer-config for a requested time that is not a time' {
        (Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01' -At 'yesterday').Reason | Should -BeExactly 'customer-config'
    }

    It 'says customer-config when two protected items match the machine, and when the name of the item only starts with the machine name' {
        $second = "$($script:VaultId)/backupFabrics/Azure/protectionContainers/mab-vm-mars-01/protectedItems/files-02"
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $script:ItemId; properties = @{ friendlyName = 'vm-mars-01.contoso.com' } }, @{ id = $second; properties = @{ friendlyName = 'vm-mars-01' } }) } })
        $ambiguous = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01'
        $ambiguous.Ok | Should -BeFalse
        $ambiguous.Reason | Should -BeExactly 'customer-config'
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $script:ItemId; properties = @{ friendlyName = 'vm-mars-010.contoso.com' } }) } })
        $longer = Get-MarsRecoveryPoint -Context (New-Ctx) -SourceVaultId $script:VaultId -SourceMachine 'vm-mars-01'
        $longer.Ok | Should -BeFalse
        $longer.Reason | Should -BeExactly 'customer-config'
    }
}

Describe 'the host transport: one Run Command call with a command line that holds paths, names and a secret URI and no secret' {

    BeforeEach { Initialize-Case }

    It 'posts the one-line script with the validated arguments and nothing that a secret could be' {
        $file = Join-Path $TestDrive 'vault-two.vaultcredentials'
        [System.IO.File]::WriteAllText($file, "<RSAKeyVaultCredentials>$($script:Canary)</RSAKeyVaultCredentials>")
        $argument = @{ RunId = $script:Run; RecoveryPointTime = '2026-11-08T01:00:00Z'; StorageAccountName = 'sttwin01'; ContainerName = $script:ContainerName; SecretUri = $script:SecretUri; VaultFilePath = $file; Item = @('C:\Data\Projects', "D:\It's"); UseManagedIdentity = $true }
        $result = Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument $argument
        $result.state | Should -BeExactly 'completed'
        $post = @($script:Az.Calls | Where-Object { $_.Method -ceq 'POST' })
        $post | Should -HaveCount 1
        $body = $post[0].Body | ConvertFrom-Json
        $body.commandId | Should -BeExactly 'RunPowerShellScript'
        @($body.script) | Should -HaveCount 1
        $line = [string]$body.script[0]
        $line | Should -Match '-Mode Restore'
        $line | Should -Match ([regex]::Escape($script:Run))
        $line | Should -Match ([regex]::Escape($script:SecretUri))
        $line | Should -Match "'D:\\It''s'"
        $line | Should -Match '-UseManagedIdentity'
        $line | Should -Match ([regex]::Escape('vault-two.vaultcredentials'))
        $post[0].Body | Should -Not -Match 'CANARY'
        $post[0].Url | Should -Match 'api-version=2026-04-01'
    }

    It 'sends nothing for an operator host' {
        $result = Invoke-ConnectHostScript -Context (New-Ctx) -HostKind operator -HostResourceId 'ops-workstation-7' -Mode Restore -Argument @{ RunId = $script:Run }
        $result | Should -BeNullOrEmpty
        @($script:Az.Calls).Count | Should -Be 0
    }

    It 'refuses a host that lies in a protected group before it sends anything' {
        $protected = @("/subscriptions/$($script:Sub)/resourceGroups/$($script:ProtectedGroup)")
        { Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:ProtectedHostId -Mode Check -Argument @{ RunId = $script:Run } -ProtectedId $protected } |
            Should -Throw -ErrorId 'ProtectedResourceWriteError'
        @($script:Az.Calls).Count | Should -Be 0
    }

    It 'refuses a run id that is not the shape of a drill run id' {
        { Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument @{ RunId = "dr-20261110-0a1b2c3d`n'; calc" } } | Should -Throw -ErrorId 'ConnectConfigError'
        @($script:Az.Calls).Count | Should -Be 0
    }

    It 'refuses an argument that holds <Name> and sends nothing' -ForEach @(
        @{ Name = 'a line feed'; Key = 'SourceMachine'; Value = "vm-1`ncalc" }
        @{ Name = 'a carriage return'; Key = 'ContainerName'; Value = "restore`rx" }
        @{ Name = 'a null character'; Key = 'StorageAccountName'; Value = ('sttwin01' + [char]0 + 'x') }
    ) {
        $argument = @{ RunId = $script:Run }
        $argument[$Key] = $Value
        { Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument $argument } | Should -Throw -ErrorId 'ConnectConfigError'
        @($script:Az.Calls).Count | Should -Be 0
    }

    It 'reads the last JSON object of the output and keeps only the members that it knows' {
        $stale = '{"mode":"Restore","state":"failed","reason":"restore-failed","fileCount":1}'
        $answer = @{ value = @(@{ message = ($stale + "`n" + (New-HostJson -Override @{ extra = $script:Canary })) }) }
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; Body = $answer })
        $result = Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument @{ RunId = $script:Run }
        @($result.PSObject.Properties.Name) | Should -Not -Contain 'extra'
        (ConvertTo-Json -InputObject $result -Compress) | Should -Not -Match 'CANARY'
        $result.state | Should -BeExactly 'completed'
        $result.fileCount | Should -Be 12
        $result.stagingRemoved | Should -BeTrue
    }

    It 'accepts a result line of exactly the size limit and refuses one that is a character longer' {
        $limit = 8192
        $base = (New-HostJson -Override @{ pad = '' }).Length
        $exact = New-HostJson -Override @{ pad = (' ' * ($limit - $base)) }
        $over = New-HostJson -Override @{ pad = (' ' * ($limit + 1 - $base)) }
        $exact.Length | Should -Be $limit
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; Body = @{ value = @(@{ message = $exact }) } })
        (Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument @{ RunId = $script:Run }).state | Should -BeExactly 'completed'
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; Body = @{ value = @(@{ message = $over }) } })
        { Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument @{ RunId = $script:Run } } | Should -Throw -ErrorId 'MarsHostResultInvalid'
    }

    It 'raises MarsHostResultInvalid for an answer with no object, a result that is not clean and a state that it does not know' -ForEach @(
        @{ Message = 'no JSON here'; Dirty = $false }
        @{ Message = '{this line starts like an object and is not JSON'; Dirty = $false }
        @{ Message = '{"mode":"Restore","state":"completed","reason":"x","stagingPath":"C:\\a","note":"token"}'; Dirty = $true }
        @{ Message = '{"mode":"Restore","state":"exploded","reason":""}'; Dirty = $false }
        @{ Message = '{"mode":"Restore","state":"failed","reason":"Not A Token"}'; Dirty = $false }
    ) {
        $text = $(if ($Dirty) { $Message -replace 'token', $script:CanaryJwt } else { $Message })
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; Body = @{ value = @(@{ message = $text }) } })
        { Invoke-ConnectHostScript -Context (New-Ctx) -HostKind azure-vm -HostResourceId $script:HostId -Mode Restore -Argument @{ RunId = $script:Run } } | Should -Throw -ErrorId 'MarsHostResultInvalid'
    }
}

Describe 'ConvertTo-MarsHostCommandLine: the line is one command whatever a value holds, and each value comes back unchanged (the line is only parsed, never run)' {

    It '<Target> holding <Case> stays inside its quotes: one command, no parse error, the same value' -ForEach $script:QuoteRow {
        $argument = @{ RunId = $script:Run }
        if ($Target -ceq 'Item') { $argument['Item'] = [string[]]@($Hostile) } else { $argument[$Target] = $Hostile }
        $parsed = Get-ParsedHostLine -Line (ConvertTo-MarsHostCommandLine -Mode Restore -Argument $argument)
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1 -Because 'a value that leaves its quotes starts a second command'
        $given = @($parsed.Named[$Target])
        $given | Should -HaveCount 1
        $given[0] | Should -BeExactly $Hostile
    }

    It 'quotes every item of a list on its own, whatever each holds' {
        $items = @('C:\Data\Projects', ('C:\Data\' + $script:HostileAll), ("D:\It's " + [char]0x2019 + 'n'))
        $parsed = Get-ParsedHostLine -Line (ConvertTo-MarsHostCommandLine -Mode Restore -Argument @{ RunId = $script:Run; Item = [string[]]$items })
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        $given = @($parsed.Named['Item'])
        $given | Should -HaveCount 3
        for ($index = 0; $index -lt 3; $index++) { $given[$index] | Should -BeExactly $items[$index] }
    }

    It 'quotes the run id and the other named values in the same way: the value comes back unchanged' {
        $argument = @{ RunId = $script:Run; RecoveryPointTime = $script:HostileAll; StorageAccountName = $script:HostileAll; ContainerName = $script:HostileAll; SecretUri = $script:HostileAll }
        $parsed = Get-ParsedHostLine -Line (ConvertTo-MarsHostCommandLine -Mode Restore -Argument $argument)
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        foreach ($name in @('RecoveryPointTime', 'StorageAccountName', 'ContainerName', 'SecretUri')) { @($parsed.Named[$name])[0] | Should -BeExactly $script:HostileAll }
        @($parsed.Named['RunId'])[0] | Should -BeExactly $script:Run
    }

    It 'builds exactly the same line as before for values that hold no single-quote mark' {
        $argument = @{
            RunId = $script:Run; RecoveryPointTime = '2026-11-08T01:00:00Z'; SourceMachine = 'vm-1'; StorageAccountName = 'sttwin01'; ContainerName = "restore-$($script:Run)"
            SecretUri = $script:SecretUri; VaultFilePath = 'C:\Vault\v.vaultcredentials'; Item = [string[]]@('C:\Data\Projects', 'D:\Archive'); UseManagedIdentity = $true
        }
        $expected = "& 'C:\ProgramData\ForgeConnect\MarsHostRestore.ps1' -Mode Restore -RunId '$($script:Run)' -RecoveryPointTime '2026-11-08T01:00:00Z' -SourceMachine 'vm-1' -StorageAccountName 'sttwin01' " +
        "-ContainerName 'restore-$($script:Run)' -SecretUri '$($script:SecretUri)' -VaultFilePath 'C:\Vault\v.vaultcredentials' -Item 'C:\Data\Projects','D:\Archive' -UseManagedIdentity"
        ConvertTo-MarsHostCommandLine -Mode Restore -Argument $argument | Should -BeExactly $expected
        ConvertTo-MarsHostCommandLine -Mode Check -Argument @{ RunId = $script:Run } | Should -BeExactly "& 'C:\ProgramData\ForgeConnect\MarsHostRestore.ps1' -Mode Check -RunId '$($script:Run)'"
    }

    It 'still refuses <Name> in <Target> and builds nothing' -ForEach @(
        @{ Name = 'a line feed'; Target = 'SourceMachine'; Bad = "vm-1`ncalc" }
        @{ Name = 'a carriage return'; Target = 'SourceMachine'; Bad = "vm-1`rcalc" }
        @{ Name = 'a null character'; Target = 'SourceMachine'; Bad = ('vm-1' + [char]0 + 'calc') }
        @{ Name = 'a line feed'; Target = 'VaultFilePath'; Bad = "C:\Vault\v`ncalc" }
        @{ Name = 'a carriage return'; Target = 'VaultFilePath'; Bad = "C:\Vault\v`rcalc" }
        @{ Name = 'a null character'; Target = 'VaultFilePath'; Bad = ('C:\Vault\v' + [char]0 + 'calc') }
    ) {
        $argument = @{ RunId = $script:Run }
        $argument[$Target] = $Bad
        { ConvertTo-MarsHostCommandLine -Mode Restore -Argument $argument } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'refuses an item that holds <Name>, whatever the other items are, and builds nothing' -ForEach $script:ItemBreakRow {
        $inList = @{ RunId = $script:Run; Item = [string[]]@('C:\Data\Projects', $Bad, 'D:\Archive') }
        { ConvertTo-MarsHostCommandLine -Mode Restore -Argument $inList } | Should -Throw -ErrorId 'ConnectConfigError'
        $alone = @{ RunId = $script:Run; Item = [string[]]@($Bad) }
        { ConvertTo-MarsHostCommandLine -Mode Restore -Argument $alone } | Should -Throw -ErrorId 'ConnectConfigError'
    }

    It 'still takes an item that holds a tab, blanks, a non-ASCII letter or a semicolon: only CR, LF and NUL are refused, and every item comes back unchanged' {
        $items = @("C:\Data\a`tb", 'C:\Data\two words', ('D:\caf' + [char]0x00E9 + '\x'), 'C:\Data\a;b')
        $parsed = Get-ParsedHostLine -Line (ConvertTo-MarsHostCommandLine -Mode Restore -Argument @{ RunId = $script:Run; Item = [string[]]$items })
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        $given = @($parsed.Named['Item'])
        $given | Should -HaveCount 4
        for ($index = 0; $index -lt 4; $index++) { $given[$index] | Should -BeExactly $items[$index] }
    }

    It 'is one command in Windows PowerShell 5.1 too, the shell of the Run Command action (a child process that only parses)' {
        if ([string]::IsNullOrEmpty($script:WindowsPowerShell)) { Set-ItResult -Skipped -Because 'no powershell.exe (Windows PowerShell 5.1) on this machine'; return }
        $marks = @(0x27, 0x2018, 0x2019, 0x201A, 0x201B) | ForEach-Object { [string][char]$_ }
        $rows = [System.Collections.Generic.List[object]]::new()
        foreach ($target in @('SourceMachine', 'VaultFilePath', 'Item')) {
            foreach ($mark in $marks) {
                $value = 'x' + $mark + '; Write-Output INJECTED; #'
                $argument = @{ RunId = $script:Run }
                if ($target -ceq 'Item') { $argument['Item'] = [string[]]@($value) } else { $argument[$target] = $value }
                $rows.Add([pscustomobject]@{ Case = ('{0} U+{1:X4}' -f $target, [int][char]$mark); Line = (ConvertTo-MarsHostCommandLine -Mode Restore -Argument $argument) })
            }
        }
        $linesPath = Join-Path $TestDrive 'host-lines.json'
        $childPath = Join-Path $TestDrive 'parse-host-lines.ps1'
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllText($linesPath, (ConvertTo-Json -InputObject @($rows) -Compress), $utf8)
        [System.IO.File]::WriteAllText($childPath, @'
param([string]$LinesPath)
# Windows PowerShell 5.1 hands a JSON list over as ONE object, so the list is looped over as it is and never wrapped in @().
$rows = [System.IO.File]::ReadAllText($LinesPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$answer = @()
foreach ($row in $rows) {
    $errors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseInput([string]$row.Line, [ref]$null, [ref]$errors)
    $commands = @($tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
    $answer += [pscustomobject]@{ Case = [string]$row.Case; Errors = @($errors).Count; Commands = $commands.Count }
}
ConvertTo-Json -InputObject @($answer) -Compress
'@, $utf8)
        $output = @(& $script:WindowsPowerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $childPath -LinesPath $linesPath 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Be 0 -Because ($output -join ' ')
        $answer = @(($output | Where-Object { $_.StartsWith('[') } | Select-Object -Last 1) | ConvertFrom-Json)
        $answer | Should -HaveCount $rows.Count
        foreach ($row in $answer) {
            $row.Errors | Should -Be 0 -Because $row.Case
            $row.Commands | Should -Be 1 -Because $row.Case
        }
    }
}

Describe 'the host command line of each option and of the pre-flight: one command, whatever the option holds (parsed, never run)' {

    BeforeEach { Initialize-Case }

    It 'sends options.vaultCredentialPath of a restore as one quoted value' {
        $path = 'C:\Vault\' + $script:HostileAll + '.vaultcredentials'
        $result = Invoke-Provider -Option (New-Option -Override @{ vaultCredentialPath = $path })
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because 'the restore completes, so the line was sent'
        $parsed = Get-ParsedHostLine -Line (Get-SentHostLine -Az $script:Az -Mode Restore)
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        $given = @($parsed.Named['VaultFilePath'])
        $given | Should -HaveCount 1
        $given[0] | Should -BeExactly $path
    }

    It 'sends options.items of a restore as one quoted value each' {
        $items = @('C:\Data\Projects', ('C:\Data\' + $script:HostileAll))
        $result = Invoke-Provider -Option (New-Option -Override @{ items = $items })
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because 'the restore completes, so the line was sent'
        $parsed = Get-ParsedHostLine -Line (Get-SentHostLine -Az $script:Az -Mode Restore)
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        $given = @($parsed.Named['Item'])
        $given | Should -HaveCount 2
        $given[0] | Should -BeExactly $items[0]
        $given[1] | Should -BeExactly $items[1]
    }

    It 'sends options.sourceMachine of a restore as one quoted value' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $script:ItemId; properties = @{ friendlyName = $script:HostileAll } }) } })
        $result = Invoke-Provider -Option (New-Option -Override @{ sourceMachine = $script:HostileAll })
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because 'the restore completes, so the line was sent'
        $parsed = Get-ParsedHostLine -Line (Get-SentHostLine -Az $script:Az -Mode Restore)
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        $given = @($parsed.Named['SourceMachine'])
        $given | Should -HaveCount 1
        $given[0] | Should -BeExactly $script:HostileAll
    }

    It 'sends options.vaultCredentialPath of the pre-flight as one quoted value: the read-only Check call is one command' {
        $path = 'C:\Vault\' + $script:HostileAll + '.vaultcredentials'
        $answer = Invoke-Provider -Preflight -Option (New-Option -Override @{ vaultCredentialPath = $path })
        ($answer.checks | Where-Object { $_.id -ceq 'restore-host' }).state | Should -BeExactly 'pass'
        $parsed = Get-ParsedHostLine -Line (Get-SentHostLine -Az $script:Az -Mode Check)
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        $given = @($parsed.Named['VaultFilePath'])
        $given | Should -HaveCount 1
        $given[0] | Should -BeExactly $path
    }

    It 'shows the operator one command, whatever the source machine and the items hold: the finding operator-step-required carries the line' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/backupProtectedItems'; Body = @{ value = @(@{ id = $script:ItemId; properties = @{ friendlyName = $script:HostileAll } }) } })
        $items = @('C:\Data\Projects', ('C:\Data\' + $script:HostileAll))
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; sourceMachine = $script:HostileAll; items = $items } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Option $option
        $step = @($result.findings | Where-Object { $_.id -ceq 'operator-step-required' })
        $step | Should -HaveCount 1
        $found = [regex]::Match([string]$step[0].remediation, '\ARun on the restore host: (?<line>.+?)  If you stop before it finishes')
        $found.Success | Should -BeTrue
        $parsed = Get-ParsedHostLine -Line $found.Groups['line'].Value
        $parsed.ErrorCount | Should -Be 0
        $parsed.CommandCount | Should -Be 1
        @($parsed.Named['SourceMachine'])[0] | Should -BeExactly $script:HostileAll
        $given = @($parsed.Named['Item'])
        $given | Should -HaveCount 2
        $given[1] | Should -BeExactly $items[1]
    }

    It 'refuses a vault credential path that holds a line break, in a restore and in the pre-flight, and sends no Run Command call' {
        $path = "C:\Vault\v`ncalc.vaultcredentials"
        $restore = Invoke-Provider -Option (New-Option -Override @{ vaultCredentialPath = $path })
        $restore.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        Initialize-Case
        $answer = Invoke-Provider -Preflight -Option (New-Option -Override @{ vaultCredentialPath = $path })
        ($answer.checks | Where-Object { $_.id -ceq 'restore-host' }).state | Should -BeExactly 'unavailable'
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
    }

    It 'refuses an item that holds a line break, in a restore and for an operator: no Run Command call is sent, no finding shows the line, nothing is restored and the container is cleaned' {
        $items = @('C:\Data\Projects', "C:\Data\x`ny")
        $restore = Invoke-Provider -Option (New-Option -Override @{ items = $items })
        $restore.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        $restore.restoredRefs | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 1
        Initialize-Case
        $operator = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; items = $items } -Remove @('passphraseSecretUri')
        $shown = Invoke-Provider -Option $operator
        $shown.failure.reason | Should -BeExactly 'engine-error'
        @($shown.findings | Where-Object { $_.id -ceq 'operator-step-required' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 1
    }
}

Describe 'the typed errors of the host transport and of the host result file' {

    BeforeEach { Initialize-Case }

    It 'raises MarsHostResultInvalid for a result file that holds no object: <Case>' -ForEach @(
        @{ Case = 'a list'; Text = '[1, 2]'; Name = 'list.json' }
        @{ Case = 'a text'; Text = '"a text"'; Name = 'text.json' }
    ) {
        $file = Join-Path $TestDrive $Name
        [System.IO.File]::WriteAllText($file, $Text)
        { Read-MarsHostResultFile -Path $file } | Should -Throw -ErrorId 'MarsHostResultInvalid'
    }

    It 'raises ConnectConfigError for a restore host that is not the resource id of a virtual machine, before anything is sent' {
        { Get-MarsHostVm -Context (New-Ctx) -HostResourceId 'ops-workstation-7' } | Should -Throw -ErrorId 'ConnectConfigError'
        @($script:Az.Calls).Count | Should -Be 0
    }
}

Describe 'mars-restore: a restore that completes on an azure-vm host' {

    BeforeEach { Initialize-Case }

    It 'creates the container with the shared metadata after the ref, in the twin group, and returns one restored ref' {
        $context = New-Ctx
        $result = Invoke-Provider -Context $context
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $calls = @($script:Az.Calls)
        $put = @($calls | Where-Object { $_.Method -ceq 'PUT' })
        $put | Should -HaveCount 1
        $put[0].Url | Should -Match "^$([regex]::Escape($script:ContainerId))\?api-version=2026-04-01"
        $refIndex = [array]::FindIndex($calls, [Predicate[object]] { param($c) $c.Method -ceq 'REF' })
        $putIndex = [array]::FindIndex($calls, [Predicate[object]] { param($c) $c.Method -ceq 'PUT' })
        $refIndex | Should -BeGreaterOrEqual 0
        $refIndex | Should -BeLessThan $putIndex
        $body = $put[0].Body | ConvertFrom-Json -AsHashtable
        $body.Keys | Should -Not -Contain 'tags'
        $body.properties.publicAccess | Should -BeExactly 'None'
        (@($body.properties.Keys | Sort-Object) -join ',') | Should -BeExactly 'metadata,publicAccess'
        $body.properties.metadata.Count | Should -Be $script:Mapped.Count
        foreach ($key in $script:Mapped.Keys) {
            $actual = $body.properties.metadata[$key]
            if ($actual -is [datetime]) { $actual = $actual.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
            $actual | Should -BeExactly $script:Mapped[$key]
            { Assert-ContainerMetadataName -Name $key } | Should -Not -Throw
        }
        $script:TagCall | Should -HaveCount 1
        $script:TagCall[0].RunId | Should -BeExactly $script:Run
        $script:TagCall[0].TtlMinutes | Should -Be 120
        $script:TagCall[0].HasNow | Should -BeFalse
        $restoreCall = @($calls | Where-Object { $_.Method -ceq 'POST' -and $_.Url -match 'runCommand' -and $_.Body -match '-Mode Restore' })
        $restoreCall | Should -HaveCount 1
        $restoreCall[0].Body | Should -Match '-UseManagedIdentity'
        $result.restoredRefs | Should -HaveCount 1
        $result.restoredRefs[0].kind | Should -BeExactly 'blob-container'
        $result.restoredRefs[0].shape | Should -BeExactly 'files'
        $result.restoredRefs[0].resourceId | Should -BeExactly $script:AccountId
        $result.restoredRefs[0].container | Should -BeExactly $script:ContainerName
        $result.restoredRefs[0].restorePointId | Should -Match '20261108$'
        $result.restoredRefs[0].sourceVaultId | Should -BeExactly $script:VaultId
    }

    It 'writes nothing to the source group: failure target-group, no write, no ref and no cleanup' {
        $account = "/subscriptions/$($script:Sub)/resourceGroups/$($script:SourceRg)/providers/Microsoft.Storage/storageAccounts/sttwin01"
        $result = Invoke-Provider -Option (New-Option -Override @{ targetStorageAccountId = $account })
        $result.failure.reason | Should -BeExactly 'target-group'
        Get-Write -Az $script:Az | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'REF' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'keeps the container ref in cleanupRefs, calls no cleanup, and has a result that validates against the restore-provider schema' {
        $result = Invoke-Provider
        $result.cleanupRefs | Should -HaveCount 1
        $result.cleanupRefs[0].kind | Should -BeExactly 'connect-staging-container'
        $result.cleanupRefs[0].resourceId | Should -BeExactly $script:ContainerId
        $result.cleanupRefs[0].createdByRunId | Should -BeExactly $script:Run
        $script:CleanupCall | Should -HaveCount 0
        { ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false } | Should -Not -Throw
    }

    It 'lets the conversion derive every canonical measurement once, with the registry unit and the right source' {
        $result = Invoke-Provider
        $result.measurements | Should -HaveCount 0
        $stage = ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false
        $byName = @{}
        foreach ($m in @($stage.measurements)) { $byName[$m.name] = @(@($byName[$m.name]) | Where-Object { $null -ne $_ }) + @($m) }
        foreach ($name in @('restore.requested', 'restore.job.started', 'restore.job.completed', 'restore.data.ready', 'restore.job.duration', 'restore.recoverypoint.created', 'restore.recoverypoint.age')) {
            @($byName[$name]) | Should -HaveCount 1
            { Get-CanonicalMeasurementName -Name $name } | Should -Not -Throw
        }
        $byName['restore.job.started'][0].source | Should -BeExactly 'platform'
        $byName['restore.data.ready'][0].source | Should -BeExactly 'forge-timer'
        $byName['restore.job.duration'][0].value | Should -Be 300
        $byName['restore.recoverypoint.created'][0].value | Should -Match '^2026-11-08T01:00:00'
    }

    It 'holds the two roles for the host, the container role inside the secret role, with a probe, and the call set is vault GET only' {
        $null = Invoke-Provider
        $script:RoleCall | Should -HaveCount 2
        $script:RoleCall[0].Scope | Should -BeExactly $script:ContainerId
        $script:RoleCall[0].PrincipalId | Should -BeExactly $script:Principal
        $script:RoleCall[0].RoleDefinition | Should -Match 'roleDefinitions/aaaaaaaa-0000-0000-0000-000000000001$'
        $script:RoleCall[1].Scope | Should -BeExactly "$($script:KeyVaultId)/secrets/mars-passphrase"
        $script:RoleCall[1].RoleDefinition | Should -Match 'roleDefinitions/aaaaaaaa-0000-0000-0000-000000000002$'
        @($script:RoleCall | Where-Object { -not $_.HasProbe }) | Should -HaveCount 0
        # A data role names no control-plane action, so the probe cannot ask the control plane: it answers true and the host run is the test of the role.
        foreach ($call in $script:RoleCall) { (& $call.Probe) | Should -BeTrue }
        $writes = @(Get-Write -Az $script:Az)
        foreach ($w in $writes) {
            if ($w.Method -ceq 'PUT') { $w.Url | Should -Match 'storageAccounts/sttwin01/blobServices/default/containers/' }
            elseif ($w.Method -ceq 'POST') { $w.Url | Should -Match '(virtualMachines/vm-mars-01/runCommand|Microsoft\.ResourceGraph/resources)' }
            else { throw "unexpected write $($w.Method)" }
        }
        @($script:Az.Calls | Where-Object { $_.Url -match '/backupProtectedItems|/recoveryPoints|vaults/rsv-source' -and $_.Method -cne 'GET' }) | Should -HaveCount 0
    }

    It 'never reads the secret itself, only the versions listing (the pre-flight) and nothing at all (the run)' {
        $null = Invoke-Provider -Preflight
        $secretCalls = @($script:Az.Calls | Where-Object { $_.Url -match 'vault\.azure\.net' })
        $secretCalls | Should -Not -BeNullOrEmpty
        foreach ($call in $secretCalls) { $call.Url | Should -Match '/versions\?' }
        Initialize-Case
        $null = Invoke-Provider
        @($script:Az.Calls | Where-Object { $_.Url -match 'vault\.azure\.net' }) | Should -HaveCount 0
    }

    It 'reads the host virtual machine and secret versions with the documented API versions' {
        $null = Invoke-Provider -Preflight
        $vmRead = @($script:Az.Calls | Where-Object { $_.Method -ceq 'GET' -and $_.Url -match 'virtualMachines/vm-mars-01\?' })
        $vmRead | Should -Not -BeNullOrEmpty
        foreach ($call in $vmRead) { $call.Url | Should -Match 'virtualMachines/vm-mars-01\?api-version=2026-04-01' }
        $versionRead = @($script:Az.Calls | Where-Object { $_.Url -match 'vault\.azure\.net/secrets/mars-passphrase/versions' })
        $versionRead | Should -Not -BeNullOrEmpty
        foreach ($call in $versionRead) { $call.Url | Should -Match '/versions\?api-version=2025-07-01' }
    }

    It 'reports the host staging folder as an info finding with the parts, and no cleanupRefs entry names a host' {
        $result = Invoke-Provider
        $finding = @($result.findings | Where-Object { $_.id -ceq 'host-staging' })
        $finding | Should -HaveCount 1
        $finding[0].severity | Should -BeExactly 'info'
        $finding[0].category | Should -BeExactly 'recovery'
        $finding[0].resourceRef | Should -BeExactly $script:HostId
        $finding[0].title | Should -Match ([regex]::Escape($script:StagingPath))
        $finding[0].title | Should -Match ([regex]::Escape($script:Run))
        $finding[0].remediation | Should -Match 'already removed'
        @($result.findings | Where-Object { $_.id -ceq 'staging-not-removed' }) | Should -HaveCount 0
        $refText = ConvertTo-Json -InputObject $result.cleanupRefs -Depth 5 -Compress
        $refText | Should -Not -Match 'ProgramData'
        $refText | Should -Not -Match '#forge-staging'
        $refText | Should -Not -Match 'virtualMachines'
        (Test-ConnectSecretFree -InputObject $result).clean | Should -BeTrue
    }

    It 'adds the high finding staging-not-removed when the host did not confirm the removal or something remains' -ForEach @(
        @{ Name = 'false'; Override = @{ stagingRemoved = $false; stagingRemaining = 3 }; Text = '3 entries' }
        @{ Name = 'a folder that is gone but a remainder of 2'; Override = @{ stagingRemoved = $true; stagingRemaining = 2 }; Text = '2 entries' }
        @{ Name = 'a result with no removal member'; Override = @{ stagingRemoved = 'missing'; stagingRemaining = 'missing' }; Text = 'did not confirm' }
    ) {
        $answer = @{}
        foreach ($name in $Override.Keys) { $answer[$name] = $(if ($Override[$name] -ceq 'missing') { $null } else { $Override[$name] }) }
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Body = (New-RunCommandAnswer -Json (New-HostJson -Override $answer)) })
        $result = Invoke-Provider
        $high = @($result.findings | Where-Object { $_.id -ceq 'staging-not-removed' })
        $high | Should -HaveCount 1
        $high[0].severity | Should -BeExactly 'high'
        $high[0].title | Should -Match $Text
        $high[0].remediation | Should -Match "MarsHostRestore\.ps1 -Mode Cleanup -RunId $($script:Run)"
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
    }

    It 'adopts the container of the same run on a second call and writes no duplicate, no second ref and no second container' {
        $context = New-Ctx
        $null = Invoke-Provider -Context $context
        Initialize-Case -ContainerExists
        $second = Invoke-Provider -Context $context
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 0
        @($context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'connect-staging-container' }) | Should -HaveCount 1
        $second.cleanupRefs | Should -HaveCount 1
        $second.restoredRefs | Should -HaveCount 1
    }

    It 'refuses a container of that name whose answer has <Name>, creates nothing and adds no ref' -ForEach @(
        @{ Name = 'no metadata member'; Variant = 'no-metadata' }
        @{ Name = 'no properties member'; Variant = 'no-properties' }
        @{ Name = 'the metadata of another run'; Variant = 'other-run' }
    ) {
        $properties = @{}
        if ($Variant -ceq 'other-run') {
            $metadata = @{}
            foreach ($key in $script:Mapped.Keys) { $metadata[$key] = $(if ([string]$script:Mapped[$key] -ceq $script:Run) { 'dr-20200101-ffffffff' } else { $script:Mapped[$key] }) }
            $properties = @{ metadata = $metadata }
        }
        $body = $(if ($Variant -ceq 'no-properties') { @{ name = 'restore-container' } } else { @{ properties = $properties } })
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = "containers/$($script:ContainerName)\?api-version"; Body = $body })
        $context = New-Ctx
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'refuses a container of that name that does not belong to this run, creates nothing and adds no ref' {
        $other = @{ Method = 'GET'; PathPattern = "containers/$($script:ContainerName)\?api-version"; Body = @{ properties = @{ metadata = @{ unrelated = 'x' } } } }
        Initialize-Case -Override @($other)
        $context = New-Ctx
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }
}

Describe 'mars-restore: a call that does not complete returns the failure and cleans what it created' {

    BeforeEach { Initialize-Case }

    It 'handles <Name>: failure <Reason>, one cleanup with every ref, no restored ref, the staging finding' -ForEach $script:HostFailureCase {
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Body = (New-RunCommandAnswer -Json (New-HostJson -Override $Answer)) })
        $context = New-Ctx
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly $Reason
        $result.restoredRefs | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 1
        @($script:CleanupCall[0] | Where-Object { $_.kind -ceq 'connect-staging-container' -and $_.resourceId -ceq $script:ContainerId }) | Should -HaveCount 1
        $result.cleanupRefs | Should -HaveCount 1
        $result.cleanupRefs[0].resourceId | Should -BeExactly $script:ContainerId
        $staging = @($result.findings | Where-Object { $_.id -ceq 'host-staging' })
        $staging | Should -HaveCount 1
        $staging[0].resourceRef | Should -BeExactly $script:HostId
        $result.failure.detail | Should -Match ([regex]::Escape($script:StagingPath))
        if ($Answer.reason -ceq '') { $result.failure.detail | Should -Match 'reason none' }
        if ($Answer.stagingRemoved) { $result.failure.detail | Should -Match 'already removed' }
        else { $result.failure.detail | Should -Match 'MarsHostRestore\.ps1 -Mode Cleanup' }
        $hasHigh = @($result.findings | Where-Object { $_.id -ceq 'staging-not-removed' }).Count -gt 0
        $hasHigh | Should -Be (-not $Answer.stagingRemoved)
        (Test-ConnectSecretFree -InputObject $result).clean | Should -BeTrue
        { ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false } | Should -Not -Throw
    }

    It 'maps a failure of the Run Command call, a thrown exception and a deadline to a failure and cleans' -ForEach @(
        @{ Name = 'a failed call'; Route = @{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Status = 500; Code = 'InternalServerError' }; Reason = 'engine-error' }
        @{ Name = 'a refused call'; Route = @{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Status = 403; Code = 'AuthorizationFailed' }; Reason = 'engine-error' }
    ) {
        Initialize-Case -Override @($Route)
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly $Reason
        $script:CleanupCall | Should -HaveCount 1
        $result.restoredRefs | Should -HaveCount 0
        @($result.findings | Where-Object { $_.id -ceq 'host-staging' }) | Should -HaveCount 1
        @($result.findings | Where-Object { $_.id -ceq 'staging-not-removed' }) | Should -HaveCount 1
    }

    It 'turns a deadline that passed into the failure timeout' {
        $context = New-Ctx
        $context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1)
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'timeout'
    }

    It 'cleans only the refs that the failed call made, never one that the context already held' {
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Status = 500; Code = 'InternalServerError' })
        $context = New-Ctx
        $earlier = "$($script:AccountId)/blobServices/default/containers/restore-dr-20261109-aaaaaaaa"
        $null = & $script:RealAddRef -Context $context -Kind 'connect-staging-container' -ResourceId $earlier
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'engine-error'
        $script:CleanupCall | Should -HaveCount 1
        @($script:CleanupCall[0] | Where-Object { $_.resourceId -ceq $earlier }) | Should -HaveCount 0
        @($script:CleanupCall[0] | Where-Object { $_.resourceId -ceq $script:ContainerId }) | Should -HaveCount 1
        $result.cleanupRefs | Should -HaveCount 1
        @($context.Restore.CleanupRefs | Where-Object { $_.resourceId -ceq $earlier }) | Should -HaveCount 1
    }

    It 'refuses a run id that is not the shape of a drill run id before it reads or writes anything: <Name>' -ForEach @(
        @{ Name = 'a custom id'; RunId = 'my-custom-run' }
        @{ Name = 'upper case'; RunId = 'DR-20261110-0A1B2C3D' }
        @{ Name = 'a trailing line feed'; RunId = "dr-20261110-0a1b2c3d`n" }
    ) {
        $context = New-Ctx
        $context.RunId = $RunId
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'turns a built-in role that is not found into the failure role and cleans, with no role held and no host call' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'roleDefinitions\?api-version.*Storage Blob Data Contributor'; Body = @{ value = @() } })
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'role'
        $script:CleanupCall | Should -HaveCount 1
        $script:RoleCall | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
    }

    It 'refuses a passphrase secret that lies in a protected group before it holds any role: failure target-group, no role call, no write toward the vault, no host call, and the container is cleaned' {
        $protectedVault = "/subscriptions/$($script:Sub)/resourceGroups/$($script:ProtectedGroup)/providers/Microsoft.KeyVault/vaults/kv-forge-test"
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; BodyPattern = 'microsoft\.keyvault/vaults'; Body = @{ data = @(@{ id = $protectedVault }); resultTruncated = 'false' } })
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'target-group'
        $script:RoleCall | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Url -match 'kv-forge-test' }) | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 1
        $result.restoredRefs | Should -HaveCount 0
    }

    It 'passes -Confirm:$false and -WhatIf:$false to the executor in its finally: a prompt that nobody can answer would leave every ref in place' {
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Status = 500; Code = 'InternalServerError' })
        $null = Invoke-Provider
        $script:CleanupCall | Should -HaveCount 1
        $script:CleanupBound | Should -HaveCount 1
        $script:CleanupBound[0].Confirm | Should -BeOfType ([bool]) -Because 'the call did not say -Confirm at all'
        $script:CleanupBound[0].Confirm | Should -BeFalse
        $script:CleanupBound[0].WhatIf | Should -BeOfType ([bool])
        $script:CleanupBound[0].WhatIf | Should -BeFalse
    }

    It 'adds the high finding cleanup-failed when the cleanup of an incomplete call itself fails, keeps the failure and repeats nothing of the error' {
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Status = 500; Code = 'InternalServerError' })
        Mock Invoke-RestoreCleanup { throw 'the cleanup exploded' }
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'engine-error'
        $finding = @($result.findings | Where-Object { $_.id -ceq 'cleanup-failed' })
        $finding | Should -HaveCount 1
        $finding[0].severity | Should -BeExactly 'high'
        $result.cleanupRefs | Should -HaveCount 1
        (Get-AllText -Result $result) | Should -Not -Match 'exploded'
    }

    It 'turns a role that cannot be held into the failure role and cleans, with no host call' {
        Initialize-Case -Role unavailable
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'role'
        $script:CleanupCall | Should -HaveCount 1
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        @($result.findings | Where-Object { $_.id -ceq 'host-staging' }) | Should -HaveCount 0
    }

    It 'keeps the reason timeout of the role helper and turns any other reason of it into the failure role (<Name>)' -ForEach @(
        @{ Name = 'a reason that is not known'; Given = 'budget'; Expected = 'role' }
        @{ Name = 'timeout'; Given = 'timeout'; Expected = 'timeout' }
    ) {
        $script:GivenReason = $Given
        Mock Invoke-WithRestoreRole { [pscustomobject]@{ State = 'unavailable'; Reason = $script:GivenReason; Detail = 'x'; Value = $null } }
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly $Expected
        $script:CleanupCall | Should -HaveCount 1
    }

    It 'turns a failed revoke into the high finding role-revoke-failed and the failure role, and cleans' {
        Initialize-Case -Role revoke-fails
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'role'
        $revoke = @($result.findings | Where-Object { $_.id -ceq 'role-revoke-failed' })
        $revoke | Should -HaveCount 1
        $revoke[0].severity | Should -BeExactly 'high'
        $script:CleanupCall | Should -HaveCount 1
        $result.restoredRefs | Should -HaveCount 0
    }

    It 'never repeats the message of an exception that it did not expect' {
        Initialize-Case -Role throws
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'engine-error'
        (Get-AllText -Result $result) | Should -Not -Match 'CANARY'
        $script:CleanupCall | Should -HaveCount 1
    }

    It 'creates nothing and adds no ref when no recovery point is old enough, and calls no cleanup' {
        $context = New-Ctx
        $result = Invoke-Provider -Context $context -Option (New-Option -Override @{ recoveryPoint = @{ at = '2026-10-01T00:00:00Z' } })
        $result.failure.reason | Should -BeExactly 'retention'
        $result.failure.detail | Should -Match '2026-11-06T01:00:00Z'
        $result.recoveryPoint | Should -BeNullOrEmpty
        Get-Write -Az $script:Az | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
        @($result.findings) | Should -HaveCount 0
    }

    It 'creates nothing, adds no ref and says engine-error when the metadata names are refused' {
        Mock Assert-ContainerMetadataName { throw [System.Management.Automation.ErrorRecord]::new([System.ArgumentException]::new('a name that the container refuses'), 'ContainerMetadataNameInvalid', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null) }
        $context = New-Ctx
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' -or $_.Method -ceq 'REF' }) | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'says customer-config for a missing option and creates nothing' {
        $context = New-Ctx
        $result = Invoke-Provider -Context $context -Option (New-Option -Remove 'items')
        $result.failure.reason | Should -BeExactly 'customer-config'
        Get-Write -Az $script:Az | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'refuses a context without the TTL of the run tags and creates nothing' {
        $context = New-Ctx
        $context.Extension = [pscustomobject]@{}
        $result = Invoke-Provider -Context $context
        $result.failure.reason | Should -BeExactly 'engine-error'
        Get-Write -Az $script:Az | Should -HaveCount 0
    }

    It 'drops a result that holds something that looks like a secret and cleans' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = '/recoveryPoints'; Body = @{ value = @(@{ id = "$($script:ItemId)/recoveryPoints/$($script:CanaryJwt)"; properties = @{ recoveryPointTime = '2026-11-08T01:00:00Z' } }) } })
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'engine-error'
        $script:CleanupCall | Should -HaveCount 1
        (ConvertTo-Json -InputObject $result -Depth 8 -Compress) | Should -Not -Match ([regex]::Escape($script:CanaryJwt))
    }
}

Describe 'mars-restore: an operator host takes two calls with the same run id' {

    BeforeEach {
        Initialize-Case
        $script:OperatorOption = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; sourceMachine = 'vm-mars-01' } -Remove @('passphraseSecretUri')
    }

    It 'creates the container, makes no host call, holds no role and finishes with the info finding operator-step-required' {
        $context = New-Ctx
        $result = Invoke-Provider -Context $context -Option $script:OperatorOption
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        $script:RoleCall | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 1
        $result.cleanupRefs | Should -HaveCount 1
        $result.restoredRefs | Should -HaveCount 0
        $result.jobStartedAt | Should -BeNullOrEmpty
        $step = @($result.findings | Where-Object { $_.id -ceq 'operator-step-required' })
        $step | Should -HaveCount 1
        $step[0].severity | Should -BeExactly 'info'
        $step[0].remediation | Should -Match '-Mode Restore'
        $step[0].remediation | Should -Match ([regex]::Escape($script:Run))
        $step[0].remediation | Should -Match "MarsHostRestore\.ps1 -Mode Cleanup -RunId $($script:Run)"
        $step[0].remediation | Should -Not -Match 'UseManagedIdentity'
        @($result.findings | Where-Object { $_.id -ceq 'host-staging' }) | Should -HaveCount 0
        (Test-ConnectSecretFree -InputObject $result).clean | Should -BeTrue
    }

    It 'adopts the container on the second call, reads the bounded host result file and builds the result' {
        $file = Join-Path $TestDrive 'host-result.json'
        [System.IO.File]::WriteAllText($file, (New-HostJson))
        Initialize-Case -ContainerExists
        $context = New-Ctx
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Context $context -Option $option
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
        $result.cleanupRefs | Should -HaveCount 1
        $result.restoredRefs | Should -HaveCount 1
        $result.restoredRefs[0].container | Should -BeExactly $script:ContainerName
        $finding = @($result.findings | Where-Object { $_.id -ceq 'host-staging' })
        $finding | Should -HaveCount 1
        $finding[0].resourceRef | Should -BeExactly 'ops-workstation-7'
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'fails the second call and cleans when the host result says that the restore failed, and reports the staging folder' {
        $file = Join-Path $TestDrive 'failed-result.json'
        [System.IO.File]::WriteAllText($file, (New-HostJson -Override @{ state = 'failed'; reason = 'restore-failed'; stagingRemoved = $false; stagingRemaining = 2 }))
        Initialize-Case -ContainerExists
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        $script:CleanupCall | Should -HaveCount 1
        @($result.findings | Where-Object { $_.id -ceq 'staging-not-removed' }) | Should -HaveCount 1
    }

    It 'does not take the completed result of another mode of the host script for a restore, returns no restored ref and cleans' {
        $file = Join-Path $TestDrive 'wrong-mode-result.json'
        [System.IO.File]::WriteAllText($file, (New-HostJson -Override @{ mode = 'Cleanup' }))
        Initialize-Case -ContainerExists
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.restoredRefs | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 1
    }

    It 'creates nothing when the host result file cannot be used: <Name>' -ForEach @(
        @{ Name = 'missing'; Content = '<missing>' }
        @{ Name = 'too large'; Content = ('{"mode":"Restore","state":"completed","reason":"","pad":"' + ('x' * 9000) + '"}') }
        @{ Name = 'not JSON'; Content = 'not json at all' }
        @{ Name = 'a JSON array'; Content = '[1,2,3]' }
        @{ Name = 'a JSON text'; Content = '"just a text"' }
        @{ Name = 'holding a secret'; Content = '{"mode":"Restore","state":"completed","reason":"","stagingPath":"C:\\a","password":"hunter2hunter2"}' }
    ) {
        $file = Join-Path $TestDrive 'bad-result.json'
        # The container of the first call is there, so that a file that is wrongly accepted would complete the restore instead of failing for want of the container.
        Initialize-Case -ContainerExists
        if ($Content -cne '<missing>') { [System.IO.File]::WriteAllText($file, $Content) }
        $context = New-Ctx
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Context $context -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        Get-Write -Az $script:Az | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'accepts a host result file of exactly the size limit and refuses one that is a byte larger' {
        $limit = 8192
        $base = (New-HostJson -Override @{ pad = '' }).Length
        $file = Join-Path $TestDrive 'limit-result.json'
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $exact = New-HostJson -Override @{ pad = (' ' * ($limit - $base)) }
        $over = New-HostJson -Override @{ pad = (' ' * ($limit + 1 - $base)) }
        [System.IO.File]::WriteAllText($file, $exact)
        ([System.IO.FileInfo]::new($file)).Length | Should -Be $limit
        Initialize-Case -ContainerExists
        $accepted = Invoke-Provider -Option $option
        $accepted.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        [System.IO.File]::WriteAllText($file, $over)
        ([System.IO.FileInfo]::new($file)).Length | Should -Be ($limit + 1)
        Initialize-Case -ContainerExists
        $refused = Invoke-Provider -Option $option
        $refused.failure.reason | Should -BeExactly 'engine-error'
    }

    It 'creates nothing when the host result file is a symbolic link' {
        $target = Join-Path $TestDrive 'link-target.json'
        [System.IO.File]::WriteAllText($target, (New-HostJson))
        $link = Join-Path $TestDrive 'link-result.json'
        try { $null = New-Item -ItemType SymbolicLink -Path $link -Target $target -ErrorAction Stop }
        catch {
            Set-ItResult -Skipped -Because 'no symbolic link can be created here'
            return
        }
        Initialize-Case -ContainerExists
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $link } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        Get-Write -Az $script:Az | Should -HaveCount 0
    }

    It 'creates nothing when the host result path is not fully qualified or goes up through a dot-dot segment: <Name>' -ForEach @(
        @{ Name = 'a relative name'; Path = 'host-result.json' }
        @{ Name = 'a drive-relative name'; Path = 'C:host-result.json' }
        @{ Name = 'a path with a dot-dot segment'; Path = '<up>' }
    ) {
        $file = $Path
        if ($Path -ceq '<up>') {
            [System.IO.File]::WriteAllText((Join-Path $TestDrive 'host-result.json'), (New-HostJson))
            $separator = [string][System.IO.Path]::DirectorySeparatorChar
            $file = (Join-Path $TestDrive 'sub') + $separator + '..' + $separator + 'host-result.json'
        }
        Initialize-Case -ContainerExists
        $context = New-Ctx
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Context $context -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        Get-Write -Az $script:Az | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
    }

    It 'fails the second call when the container of the first call is not there' {
        $file = Join-Path $TestDrive 'host-result.json'
        [System.IO.File]::WriteAllText($file, (New-HostJson))
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }; hostResultPath = $file } -Remove @('passphraseSecretUri')
        $result = Invoke-Provider -Option $option
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 0
    }
}

Describe 'canaries: a passphrase value, a vault credential file and a credential password never leave the host' {

    BeforeEach { Initialize-Case }

    It 'redacts a secret-shaped part of the staging report: nothing of it is in the report, which stays clean' {
        $report = New-MarsHostStagingReport -HostResourceId $script:CanaryJwt -RunId $script:Run -StagingPath $script:StagingPath
        (ConvertTo-Json -InputObject $report -Compress) | Should -Not -Match ([regex]::Escape($script:CanaryJwt))
        (Test-ConnectSecretFree -InputObject $report).clean | Should -BeTrue
        $report.path | Should -BeExactly $script:StagingPath
        $report.runId | Should -BeExactly $script:Run
    }

    It 'keeps every canary out of every result, finding, ref, recorded request, file and stream, on the paths that matter' -ForEach @(
        @{ Path = 'preflight' }
        @{ Path = 'success' }
        @{ Path = 'host failure' }
        @{ Path = 'thrown exception' }
    ) {
        $file = Join-Path $TestDrive 'vault-three.vaultcredentials'
        [System.IO.File]::WriteAllText($file, "<RSAKeyVaultCredentials>$($script:Canary)-file</RSAKeyVaultCredentials>")
        $noise = @{ message = "$($script:Canary)-password line`n$(New-HostJson -Override @{ stagingPath = $script:StagingPath })" }
        $overrides = @(
            @{ Method = 'GET'; PathPattern = 'secrets/mars-passphrase\?api-version'; Body = @{ value = "$($script:Canary)-passphrase" } }
            @{ Method = 'POST'; PathPattern = 'runCommand'; Body = @{ value = @($noise) } }
        )
        $mode = 'ok'
        if ($Path -ceq 'host failure') { $overrides = @(@{ Method = 'POST'; PathPattern = 'runCommand'; BodyPattern = '-Mode Restore'; Body = @{ value = @(@{ message = "$($script:Canary)-password`n$(New-HostJson -Override @{ state = 'failed'; reason = 'restore-failed' })" }) } }) + $overrides }
        if ($Path -ceq 'thrown exception') { $mode = 'throws' }
        Initialize-Case -Override $overrides -Role $mode
        $option = New-Option -Override @{ vaultCredentialPath = $file; sourceMachine = 'vm-mars-01' }
        # The provider runs with a temp folder of its own, so that the scan of the temp folder below reads what this run wrote and nothing that another process left in the shared temp folder
        # An idle named pipe can block a read forever on Linux.
        $privateTemp = Join-Path $TestDrive 'private-temp'
        $result = Invoke-WithPrivateTemp -Folder $privateTemp -ScriptBlock { $(if ($Path -ceq 'preflight') { Invoke-Provider -Option $option -Preflight 4>&1 5>&1 3>&1 2>&1 } else { Invoke-Provider -Option $option 4>&1 5>&1 3>&1 2>&1 }) }
        # The request bodies of the run were written to that folder: the override reached the wrapper that writes them, so the scan below is not an empty scan of another folder.
        $bodyFile = @($script:Az.Calls | Where-Object { $_.Method -cne 'REF' -and $_.BodyPath })
        $bodyFile.Count | Should -BeGreaterThan 0
        @($bodyFile | Where-Object { -not $_.BodyPath.StartsWith($privateTemp, [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0
        $text = (Get-AllText -Result @($result)) + (@($result | ForEach-Object { "$_" }) -join "`n")
        $text | Should -Not -Match 'CANARY'
        $leaks = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $file } | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) } | Where-Object { $_ -match 'CANARY' })
        $leaks | Should -HaveCount 0
        $tempLeaks = @(Get-ChildItem -LiteralPath $privateTemp -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -ge $script:StartedAt } | ForEach-Object { try { [System.IO.File]::ReadAllText($_.FullName) } catch { '' } } | Where-Object { $_ -match 'CANARY' })
        $tempLeaks | Should -HaveCount 0
    }
}

Describe 'Invoke-WithPrivateTemp: the temp folder of the canary test, which is put back in finally' {

    BeforeAll {
        # The three variables as one text, an unset one as <unset>: a value that is put back as an empty text is told from one that is put back as not set (only on .NET 9 and later: .NET 8 removes a
        # variable that is set to an empty text, so there the two cannot differ).
        function Get-TempVariableState {
            (@('TMP', 'TEMP', 'TMPDIR') | ForEach-Object { $value = [System.Environment]::GetEnvironmentVariable($_); $_ + '=' + $(if ($null -eq $value) { '<unset>' } else { $value }) }) -join '|'
        }
    }

    It 'gives the script block a folder of its own: TMP, TEMP and TMPDIR name it, it exists, and a file made in the temp folder of .NET lands in it' {
        $folder = Join-Path $TestDrive 'private-temp-a'
        $seen = Invoke-WithPrivateTemp -Folder $folder -ScriptBlock {
            $made = Join-Path ([System.IO.Path]::GetTempPath()) 'made-in-the-temp-folder.txt'
            [System.IO.File]::WriteAllText($made, 'x')
            [pscustomobject]@{
                Value  = @(@('TMP', 'TEMP', 'TMPDIR') | ForEach-Object { [System.Environment]::GetEnvironmentVariable($_) })
                Exists = (Test-Path -LiteralPath $folder -PathType Container)
            }
        }
        $seen.Exists | Should -BeTrue
        @($seen.Value) | Should -HaveCount 3
        foreach ($value in @($seen.Value)) { $value | Should -BeExactly $folder }
        Test-Path -LiteralPath (Join-Path $folder 'made-in-the-temp-folder.txt') | Should -BeTrue
    }

    It 'puts <Name> back to the value it had after the script block' -ForEach @(
        @{ Name = 'TMP' }
        @{ Name = 'TEMP' }
        @{ Name = 'TMPDIR' }
    ) {
        $sentinel = Join-Path $TestDrive "sentinel-$Name"
        [void](New-Item -ItemType Directory -Path $sentinel -Force)
        $original = [System.Environment]::GetEnvironmentVariable($Name)
        try {
            Set-Item -LiteralPath "Env:$Name" -Value $sentinel
            [void](Invoke-WithPrivateTemp -Folder (Join-Path $TestDrive 'private-temp-b') -ScriptBlock { 'ran' })
            [System.Environment]::GetEnvironmentVariable($Name) | Should -BeExactly $sentinel
        }
        finally {
            if ($null -eq $original) { Remove-Item -LiteralPath "Env:$Name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:$Name" -Value $original }
        }
    }

    It 'puts the three variables back when the script block throws, and lets its exception out' {
        $before = Get-TempVariableState
        $failure = $null
        try { [void](Invoke-WithPrivateTemp -Folder (Join-Path $TestDrive 'private-temp-c') -ScriptBlock { throw 'the block failed' }) }
        catch { $failure = $_ }
        $failure.Exception.Message | Should -BeExactly 'the block failed'
        Get-TempVariableState | Should -BeExactly $before
    }

    It 'puts a variable that was not set back as not set, and not as an empty text' {
        $original = [System.Environment]::GetEnvironmentVariable('TMPDIR')
        try {
            Remove-Item -LiteralPath 'Env:TMPDIR' -ErrorAction SilentlyContinue
            [void](Invoke-WithPrivateTemp -Folder (Join-Path $TestDrive 'private-temp-d') -ScriptBlock { 'ran' })
            ($null -eq [System.Environment]::GetEnvironmentVariable('TMPDIR')) | Should -BeTrue
        }
        finally {
            if ($null -eq $original) { Remove-Item -LiteralPath 'Env:TMPDIR' -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath 'Env:TMPDIR' -Value $original }
        }
    }

    It 'answers what the script block answers, one item at a time, and nothing for a block that answers nothing' {
        $folder = Join-Path $TestDrive 'private-temp-e'
        (@(Invoke-WithPrivateTemp -Folder $folder -ScriptBlock { 'first'; 'second' }) -join ',') | Should -BeExactly 'first,second'
        @(Invoke-WithPrivateTemp -Folder $folder -ScriptBlock { }) | Should -HaveCount 0
    }
}

Describe 'Get-MarsRoleDefinitionId and Get-MarsSecretScope: the reads that the role wrap needs' {

    BeforeEach { Initialize-Case }

    It 'finds the id of a built-in role by its name with one GET, and types no role id' {
        $id = Get-MarsRoleDefinitionId -Context (New-Ctx) -SubscriptionId $script:Sub -Name 'Storage Blob Data Contributor'
        $id | Should -Match 'roleDefinitions/aaaaaaaa-0000-0000-0000-000000000001$'
        @($script:Az.Calls) | Should -HaveCount 1
        $script:Az.Calls[0].Method | Should -BeExactly 'GET'
    }

    It 'answers nothing, and sends nothing, for a role name that is not a plain name' {
        Get-MarsRoleDefinitionId -Context (New-Ctx) -SubscriptionId $script:Sub -Name "x' or roleName ne '" | Should -BeNullOrEmpty
        Get-MarsRoleDefinitionId -Context (New-Ctx) -SubscriptionId 'not-a-guid' -Name 'Key Vault Secrets User' | Should -BeNullOrEmpty
        @($script:Az.Calls) | Should -HaveCount 0
    }

    It 'answers nothing when the name names no role or several' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'roleDefinitions'; Body = @{ value = @() } })
        Get-MarsRoleDefinitionId -Context (New-Ctx) -SubscriptionId $script:Sub -Name 'Key Vault Secrets User' | Should -BeNullOrEmpty
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'roleDefinitions'; Body = @{ value = @(@{ id = 'a' }, @{ id = 'b' }) } })
        Get-MarsRoleDefinitionId -Context (New-Ctx) -SubscriptionId $script:Sub -Name 'Key Vault Secrets User' | Should -BeNullOrEmpty
    }

    It 'builds the scope of the secret from the one vault of the URI, and answers nothing for another URI or for two vaults' {
        Get-MarsSecretScope -Context (New-Ctx) -SecretUri $script:SecretUri | Should -BeExactly "$($script:KeyVaultId)/secrets/mars-passphrase"
        Get-MarsSecretScope -Context (New-Ctx) -SecretUri "$($script:SecretUri)/0123456789abcdef0123456789abcdef" | Should -BeExactly "$($script:KeyVaultId)/secrets/mars-passphrase"
        Get-MarsSecretScope -Context (New-Ctx) -SecretUri 'https://example.invalid/secrets/x' | Should -BeNullOrEmpty
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; Body = @{ data = @(@{ id = 'a' }, @{ id = 'b' }); resultTruncated = 'false' } })
        Get-MarsSecretScope -Context (New-Ctx) -SecretUri $script:SecretUri | Should -BeNullOrEmpty
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; Body = @{ data = @(@{ name = 'a row without an id' }); resultTruncated = 'false' } })
        Get-MarsSecretScope -Context (New-Ctx) -SecretUri $script:SecretUri | Should -BeNullOrEmpty
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; Body = @{ data = @(@{ id = $script:KeyVaultId }); resultTruncated = 'true' } })
        Get-MarsSecretScope -Context (New-Ctx) -SecretUri $script:SecretUri | Should -BeNullOrEmpty
    }

    It 'refuses to give the role of the secret when its scope or role cannot be found, and creates nothing past the container' {
        Initialize-Case -Override @(@{ Method = 'POST'; PathPattern = 'Microsoft\.ResourceGraph/resources'; BodyPattern = 'microsoft\.keyvault/vaults'; Body = @{ data = @(); resultTruncated = 'false' } })
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'key-access'
        $script:RoleCall | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 1
        @($script:Az.Calls | Where-Object { $_.Url -match 'runCommand' }) | Should -HaveCount 0
    }
}

Describe 'Get-MarsStagingContainer: the absent state is read from the service code only' {

    BeforeEach { Initialize-Case }

    It 'answers the container, and $null for the four not-found codes' -ForEach @(
        @{ Code = 'ContainerNotFound' }
        @{ Code = 'StorageAccountNotFound' }
        @{ Code = 'ResourceGroupNotFound' }
        @{ Code = 'ResourceNotFound' }
    ) {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'containers/'; Status = 404; Code = $Code })
        Get-MarsStagingContainer -Context (New-Ctx) -ContainerId $script:ContainerId | Should -BeNullOrEmpty
    }

    It 'raises any other failure, a 404 with another code included, and lets the service code decide' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'containers/'; Status = 404; Code = 'SomethingElse' })
        { Get-MarsStagingContainer -Context (New-Ctx) -ContainerId $script:ContainerId } | Should -Throw -ErrorId 'ScanAzRestFailed'
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'containers/'; Status = 403; Code = 'AuthorizationFailed' })
        { Get-MarsStagingContainer -Context (New-Ctx) -ContainerId $script:ContainerId } | Should -Throw -ErrorId 'ScanAzRestFailed'
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'containers/'; Status = 500; Code = 'ContainerNotFound' })
        Get-MarsStagingContainer -Context (New-Ctx) -ContainerId $script:ContainerId | Should -BeNullOrEmpty
    }

    It 'raises an error that is not a ScanAzRestFailed even when it carries a not-found service code' {
        Mock Invoke-ScanAzRest -ModuleName MarsRestore {
            $exception = & (Get-Module ScanEngine.Common) { [ScanAzRestFailed]::new(1, 404, 'ContainerNotFound', [string[]]@(), 'fixed') }
            throw [System.Management.Automation.ErrorRecord]::new($exception, 'SomethingElse', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        { Get-MarsStagingContainer -Context (New-Ctx) -ContainerId $script:ContainerId } | Should -Throw -ErrorId 'SomethingElse'
    }

    It 'answers the container that the service reports' {
        Initialize-Case -ContainerExists
        $container = Get-MarsStagingContainer -Context (New-Ctx) -ContainerId $script:ContainerId
        $container.properties.metadata | Should -Not -BeNullOrEmpty
    }
}

Describe 'the executor runs the provider: Invoke-RestoreProvider with its own scope, pre-flight first' {

    BeforeEach {
        Initialize-Az
        $script:ExecutorOption = @{
            sourceVaultId          = $script:VaultId
            restoreHost            = @{ kind = 'operator'; resourceId = 'ops-workstation-7'; principalId = $script:Principal }
            sourceMachine          = 'vm-mars-01'
            items                  = @('C:\Data\Projects')
            targetStorageAccountId = $script:AccountId
        }
        $script:Plan = [pscustomobject]@{ chosen = 'mars-restore'; chosenKind = 'native'; skipped = @() }
    }

    It 'runs the pre-flight and then the first call of an operator host, and the result converts to a stage result' {
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = $script:ExecutorOption } } }
        $context = New-Ctx -Manifest $manifest
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $context
        $result.provider.id | Should -BeExactly 'mars-restore'
        $result.resolution.chosen | Should -BeExactly 'mars-restore'
        $result.cleanupRefs | Should -HaveCount 1
        $result.cleanupRefs[0].kind | Should -BeExactly 'connect-staging-container'
        $result.restoredRefs | Should -HaveCount 0
        @($result.findings | ForEach-Object { $_.id }) | Should -Contain 'operator-step-required'
        @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }) | Should -HaveCount 1
        $stage = ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false
        $stage.coverage.state | Should -BeExactly 'complete'
    }

    It 'returns a result that created nothing when the pre-flight is unavailable' {
        $option = @{} + $script:ExecutorOption
        $option.Remove('items')
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = $option } } }
        $context = New-Ctx -Manifest $manifest
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $context
        $result.preflight.checks[0].id | Should -BeExactly 'customer-config'
        $result.preflight.checks[0].state | Should -BeExactly 'unavailable'
        $result.recoveryPoint | Should -BeNullOrEmpty
        @($result.cleanupRefs) | Should -HaveCount 0
        Get-Write -Az $script:Az | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        (ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false).coverage.reason | Should -BeExactly 'customer-config'
    }
}

Describe 'the source of the provider and of its library' {

    BeforeAll {
        $script:ProviderText = [System.IO.File]::ReadAllText($script:ProviderPath)
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $script:ProviderAst = [System.Management.Automation.Language.Parser]::ParseInput($script:ProviderText, [ref]$null, [ref]$null)
        $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
    }

    BeforeEach { Initialize-Case }

    It 'has no Remove-Item, no DELETE verb, no az delete and no raw HTTP in the provider or the library' {
        foreach ($text in @($script:ProviderText, $script:ModuleText)) {
            $text | Should -Not -Match '(?i)Remove-Item|\bdelete\b|Invoke-RestMethod|Invoke-WebRequest'
            $text | Should -Not -Match "(?<![A-Za-z'])DELETE(?![A-Za-z])"
        }
        $commands = @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) + $script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        foreach ($command in $commands) { $command.GetCommandName() | Should -Not -BeIn @('Remove-Item', 'Remove-AzResource', 'Invoke-WebRequest', 'Invoke-RestMethod') }
    }

    It 'quotes a value for the host command line in one place only: no Replace of a single-quote mark of its own in the provider, the library, the host script or the MABS provider' {
        $isMarkReplace = {
            param($n)
            $mark = '\A[\u0027\u2018\u2019\u201A\u201B]+\z'
            if ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Member.Value -ceq 'Replace') {
                return ($null -ne $n.Arguments -and $n.Arguments.Count -ge 1 -and $n.Arguments[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Arguments[0].Value -cmatch $mark)
            }
            if ($n -is [System.Management.Automation.Language.BinaryExpressionAst] -and $n.Operator.ToString() -cin @('Ireplace', 'Creplace')) {
                $first = $(if ($n.Right -is [System.Management.Automation.Language.ArrayLiteralAst]) { $n.Right.Elements[0] } else { $n.Right })
                return ($first -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $first.Value -cmatch $mark)
            }
            $false
        }
        $mabsPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'mabs-restore.ps1'
        $trees = @($script:ProviderAst, $script:ModuleAst, [System.Management.Automation.Language.Parser]::ParseFile($script:HostScriptPath, [ref]$null, [ref]$null), [System.Management.Automation.Language.Parser]::ParseFile($mabsPath, [ref]$null, [ref]$null))
        foreach ($tree in $trees) { @($tree.FindAll($isMarkReplace, $true) | ForEach-Object { $_.Extent.Text }) | Should -HaveCount 0 }
        # The control: the detector finds the old spelling.
        $old = [System.Management.Automation.Language.Parser]::ParseInput('$a = $b.Replace("''", "''''"); $c = $d -replace "''", "''''"', [ref]$null, [ref]$null)
        @($old.FindAll($isMarkReplace, $true)) | Should -HaveCount 2
    }

    It 'spells no container metadata name and holds no mapping, name list or name rule' {
        $names = @($script:Mapped.Keys) + @($script:Tag.Keys)
        foreach ($name in $names) {
            $script:ProviderText.Contains([string]$name) | Should -BeFalse -Because "the provider must not spell $name"
            $script:ModuleText.Contains([string]$name) | Should -BeFalse -Because "the library must not spell $name"
        }
        @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -match '(?i)metadata' }, $true)) | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match '\[A-Za-z_\]'
        $script:ProviderText | Should -Not -Match '\[A-Za-z_\]'
    }

    It 'has the three parameters of a provider and a try with a finally that calls Invoke-RestoreCleanup' {
        $names = @($script:ProviderAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $names | Should -Be @('Context', 'Options', 'Preflight')
        ($script:ProviderAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Preflight' }).StaticType.Name | Should -BeExactly 'SwitchParameter'
        $try = @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally }, $true))
        $try | Should -Not -HaveCount 0
        $inFinally = @($try | ForEach-Object { $_.Finally.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true) })
        $inFinally | Should -Not -HaveCount 0
        @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true)) | Should -HaveCount 1
    }

    It 'holds no GUID-shaped literal and no SAS marker' {
        foreach ($text in @($script:ProviderText, $script:ModuleText)) {
            $guids = [regex]::Matches($text, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | ForEach-Object { $_.Value } | Where-Object { $_ -cne '00000000-0000-0000-0000-000000000000' }
            @($guids) | Should -HaveCount 0
            $text | Should -Not -Match '(?i)sig=|sv=20|se=20|\?sas'
        }
    }

    It 'exports the six functions of the plan and the helpers, and the provider imports only what is missing' {
        $exports = @((Get-Module MarsRestore).ExportedFunctions.Keys)
        foreach ($name in @('Resolve-MarsRestoreSource', 'Test-MarsRestorePrerequisite', 'Get-MarsRecoveryPoint', 'Invoke-ConnectHostScript', 'New-MarsHostStagingReport', 'New-MarsRestoreResult')) { $exports | Should -Contain $name }
        $script:ProviderText | Should -Match 'Get-Command -Name \$dependency\.Command'
    }

    It 'keeps the staging root of the library equal to the default of -StagingRoot in the host script' {
        $hostAst = [System.Management.Automation.Language.Parser]::ParseFile($script:HostScriptPath, [ref]$null, [ref]$null)
        $parameter = $hostAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'StagingRoot' }
        $parameter.DefaultValue.Value | Should -BeExactly (Get-MarsDefaultStagingRoot)
        (New-MarsHostStagingReport -HostResourceId 'h' -RunId $script:Run -StagingPath $null).path | Should -BeExactly ((Get-MarsDefaultStagingRoot) + '\' + $script:Run)
    }

    It 'has a descriptor whose script exists, whose prerequisites cover every check id of the pre-flight and whose options match what the provider reads' {
        $descriptor = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'mars-restore.json') -Raw | ConvertFrom-Json
        $descriptor.implementation.script | Should -BeExactly 'mars-restore.ps1'
        Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:ProviderPath) $descriptor.implementation.script) | Should -BeTrue
        $ids = @($descriptor.prerequisites | ForEach-Object { $_.id })
        $answer = Invoke-Provider -Preflight
        foreach ($check in $answer.checks) { @($ids) + @('engine-error') | Should -Contain $check.id }
        foreach ($id in @('restore-host', 'credential-unavailable', 'mars-registration', 'passphrase', 'cmk-vault', 'retention', 'customer-config', 'target-group', 'role', 'key-access', 'region', 'private-endpoint', 'private-dns')) { $ids | Should -Contain $id }
        $descriptor.stage | Should -BeExactly 'restore'
        $descriptor.class | Should -BeExactly 'restore-provider'
        @($descriptor.defaults.byCellType.PSObject.Properties | Where-Object { $_.Value.enabled -or $_.Value.required }) | Should -HaveCount 0
        $properties = @($descriptor.options.schema.properties.PSObject.Properties.Name)
        foreach ($name in @('sourceVaultId', 'sourceMachine', 'restoreHost', 'recoveryPoint', 'items', 'targetStorageAccountId', 'passphraseSecretUri', 'vaultCredentialPath', 'hostResultPath', 'timeoutMinutes')) { $properties | Should -Contain $name }
        @($descriptor.identityRoles | ForEach-Object { "$($_.name)|$($_.scope)" }) | Should -Contain 'Storage Blob Data Contributor|storage'
        @($descriptor.identityRoles | ForEach-Object { "$($_.name)|$($_.scope)" }) | Should -Contain 'Key Vault Secrets User|key'
    }
}
