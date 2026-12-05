#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/lib/AsrReplication.psm1, the Site Recovery client: the only copy of the REST paths, the job polling, the
# pending-job proof and the replication RPO measurement. Part 1 of the module tests (the reads, the summaries, the recovery points, the jobs and the wait
# on the fake clock, the cleanup budget, the typed errors, and the scans of the source); AsrReplicationStart.Tests.ps1 holds the writes.
# What it guards: every call goes through the mocked Invoke-ScanAzRest (nothing touches Azure; the offline guard puts a shim az first on the PATH as well);
# an id is checked before a path is built from it; a list is followed to its last page and a next link that leaves the path is refused; the kind of an item
# comes from the provider-specific details type (a classic type never maps to a modernized kind); every field that the service does not carry reads as
# empty, never as a guess; the options of a recovery point map as the Learn pages say; a job is polled on the injected clock and the wait ends at the bound
# and not before it (a fraction of a second, a deadline years away, a loop that never ends); the cleanup budget is the formula up to 6 refs and 3600 above;
# the status of a failed request maps to one typed error in one place and no body reaches a message; the source holds no write verb, no header read and no
# second reader of the canonical registry. Every test writes only under $TestDrive.

BeforeDiscovery {
    # The tables of cases of -ForEach that the test support builds (functions only) are needed at discovery as well as in BeforeAll.
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # The It blocks discard results with `$null = ...`, which tests/unit/meta reads as a variable that only run-phase blocks assign. This discard in discovery tells the rule that $null is no such variable.
    $null = $null
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'AsrReplication.psm1'
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the typed errors' {

    It 'New-AsrError builds an ErrorRecord whose id is the dotted name, with an AsrError that carries the facts' {
        $record = New-AsrError -ErrorId 'Asr.JobTimeout' -StatusCode 408 -ServiceErrorCode 'SvcCode' -JobName 'job-x' -JobState 'InProgress' -SecondsWaited 90 -Items @('a', 'b')
        $record | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $record.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobTimeout'
        $record.Exception.GetType().Name | Should -BeExactly 'AsrError'
        $record.Exception.StatusCode | Should -Be 408
        $record.Exception.ServiceErrorCode | Should -BeExactly 'SvcCode'
        $record.Exception.JobName | Should -BeExactly 'job-x'
        $record.Exception.JobState | Should -BeExactly 'InProgress'
        $record.Exception.SecondsWaited | Should -Be 90
        $record.Exception.Items | Should -Be @('a', 'b')
    }

    It 'leaves a fact that was not given empty' {
        $exception = (New-AsrError -ErrorId 'Asr.NotFound').Exception
        $exception.StatusCode | Should -BeNullOrEmpty
        $exception.JobName | Should -BeNullOrEmpty
        $exception.Items | Should -BeNullOrEmpty
    }

    It 'gives <ErrorId> a fixed message that names no identity and differs from the others' -ForEach @(
        @{ ErrorId = 'Asr.NotFound' }, @{ ErrorId = 'Asr.Forbidden' }, @{ ErrorId = 'Asr.Conflict' }, @{ ErrorId = 'Asr.Refused' }, @{ ErrorId = 'Asr.NoResponse' }
        @{ ErrorId = 'Asr.JobUnconfirmed' }, @{ ErrorId = 'Asr.JobFailed' }, @{ ErrorId = 'Asr.JobTimeout' }, @{ ErrorId = 'Asr.NoRecoveryPoint' }
        @{ ErrorId = 'Asr.KindUnsupported' }, @{ ErrorId = 'Asr.CleanupNotFinished' }, @{ ErrorId = 'Asr.JobNeedsAttention' }
    ) {
        $plain = (New-AsrError -ErrorId $ErrorId).Exception.Message
        $loaded = (New-AsrError -ErrorId $ErrorId -JobName 'secret-job-name' -Items @('secret-vm-name') -ServiceErrorCode 'secret-code').Exception.Message
        $plain.Length | Should -BeGreaterThan 10
        $loaded | Should -BeExactly $plain
        $loaded | Should -Not -Match 'secret'
        $others = @(@('Asr.NotFound', 'Asr.Forbidden', 'Asr.Conflict', 'Asr.Refused', 'Asr.NoResponse', 'Asr.JobUnconfirmed', 'Asr.JobFailed', 'Asr.JobTimeout', 'Asr.NoRecoveryPoint', 'Asr.KindUnsupported', 'Asr.CleanupNotFinished', 'Asr.JobNeedsAttention') | Where-Object { $_ -cne $ErrorId } | ForEach-Object { (New-AsrError -ErrorId $_).Exception.Message })
        $others | Should -Not -Contain $plain
    }

    # The leftover guard (Assert-AsrNoLeftover) raises Asr.LeftoverFound, and an id that this table does not list carries the generic message of an unlisted id ("The Site Recovery operation failed."). The table
    # pairs every id of the client with its own text; these tests pin the whole table, so that a row cannot be added, dropped or reworded without a test.
    It 'pairs the id <ErrorId> with its own message, which holds no fact that the error carries' -ForEach @(
        @{ ErrorId = 'Asr.NotFound'; Message = 'The Site Recovery object was not found.' }
        @{ ErrorId = 'Asr.Forbidden'; Message = 'The Site Recovery call was refused for lack of permission.' }
        @{ ErrorId = 'Asr.Conflict'; Message = 'The Site Recovery call conflicts with the state of the object.' }
        @{ ErrorId = 'Asr.Refused'; Message = 'The Site Recovery call was refused, or its answer has a shape that the client refuses.' }
        @{ ErrorId = 'Asr.NoResponse'; Message = 'The Site Recovery call got no answer that settles whether it was accepted.' }
        @{ ErrorId = 'Asr.JobUnconfirmed'; Message = 'The request was accepted but the item never showed the job that it started.' }
        @{ ErrorId = 'Asr.JobFailed'; Message = 'The Site Recovery job did not succeed.' }
        @{ ErrorId = 'Asr.JobTimeout'; Message = 'The Site Recovery job did not finish within the time allowed.' }
        @{ ErrorId = 'Asr.NoRecoveryPoint'; Message = 'No recovery point fits the option.' }
        @{ ErrorId = 'Asr.KindUnsupported'; Message = 'The kind of the item has no documented input for this operation.' }
        @{ ErrorId = 'Asr.CleanupNotFinished'; Message = 'The cleanup did not finish within its bound; the item stays pending for the reconciler.' }
        @{ ErrorId = 'Asr.JobNeedsAttention'; Message = 'The Site Recovery job stopped in a state that is neither a success nor a failure of its own, and needs a decision.' }
        @{ ErrorId = 'Asr.LeftoverFound'; Message = 'Something of the run is left over: a test failover that still waits for its cleanup, or a resource of the run in its recovery group.' }
        @{ ErrorId = 'Asr.ProvenanceUnproven'; Message = 'The pending test failover or test migration could not be proven to belong to this run, so it was not cleaned up.' }
        @{ ErrorId = 'Asr.CleanupNotApplied'; Message = 'The service accepted the cleanup request and the test failover or test migration is still pending.' }
    ) {
        $record = New-AsrError -ErrorId $ErrorId -JobName 'secret-job-name' -Items @('leftover-1', 'resource-1') -ServiceErrorCode 'secret-code'
        $record.Exception.Message | Should -BeExactly $Message
        $record.Exception.Message | Should -Not -Match 'secret|leftover-1|resource-1'
        $record.Exception.Message | Should -Not -BeExactly (New-AsrError -ErrorId 'Asr.NotListedHere').Exception.Message
    }

    It 'lists exactly these 15 ids in the table of messages, and no two of them share a message' {
        $table = & (Get-Module -Name AsrReplication) { $script:AsrErrorMessage }
        [string[]]$keys = @($table.Keys)
        [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
        ($keys -join ' ') | Should -BeExactly 'Asr.CleanupNotApplied Asr.CleanupNotFinished Asr.Conflict Asr.Forbidden Asr.JobFailed Asr.JobNeedsAttention Asr.JobTimeout Asr.JobUnconfirmed Asr.KindUnsupported Asr.LeftoverFound Asr.NoRecoveryPoint Asr.NoResponse Asr.NotFound Asr.ProvenanceUnproven Asr.Refused'
        @($table.Values | Select-Object -Unique).Count | Should -Be 15
    }

    It 'has a row for every id that the client raises itself: the ids of its New-AsrError calls and of the status mapping' {
        $raised = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($call in @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'New-AsrError' }, $true))) {
            $elements = @($call.CommandElements)
            for ($at = 0; $at -lt $elements.Count - 1; $at++) {
                $isId = $elements[$at] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$at].ParameterName -ceq 'ErrorId'
                if ($isId -and $elements[$at + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$raised.Add($elements[$at + 1].Value) }
            }
        }
        $mapping = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-AsrErrorIdForStatus' }, $true))[0]
        foreach ($text in @($mapping.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -clike 'Asr.*' }, $true))) { [void]$raised.Add($text.Value) }
        $raised.Count | Should -BeGreaterThan 9
        [string[]]$keys = & (Get-Module -Name AsrReplication) { @($script:AsrErrorMessage.Keys) }
        foreach ($id in $raised) { ($keys -ccontains $id) | Should -BeTrue -Because "the client raises $id and the table must have its row" }
    }

    It 'raises Asr.LeftoverFound with the ordinals that the guard gives and no name: the items stay what was given' {
        $record = New-AsrError -ErrorId 'Asr.LeftoverFound' -Items @('leftover-1', 'resource-1', 'resource-2')
        $record.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
        $record.Exception.GetType().Name | Should -BeExactly 'AsrError'
        $record.Exception.Items | Should -Be @('leftover-1', 'resource-1', 'resource-2')
        { throw (New-AsrError -ErrorId 'Asr.LeftoverFound' -Items @('leftover-1')) } | Should -Throw -ErrorId 'Asr.LeftoverFound'
    }

    # A job can end the wait in a state that is neither a success nor a failure of its own (Suspended, Other, a state that Learn does not
    # list); Wait-AsrJob returns the job then, and Wait-AsrJob -RequireSuccess (or a caller that needs success) raises this error, with the job name and the state it saw and a message that names no identity.
    It 'builds Asr.JobNeedsAttention for a caller that needs a success, with the job name and the state, and its own message' {
        $record = New-AsrError -ErrorId 'Asr.JobNeedsAttention' -JobName 'job-x' -JobState 'Suspended'
        $record.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobNeedsAttention'
        $record.Exception.GetType().Name | Should -BeExactly 'AsrError'
        $record.Exception.JobName | Should -BeExactly 'job-x'
        $record.Exception.JobState | Should -BeExactly 'Suspended'
        $record.Exception.Message | Should -Not -Be (New-AsrError -ErrorId 'Asr.JobFailed').Exception.Message
        $record.Exception.Message | Should -Not -Be (New-AsrError -ErrorId 'Asr.NotListedHere').Exception.Message
        { throw (New-AsrError -ErrorId 'Asr.JobNeedsAttention' -JobName 'job-x' -JobState 'Other') } | Should -Throw -ErrorId 'Asr.JobNeedsAttention'
    }

    It 'builds an error for an id that the module does not list with the generic message, and no id that the product raises is unlisted' {
        $record = New-AsrError -ErrorId 'Asr.NotListedHere'
        $record.FullyQualifiedErrorId | Should -BeExactly 'Asr.NotListedHere'
        $record.Exception.Message | Should -BeExactly 'The Site Recovery operation failed.'
    }

    # the two cleanup handlers raise Asr.ProvenanceUnproven and Asr.CleanupNotApplied, and the table did not list them, so each carried the generic message of an unlisted id. The id of a
    # typed error is written where it is raised, so the one thing that keeps a row from going missing again is a read of every product file that names an id: each id that a handler, the guard,
    # a module or a provider mentions has its row (an id of the shape Asr.Name only: the wildcard of a comparison is no id).
    Context 'the ids that the product files name' {
        BeforeAll {
            function Get-AsrIdMention {
                param([Parameter(Mandatory)][string]$Path)
                $found = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
                $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
                foreach ($node in @($tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $candidate.Value -cmatch '\AAsr\.[A-Z][A-Za-z]{2,40}\z' }, $true))) { [void]$found.Add($node.Value) }
                $found
            }
            function Get-AsrUnlistedMention {
                param([Parameter(Mandatory)][string[]]$Path, [Parameter(Mandatory)][string[]]$Listed)
                foreach ($file in $Path) { foreach ($id in (Get-AsrIdMention -Path $file)) { if ($Listed -cnotcontains $id) { '{0}: {1}' -f [System.IO.Path]::GetFileName($file), $id } } }
            }
            $script:Product = @(
                'src/scripts/dr-pipeline/lib/AsrCleanupGuard.psm1'
                'src/scripts/dr-pipeline/stage-modules/protect/asr-replication-health.ps1'
                'src/scripts/dr-pipeline/stage-modules/protect/asr-hybrid-prereqs.ps1'
                'src/scripts/dr-pipeline/stage-modules/restore/asr-test-failover.ps1'
                'src/scripts/dr-pipeline/stage-modules/restore/azure-local-asr.ps1'
                'src/scripts/dr-pipeline/stage-modules/restore/migrate-test-migration.ps1'
                'src/scripts/dr-pipeline/stage-modules/restore/cleanup/asr-test-failover.ps1'
                'src/scripts/dr-pipeline/stage-modules/restore/cleanup/asr-test-migration.ps1'
            ) | ForEach-Object { Join-Path $script:RepoRoot ($_ -replace '/', [System.IO.Path]::DirectorySeparatorChar) }
            $script:Listed = & (Get-Module -Name AsrReplication) { [string[]]@($script:AsrErrorMessage.Keys) }
        }

        It 'reads the guard, the two protect modules, the three providers and the two handlers, all of which exist' {
            $script:Product.Count | Should -Be 8
            foreach ($path in $script:Product) { Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue -Because "$path is a product file of the group" }
        }

        It 'has a row in the table for every id that those files raise or compare' {
            @(Get-AsrUnlistedMention -Path $script:Product -Listed $script:Listed) | Should -BeNullOrEmpty
        }

        It 'finds the two ids that the handlers raise, so the read above is no vacuous pass' {
            $mention = @($script:Product | ForEach-Object { Get-AsrIdMention -Path $_ })
            $mention | Should -Contain 'Asr.ProvenanceUnproven'
            $mention | Should -Contain 'Asr.CleanupNotApplied'
            $mention | Should -Contain 'Asr.CleanupNotFinished'
            $mention | Should -Contain 'Asr.LeftoverFound'
        }

        It 'reports an id that no row lists (the control: a planted file that raises one)' {
            $planted = Join-Path $TestDrive 'planted-handler.ps1'
            [System.IO.File]::WriteAllText($planted, "throw (New-AsrError -ErrorId 'Asr.PlantedUnlisted')`n" + "`$id -ceq 'Asr.JobFailed'`n" + "`$id -clike 'Asr.*'`n")
            @(Get-AsrUnlistedMention -Path @($planted) -Listed $script:Listed) | Should -Be @('planted-handler.ps1: Asr.PlantedUnlisted')
        }
    }

    It 'refuses the id <Id>' -ForEach @(
        @{ Id = 'Asr.' }, @{ Id = 'Asr.x' }, @{ Id = 'asr.NotFound' }, @{ Id = 'Asr.notFound' }, @{ Id = 'Other.NotFound' }, @{ Id = 'Asr.NotFound ' }
        @{ Id = "Asr.NotFound`n" }, @{ Id = 'Asr.Not-Found' }, @{ Id = 'Asr.NotFound.Extra' }
    ) {
        { New-AsrError -ErrorId $Id } | Should -Throw
    }

    Context 'the one mapping of a failed request' {
        BeforeEach {
            $script:World = New-AsrWorld
            Install-AsrWorld -World $script:World
            $script:Context = New-AsrTestContext
            $script:Vault = Get-AsrTestId -Kind 'vault'
            $script:Item = Get-AsrTestId -Kind 'item'
        }

        It 'maps the status <Status> to <ErrorId> and carries the status and the service code' -ForEach @(
            @{ Status = 400; ErrorId = 'Asr.Refused' }, @{ Status = 401; ErrorId = 'Asr.Forbidden' }, @{ Status = 403; ErrorId = 'Asr.Forbidden' }
            @{ Status = 404; ErrorId = 'Asr.NotFound' }, @{ Status = 405; ErrorId = 'Asr.Refused' }, @{ Status = 408; ErrorId = 'Asr.Refused' }
            @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 412; ErrorId = 'Asr.Refused' }, @{ Status = 429; ErrorId = 'Asr.Refused' }
            @{ Status = 499; ErrorId = 'Asr.Refused' }, @{ Status = 500; ErrorId = 'Asr.NoResponse' }, @{ Status = 502; ErrorId = 'Asr.NoResponse' }
            @{ Status = 503; ErrorId = 'Asr.NoResponse' }, @{ Status = 504; ErrorId = 'Asr.NoResponse' }
        ) {
            Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { throw (New-AsrWrapperError -Status $Status -Code 'ServiceCode9') }
            $failure = Get-Failure { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId $script:Item }
            $failure.FullyQualifiedErrorId | Should -BeExactly $ErrorId
            $failure.Exception.StatusCode | Should -Be $Status
            $failure.Exception.ServiceErrorCode | Should -BeExactly 'ServiceCode9'
        }

        It 'maps a failure with no status to Asr.NoResponse, and carries no status' {
            Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { throw (New-AsrWrapperError -Status $null) }
            $failure = Get-Failure { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId $script:Item }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
            $failure.Exception.StatusCode | Should -BeNullOrEmpty
        }

        It 'maps ScanDeadlineExceeded to Asr.NoResponse' {
            Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply {
                throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId $script:Item } | Should -Throw -ErrorId 'Asr.NoResponse'
        }

        It 'passes any other error of the wrapper on unchanged' {
            Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply {
                throw [System.Management.Automation.ErrorRecord]::new([ScanAzRestRefused]::new('refused'), 'ScanAzRestRefused', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId $script:Item } | Should -Throw -ErrorId 'ScanAzRestRefused'
        }

        It 'never lets the message or the text of a response reach the typed error or the streams' {
            Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { throw (New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed' -Message 'ERROR: Forbidden({"error":{"message":"body-marker-that-must-not-travel vm-secret"}})') }
            $streams = @(& { try { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId $script:Item } catch { $caught = $_; $caught.Exception.Message; $caught.Exception.ServiceErrorCode } } *>&1 | ForEach-Object { "$_" })
            ($streams -join "`n") | Should -Not -Match 'body-marker|vm-secret'
        }
    }
}

Describe 'the ids are checked before a path is built from them' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
    }

    It 'refuses the vault id <Label> and makes no call' -ForEach @(
        @{ Label = 'with a line feed after it'; Id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv-1`n" }
        @{ Label = 'of another provider'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.Compute/vaults/rsv-1' }
        @{ Label = 'with a dot segment as the group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/../providers/Microsoft.RecoveryServices/vaults/rsv-1' }
        @{ Label = 'with a subscription that is no GUID'; Id = '/subscriptions/not-a-guid/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv-1' }
        @{ Label = 'with a query string'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv-1?x=1' }
        @{ Label = 'with a trailing slash'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv-1/' }
        @{ Label = 'with a vault name that carries a zero-width space'; Id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv$([char]0x200B)1" }
        @{ Label = 'that is empty'; Id = '' }
        @{ Label = 'that is a host and not an id'; Id = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv-1' }
    ) {
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $Id } | Should -Throw
        $script:World.Calls.Count | Should -Be 0
    }

    It 'accepts the resourceGroups and providers words in any letter case, as the services spell them' {
        $vault = '/subscriptions/00000000-0000-0000-0000-000000000003/RESOURCEGROUPS/rg-vault-test/PROVIDERS/microsoft.recoveryservices/VAULTS/rsv-test-01'
        { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $vault) } | Should -Not -Throw
    }

    It 'refuses an item that belongs to another vault, an id of another shape and a migration item, and makes no call' {
        $vault = Get-AsrTestId -Kind 'vault'
        $other = (Get-AsrTestId -Kind 'item').Replace('rsv-test-01', 'rsv-test-02')
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $vault -ItemId $other } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $vault -ItemId ($vault + '/replicationFabrics/f1') } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $vault -ItemId (Get-AsrTestId -Kind 'migrationItem') } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-AsrRecoveryPoint -Context $script:Context -ItemId (Get-AsrTestId -Kind 'migrationItem') } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    # an item is in a vault when its id starts with the id of the vault and a slash; a vault whose name only starts like the name of the other is another vault.
    It 'refuses an item of the vault <Other>, whose name only starts like the name of the vault, and makes no call' -ForEach @(@{ Other = 'rsv-test-011' }, @{ Other = 'rsv-test-01-x' }, @{ Other = 'rsv-test-01x' }) {
        $item = (Get-AsrTestId -Kind 'item').Replace('rsv-test-01', $Other)
        $item | Should -Not -BeExactly (Get-AsrTestId -Kind 'item')
        { Get-AsrReplicatedItem -Context $script:Context -VaultId (Get-AsrTestId -Kind 'vault') -ItemId $item } | Should -Throw -ExpectedMessage 'The item does not belong to the vault.*'
        $script:World.Calls.Count | Should -Be 0
    }

    # The bounds of the vault pattern, both sides: a name of 2 to 50 characters, a group of 1 to 90.
    It 'accepts a vault id whose <Label>' -ForEach @(
        @{ Label = 'name has 2 characters'; Group = 'rg-v'; Name = 'rs' }, @{ Label = 'name has 50 characters'; Group = 'rg-v'; Name = ('r' * 50) }
        @{ Label = 'group has 1 character'; Group = 'g'; Name = 'rsv-1' }, @{ Label = 'group has 90 characters'; Group = ('g' * 90); Name = 'rsv-1' }
    ) {
        $id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/$Group/providers/Microsoft.RecoveryServices/vaults/$Name"
        @(Get-AsrReplicatedItem -Context $script:Context -VaultId $id).Count | Should -Be 1
        $script:World.Calls.Count | Should -Be 1
    }

    It 'refuses a vault id whose <Label>, and makes no call' -ForEach @(
        @{ Label = 'name has 51 characters'; Group = 'rg-v'; Name = ('r' * 51) }, @{ Label = 'name has 1 character'; Group = 'rg-v'; Name = 'r' }
        @{ Label = 'group has 91 characters'; Group = ('g' * 91); Name = 'rsv-1' }, @{ Label = 'group is empty'; Group = ''; Name = 'rsv-1' }
    ) {
        $id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/$Group/providers/Microsoft.RecoveryServices/vaults/$Name"
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $id } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    # a fabric, a container and an item segment are 1 to 260 characters.
    It 'accepts an item id whose <Part> segment has 260 characters and refuses one of 261, before any call' -ForEach @(@{ Part = 'fabric' }, @{ Part = 'container' }, @{ Part = 'item' }) {
        $build = {
            param($Length)
            $segment = 'x' * $Length
            $fabric = $(if ($Part -ceq 'fabric') { $segment } else { 'f' })
            $container = $(if ($Part -ceq 'container') { $segment } else { 'c' })
            $name = $(if ($Part -ceq 'item') { $segment } else { 'i' })
            (Get-AsrTestId -Kind 'vault') + '/replicationFabrics/' + $fabric + '/replicationProtectionContainers/' + $container + '/replicationProtectedItems/' + $name
        }
        $null = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId (& $build 260))
        $script:World.Calls.Count | Should -Be 1
        { Get-AsrRecoveryPoint -Context $script:Context -ItemId (& $build 261) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 1
    }
}

Describe 'Get-AsrReplicatedItem' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
    }

    It 'reads the item list of the vault with the api-version of the module and returns the one item as an item' {
        $items = @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault)
        $items.Count | Should -Be 1
        $items[0].name | Should -BeExactly 'vm-app-01'
        $call = $script:World.Calls[0]
        $call.Method | Should -BeExactly 'GET'
        $call.Path | Should -BeExactly ($script:Vault + '/replicationProtectedItems')
        $call.Query | Should -BeExactly 'api-version=2026-07-01'
        $call.Uri | Should -BeLike 'https://management.azure.com/subscriptions/*'
    }

    It 'returns nothing for an empty vault' {
        $script:World.State.Pages = @(@{ Items = @(); Next = $null })
        @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault).Count | Should -Be 0
    }

    It 'returns the items of a list of two, of three pages and in the order of the service' {
        $a = New-AsrItemBody -State $script:World.State -Id ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-a')
        $b = New-AsrItemBody -State $script:World.State -Id ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-b')
        $c = New-AsrItemBody -State $script:World.State -Id ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-c')
        $next = { param($n) 'https://management.azure.com' + (Get-AsrTestId -Kind 'vault') + '/replicationProtectedItems?api-version=2026-07-01&$skiptoken=' + $n }
        $script:World.State.Pages = @(@{ Items = @($a); Next = (& $next 1) }, @{ Items = @($b); Next = (& $next 2) }, @{ Items = @($c); Next = $null })
        $names = @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault | ForEach-Object { $_.name })
        $names | Should -Be @('vm-a', 'vm-b', 'vm-c')
        $script:World.Calls.Count | Should -Be 3
    }

    It 'passes the skip token of a next link as a parameter, decoded, and never in the URL' {
        $item = New-AsrItemBody -State $script:World.State -Id (Get-AsrTestId -Kind 'item')
        $link = 'https://management.azure.com' + $script:Vault + '/replicationProtectedItems?api-version=2026-07-01&%24skiptoken=1'
        $script:World.State.Pages = @(@{ Items = @($item); Next = $link }, @{ Items = @(); Next = $null })
        @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault).Count | Should -Be 1
        $second = $script:World.Calls[1]
        $second.Uri | Should -BeExactly ('https://management.azure.com' + $script:Vault + '/replicationProtectedItems?api-version=2026-07-01')
        $second.UriParameter['$skiptoken'] | Should -BeExactly '1'
        $second.Uri | Should -Not -Match '[&%]'
        $script:World.Calls[0].UriParameter | Should -BeNullOrEmpty
        # the wrapper gets exactly Context, Method and Uri, and the next page also the UriParameter; no header, no resource, nothing else.
        @($script:World.Calls[0].BoundKey | Sort-Object) | Should -Be @('Context', 'Method', 'Uri')
        @($second.BoundKey | Sort-Object) | Should -Be @('Context', 'Method', 'Uri', 'UriParameter')
        @($script:World.Calls | ForEach-Object { @($_.Extra).Count } | Sort-Object -Unique) | Should -Be @(0)
    }

    # A read is never turned into a what-if. Under a mock of the wrapper the preference cannot be seen from the other side of the module boundary (a preference is not
    # inherited by a command of another module), so the mutant that drops the line is not visible to a test of behaviour; what a test can pin is that the one line exists, for a GET and for nothing else
    # (see 'the source of the module'), and that a read goes out under -WhatIf (the next test).
    It 'sends the read of the item first when a cleanup runs under -WhatIf: a GET is never suppressed' {
        $script:World.State.Operations = @('TestFailoverCleanup')
        $null = Start-AsrTestFailoverCleanup -Context $script:Context -ItemId (Get-AsrTestId -Kind 'item') -RunId 'dr-20261107-0a1b2c3d' -WhatIf
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET')
    }

    It 'refuses a next link <Label> with Asr.Refused and reads no further page' -ForEach @(
        @{ Label = 'on another host'; Link = 'https://evil.example/subscriptions/x?api-version=2026-07-01&$skiptoken=1' }
        @{ Label = 'with another scheme'; Link = 'http://management.azure.com/x?api-version=2026-07-01&$skiptoken=1' }
        @{ Label = 'with another path'; Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/replicationJobs?api-version=2026-07-01&$skiptoken=1' }
        @{ Label = 'with another api-version'; Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/replicationProtectedItems?api-version=2020-01-01&$skiptoken=1' }
        @{ Label = 'without an api-version'; Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/replicationProtectedItems?$skiptoken=1' }
        @{ Label = 'with a parameter that has no value'; Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/replicationProtectedItems?api-version=2026-07-01&$skiptoken' }
        @{ Label = 'with a repeated parameter'; Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test/providers/Microsoft.RecoveryServices/vaults/rsv-test-01/replicationProtectedItems?api-version=2026-07-01&$skiptoken=1&$skiptoken=2' }
        @{ Label = 'that is not text'; Link = 5 }
    ) {
        $item = New-AsrItemBody -State $script:World.State -Id (Get-AsrTestId -Kind 'item')
        $script:World.State.Pages = @(@{ Items = @($item); Next = $Link }, @{ Items = @($item); Next = $null })
        { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault) } | Should -Throw -ErrorId 'Asr.Refused'
        $script:World.Calls.Count | Should -Be 1
    }

    It 'stops after 50 pages with Asr.Refused when a next link never ends' {
        $item = New-AsrItemBody -State $script:World.State -Id (Get-AsrTestId -Kind 'item')
        $link = 'https://management.azure.com' + $script:Vault + '/replicationProtectedItems?api-version=2026-07-01&$skiptoken=0'
        $script:World.State.Pages = @(@{ Items = @($item); Next = $link })
        { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault) } | Should -Throw -ErrorId 'Asr.Refused'
        $script:World.Calls.Count | Should -Be 50
    }

    It 'reads exactly 50 pages when the last of them has no next link' {
        $item = New-AsrItemBody -State $script:World.State -Id (Get-AsrTestId -Kind 'item')
        $pages = foreach ($index in 0..49) { @{ Items = @($item); Next = $(if ($index -lt 49) { 'https://management.azure.com' + $script:Vault + '/replicationProtectedItems?api-version=2026-07-01&$skiptoken=' + ($index + 1) } else { $null }) } }
        $script:World.State.Pages = @($pages)
        @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault).Count | Should -Be 50
    }

    It 'refuses an answer that is not a list and an empty answer, as Asr.Refused' {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems$' -Reply { @{ value = 'not-a-list' } }
        { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault) } | Should -Throw -ErrorId 'Asr.Refused'
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems$' -Reply { @{ other = 1 } }
        { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault) } | Should -Throw -ErrorId 'Asr.Refused'
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems$' -Reply { $null }
        { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault) } | Should -Throw -ErrorId 'Asr.Refused'
    }

    It 'returns one item by its id, reading that id and no list, and raises Asr.NotFound for a 404' {
        $item = Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId (Get-AsrTestId -Kind 'item')
        $item.name | Should -BeExactly 'vm-app-01'
        $script:World.Calls.Count | Should -Be 1
        $script:World.Calls[0].Path | Should -BeExactly (Get-AsrTestId -Kind 'item')
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { throw (New-AsrWrapperError -Status 404 -Code 'ResourceNotFound') }
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId (Get-AsrTestId -Kind 'item') } | Should -Throw -ErrorId 'Asr.NotFound'
    }

    It 'refuses an empty answer for one item as Asr.Refused' {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { $null }
        { Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault -ItemId (Get-AsrTestId -Kind 'item') } | Should -Throw -ErrorId 'Asr.Refused'
    }

    It 'sends nothing but a GET, even when the caller runs under -WhatIf' {
        $WhatIfPreference = $true
        try { @(Get-AsrReplicatedItem -Context $script:Context -VaultId $script:Vault).Count | Should -Be 1 }
        finally { $WhatIfPreference = $false }
        @($script:World.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }
}

Describe 'ConvertTo-AsrItemSummary' {

    It 'reads every field of an Azure-to-Azure item' {
        $world = New-AsrWorld
        $world.State.Health = 'Warning'
        $world.State.TestFailoverState = 'WaitingForCompletion'
        $world.State.Operations = @('TestFailoverCleanup')
        $world.State.ScenarioName = 'TestFailover'
        $world.State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/' + (Get-AsrTestId -Kind 'job')
        $world.State.ScenarioStart = '2026-11-07T11:00:00Z'
        $item = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (New-AsrItemBody -State $world.State -Id (Get-AsrTestId -Kind 'item')) -Depth 20)
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.Id | Should -BeExactly (Get-AsrTestId -Kind 'item')
        $summary.Name | Should -BeExactly 'vm-app-01'
        $summary.Kind | Should -BeExactly 'a2a'
        $summary.ReplicationHealth | Should -BeExactly 'Warning'
        $summary.ProtectionState | Should -BeExactly 'Protected'
        $summary.TestFailoverState | Should -BeExactly 'WaitingForCompletion'
        $summary.AllowedOperations | Should -Be @('TestFailoverCleanup')
        $summary.ActiveLocation | Should -BeExactly 'Primary'
        $summary.RpoSeconds | Should -Be 30
        $summary.RpoCalculatedUtc | Should -Be ([datetime]::new(2026, 11, 7, 11, 59, 30, [System.DateTimeKind]::Utc))
        $summary.RpoCalculatedUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $summary.LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 7, 11, 59, 55, [System.DateTimeKind]::Utc))
        $summary.CurrentJobName | Should -BeExactly (Get-AsrTestId -Kind 'job')
        $summary.CurrentScenarioName | Should -BeExactly 'TestFailover'
        $summary.CurrentScenarioStartUtc | Should -Be ([datetime]::new(2026, 11, 7, 11, 0, 0, [System.DateTimeKind]::Utc))
        $summary.RecoveryNetworkId | Should -BeLike '*vnet-dr-test'
        $summary.RecoveryResourceGroupId | Should -BeExactly (Get-AsrTestId -Kind 'recovery-group')
        $summary.RecoveryRegion | Should -BeExactly 'eastus'
        $summary.TestMachineName | Should -BeExactly 'vm-app-01-test'
        $summary.SourceResourceGroup | Should -BeExactly 'rg-src-test'
    }

    It 'maps the provider-specific details type <InstanceType> to the kind <Kind>' -ForEach @(
        @{ InstanceType = 'A2A'; Kind = 'a2a' }, @{ InstanceType = 'InMageRcm'; Kind = 'vmware-modernized' }, @{ InstanceType = 'HyperVReplicaAzure'; Kind = 'hyperv' }
        @{ InstanceType = 'InMageAzureV2'; Kind = 'vmware-classic' }, @{ InstanceType = 'a2a'; Kind = 'a2a' }, @{ InstanceType = 'INMAGEAZUREV2'; Kind = 'vmware-classic' }
        @{ InstanceType = 'InMage'; Kind = 'other' }, @{ InstanceType = 'InMageRcmFailback'; Kind = 'other' }, @{ InstanceType = 'VMwareCbt'; Kind = 'other' }
        @{ InstanceType = 'Something'; Kind = 'other' }, @{ InstanceType = ''; Kind = 'other' }
    ) {
        $item = @{ id = (Get-AsrTestId -Kind 'item'); name = 'vm-app-01'; properties = @{ providerSpecificDetails = @{ instanceType = $InstanceType } } }
        (ConvertTo-AsrItemSummary -Item $item).Kind | Should -BeExactly $Kind
    }

    It 'never maps a classic type to a modernized kind, and a look-alike spelling is another type' -ForEach @(
        @{ InstanceType = "InMageAzureV2$([char]0x200B)" }, @{ InstanceType = "A2A$([char]0xAD)" }, @{ InstanceType = ' A2A' }, @{ InstanceType = 'A2A ' }, @{ InstanceType = "InMageRcm`n" }
    ) {
        $item = @{ id = (Get-AsrTestId -Kind 'item'); properties = @{ providerSpecificDetails = @{ instanceType = $InstanceType } } }
        (ConvertTo-AsrItemSummary -Item $item).Kind | Should -BeExactly 'other'
        (ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'InMageAzureV2' } } }).Kind | Should -Not -Be 'vmware-modernized'
    }

    It 'reads an item with no provider-specific details, with no properties and with no members as other with empty fields' {
        foreach ($item in @(@{ id = 'x'; properties = @{} }, @{ id = 'x' }, @{}, [pscustomobject]@{ unrelated = 1 })) {
            $summary = ConvertTo-AsrItemSummary -Item $item
            $summary.Kind | Should -BeExactly 'other'
            $summary.RpoSeconds | Should -BeNullOrEmpty
            $summary.RpoCalculatedUtc | Should -BeNullOrEmpty
            $summary.LastHeartbeatUtc | Should -BeNullOrEmpty
            $summary.CurrentScenarioStartUtc | Should -BeNullOrEmpty
            $summary.CurrentJobName | Should -BeExactly ''
            $summary.RecoveryResourceGroupId | Should -BeExactly ''
            $summary.RecoveryRegion | Should -BeExactly ''
            $summary.RecoveryNetworkId | Should -BeExactly ''
            $summary.TestMachineName | Should -BeExactly ''
            $summary.SourceResourceGroup | Should -BeExactly ''
            $summary.AllowedOperations.Count | Should -Be 0
            ($summary.AllowedOperations -is [string[]]) | Should -BeTrue
        }
    }

    It 'reads no recovery group, region, network, RPO or heartbeat for a kind whose member names are not known, never a guess' -ForEach @(
        @{ InstanceType = 'InMageRcm' }, @{ InstanceType = 'HyperVReplicaAzure' }, @{ InstanceType = 'InMageAzureV2' }, @{ InstanceType = 'Unknown' }
    ) {
        $details = @{ instanceType = $InstanceType; rpoInSeconds = 5; lastRpoCalculatedTime = '2026-11-07T10:00:00Z'; lastHeartbeat = '2026-11-07T10:00:00Z'; recoveryAzureResourceGroupId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-x'; recoveryFabricLocation = 'eastus'; selectedRecoveryAzureNetworkId = 'n'; tfoAzureVMName = 'm'; fabricObjectId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-src/providers/Microsoft.Compute/virtualMachines/vm' }
        $summary = ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ providerSpecificDetails = $details } }
        $summary.RpoSeconds | Should -BeNullOrEmpty
        $summary.RpoCalculatedUtc | Should -BeNullOrEmpty
        $summary.LastHeartbeatUtc | Should -BeNullOrEmpty
        $summary.RecoveryResourceGroupId | Should -BeExactly ''
        $summary.RecoveryRegion | Should -BeExactly ''
        $summary.RecoveryNetworkId | Should -BeExactly ''
        $summary.TestMachineName | Should -BeExactly ''
        $summary.SourceResourceGroup | Should -BeExactly ''
    }

    It 'reads the final segment of currentScenario.jobId, a bare job name and no job' -ForEach @(
        @{ JobId = '/subscriptions/x/resourceGroups/g/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/job-guid-1'; Name = 'job-guid-1' }
        @{ JobId = 'job-guid-2'; Name = 'job-guid-2' }
        @{ JobId = $null; Name = '' }
        @{ JobId = ''; Name = '' }
        @{ JobId = '/a/b/'; Name = '' }
        @{ JobId = 'bad name with spaces'; Name = '' }
        @{ JobId = 5; Name = '' }
    ) {
        $item = @{ id = 'x'; properties = @{ currentScenario = @{ scenarioName = 'TestFailover'; jobId = $JobId; startTime = '2026-11-07T10:00:00Z' } } }
        (ConvertTo-AsrItemSummary -Item $item).CurrentJobName | Should -BeExactly $Name
    }

    It 'reads the scenario of an item that runs nothing: None and the earliest date of the service' {
        $summary = ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ currentScenario = @{ scenarioName = 'None'; jobId = $null; startTime = '1753-01-01T00:00:00Z' } } }
        $summary.CurrentScenarioName | Should -BeExactly 'None'
        $summary.CurrentJobName | Should -BeExactly ''
        $summary.CurrentScenarioStartUtc.Year | Should -Be 1753
    }

    It 'reads the current job of a migration item as its scenario when there is no currentScenario' {
        $item = @{ id = 'x'; properties = @{ currentJob = @{ jobName = 'TestMigrate'; jobId = '/a/replicationJobs/mig-job-1'; startTime = '2026-11-07T10:00:00Z' } } }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.CurrentScenarioName | Should -BeExactly 'TestMigrate'
        $summary.CurrentJobName | Should -BeExactly 'mig-job-1'
    }

    # None is the word that the service writes for no job: the cleanup sample has currentScenario.jobId ending /replicationJobs/None, and the sample of a migration item shows only None as the jobName
    # of its currentJob.
    It 'reads no job name from the job id <Label>: None is no job, whatever the scenario says' -ForEach @(
        @{ Label = 'of the cleanup sample'; JobId = '/subscriptions/x/resourceGroups/g/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/None'; Scenario = 'None' }
        @{ Label = 'of a scenario that is still the cleanup'; JobId = '/subscriptions/x/resourceGroups/g/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/None'; Scenario = 'TestFailoverCleanup' }
        @{ Label = 'that is the bare word'; JobId = 'None'; Scenario = 'TestFailoverCleanup' }
    ) {
        $item = @{ id = 'x'; properties = @{ currentScenario = @{ scenarioName = $Scenario; jobId = $JobId; startTime = '1753-01-01T01:01:01Z' } } }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.CurrentJobName | Should -BeExactly ''
        $summary.CurrentScenarioName | Should -BeExactly $Scenario
    }

    It 'reads no job name from the current job of a migration item whose job id ends in None' {
        $item = @{ id = 'x'; properties = @{ currentJob = @{ jobName = 'None'; jobId = '/a/replicationJobs/None'; startTime = '1753-01-01T01:01:01Z' } } }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.CurrentJobName | Should -BeExactly ''
        $summary.CurrentScenarioName | Should -BeExactly 'None'
    }

    # A documented choice: the samples show one spelling, so only the exact word None is no job. A job that is named none or NONE, or one whose name only holds None, is a job name as before.
    It 'keeps <Name> as a job name: only the exact word None is no job (a documented choice)' -ForEach @(
        @{ Name = 'none' }, @{ Name = 'NONE' }, @{ Name = 'nOne' }, @{ Name = 'None1' }, @{ Name = 'NoneX' }, @{ Name = 'xNone' }, @{ Name = 'None-1' }, @{ Name = 'my.None' }, @{ Name = 'None.' }
    ) {
        foreach ($jobId in @(('/a/b/replicationJobs/' + $Name), $Name)) {
            $item = @{ id = 'x'; properties = @{ currentScenario = @{ scenarioName = 'TestFailover'; jobId = $jobId; startTime = '2026-11-07T10:00:00Z' } } }
            (ConvertTo-AsrItemSummary -Item $item).CurrentJobName | Should -BeExactly $Name
        }
    }

    It 'reads the RPO only from a number: <Label>' -ForEach @(
        @{ Label = 'an integer'; Value = 120; Expect = 120 }, @{ Label = 'a long'; Value = [long]3000000000; Expect = 3000000000 }, @{ Label = 'a fraction'; Value = 1.5; Expect = 1.5 }
        @{ Label = 'zero'; Value = 0; Expect = 0 }, @{ Label = 'a text of digits'; Value = '120'; Expect = $null }, @{ Label = 'a negative number'; Value = -1; Expect = $null }
        @{ Label = 'NaN'; Value = [double]::NaN; Expect = $null }, @{ Label = 'an infinity'; Value = [double]::PositiveInfinity; Expect = $null }
        @{ Label = 'a boolean'; Value = $true; Expect = $null }, @{ Label = 'a list'; Value = @(1, 2); Expect = $null }, @{ Label = 'nothing'; Value = $null; Expect = $null }
    ) {
        $item = @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'A2A'; rpoInSeconds = $Value } } }
        $summary = ConvertTo-AsrItemSummary -Item $item
        if ($null -eq $Expect) { $summary.RpoSeconds | Should -BeNullOrEmpty } else { $summary.RpoSeconds | Should -Be $Expect }
    }

    It 'reads a time only when it is UTC or has a zone: <Label>' -ForEach @(
        @{ Label = 'text with Z'; Value = '2026-11-07T10:00:00Z'; Expect = '2026-11-07T10:00:00Z' }
        @{ Label = 'text with an offset'; Value = '2026-11-07T10:00:00+02:00'; Expect = '2026-11-07T08:00:00Z' }
        @{ Label = 'text with fraction'; Value = '2026-11-07T10:00:00.1234567Z'; Expect = '2026-11-07T10:00:00.1234567Z' }
        @{ Label = 'text with no zone'; Value = '2026-11-07T10:00:00'; Expect = $null }
        @{ Label = 'a date only'; Value = '2026-11-07'; Expect = $null }
        @{ Label = 'not a date'; Value = 'yesterday'; Expect = $null }
        @{ Label = 'a number'; Value = 5; Expect = $null }
    ) {
        $item = @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'A2A'; lastRpoCalculatedTime = $Value } } }
        $summary = ConvertTo-AsrItemSummary -Item $item
        if ($null -eq $Expect) { $summary.RpoCalculatedUtc | Should -BeNullOrEmpty }
        else {
            $summary.RpoCalculatedUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $summary.RpoCalculatedUtc | Should -Be ([datetime]::Parse($Expect, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal))
        }
    }

    It 'converts a [datetime] of the kind Local to UTC and does not read one of unspecified kind' {
        $utc = [datetime]::new(2026, 11, 7, 10, 0, 0, [System.DateTimeKind]::Utc)
        $local = $utc.ToLocalTime()
        $unspecified = [datetime]::SpecifyKind($utc, [System.DateTimeKind]::Unspecified)
        (ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'A2A'; lastHeartbeat = $local } } }).LastHeartbeatUtc | Should -Be $utc
        (ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'A2A'; lastHeartbeat = $utc } } }).LastHeartbeatUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        (ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'A2A'; lastHeartbeat = $unspecified } } }).LastHeartbeatUtc | Should -BeNullOrEmpty
    }

    It 'keeps the list of allowed operations as a list of text: <Label>' -ForEach @(
        @{ Label = 'none'; Value = @(); Count = 0 }, @{ Label = 'one'; Value = @('TestFailover'); Count = 1 }, @{ Label = 'two'; Value = @('TestFailover', 'Failover'); Count = 2 }
        @{ Label = 'a nested list'; Value = @(@('TestFailover'), 'Failover'); Count = 1 }, @{ Label = 'a text and not a list'; Value = 'TestFailover'; Count = 0 }
        @{ Label = 'empty entries'; Value = @('', $null, 'Failover'); Count = 1 }
    ) {
        $summary = ConvertTo-AsrItemSummary -Item @{ id = 'x'; properties = @{ allowedOperations = $Value } }
        ($summary.AllowedOperations -is [string[]]) | Should -BeTrue
        $summary.AllowedOperations.Count | Should -Be $Count
    }

    It 'reads the group of the source machine and nothing else of it' -ForEach @(
        @{ Machine = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-src/providers/Microsoft.Compute/virtualMachines/vm'; Group = 'rg-src' }
        @{ Machine = '/SUBSCRIPTIONS/00000000-0000-0000-0000-000000000003/RESOURCEGROUPS/Rg-Mixed/providers/Microsoft.Compute/virtualMachines/vm'; Group = 'Rg-Mixed' }
        @{ Machine = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/../providers/Microsoft.Compute/virtualMachines/vm'; Group = '' }
        @{ Machine = '/subscriptions/not-a-guid/resourceGroups/rg-src/providers/x/y/z'; Group = '' }
        @{ Machine = 'vm-without-id'; Group = '' }
        @{ Machine = 5; Group = '' }
    ) {
        $item = @{ id = 'x'; properties = @{ providerSpecificDetails = @{ instanceType = 'A2A'; fabricObjectId = $Machine } } }
        (ConvertTo-AsrItemSummary -Item $item).SourceResourceGroup | Should -BeExactly $Group
    }

    It 'reads members written in another letter case, and an object as well as a dictionary' {
        $item = [pscustomobject]@{ ID = 'x1'; Properties = [pscustomobject]@{ ReplicationHealth = 'Critical'; ProviderSpecificDetails = [pscustomobject]@{ InstanceType = 'a2a'; RPOINSECONDS = 7 } } }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.Id | Should -BeExactly 'x1'
        $summary.ReplicationHealth | Should -BeExactly 'Critical'
        $summary.Kind | Should -BeExactly 'a2a'
        $summary.RpoSeconds | Should -Be 7
    }

    It 'returns one summary for each item of a pipeline and refuses a null item' {
        $items = @(@{ id = 'a'; name = 'a' }, @{ id = 'b'; name = 'b' }, @{ id = 'c'; name = 'c' })
        @($items | ConvertTo-AsrItemSummary).Count | Should -Be 3
        (@($items | ConvertTo-AsrItemSummary) | ForEach-Object { $_.Id }) | Should -Be @('a', 'b', 'c')
        { ConvertTo-AsrItemSummary -Item $null } | Should -Throw
    }

    It 'has the members of the contract in this order and adds SourceResourceGroup after them' {
        $names = @((ConvertTo-AsrItemSummary -Item @{ id = 'x' }).PSObject.Properties | ForEach-Object { $_.Name })
        $names | Should -Be @('Id', 'Name', 'Kind', 'ReplicationHealth', 'ProtectionState', 'TestFailoverState', 'AllowedOperations', 'ActiveLocation', 'RpoSeconds', 'RpoCalculatedUtc', 'LastHeartbeatUtc', 'CurrentJobName', 'CurrentScenarioName', 'CurrentScenarioStartUtc', 'RecoveryNetworkId', 'RecoveryResourceGroupId', 'RecoveryRegion', 'TestMachineName', 'SourceResourceGroup')
    }

    # a member is found by its name without regard to letter case, never by a name that holds a zero-width space or a soft hyphen: the member is not there.
    It 'reads no member whose name holds U+<Code>, where the service spells it plain, and reads it in another letter case' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
        $details = @{ instanceType = 'A2A'; rpoInSeconds = 30 }
        $marked = @{ id = (Get-AsrTestId -Kind 'item'); name = 'vm-app-01'; ('prop' + $Mark + 'erties') = @{ protectionState = 'Protected'; replicationHealth = 'Normal'; providerSpecificDetails = $details } }
        $summary = ConvertTo-AsrItemSummary -Item $marked
        $summary.ProtectionState | Should -BeExactly ''
        $summary.ReplicationHealth | Should -BeExactly ''
        $summary.Kind | Should -BeExactly 'other'
        $summary.RpoSeconds | Should -BeNullOrEmpty
        $upper = ConvertTo-AsrItemSummary -Item @{ ID = (Get-AsrTestId -Kind 'item'); NAME = 'vm-app-01'; PROPERTIES = @{ PROTECTIONSTATE = 'Protected'; providerSpecificDetails = @{ INSTANCETYPE = 'A2A'; RPOINSECONDS = 30 } } }
        $upper.ProtectionState | Should -BeExactly 'Protected'
        $upper.Kind | Should -BeExactly 'a2a'
        $upper.RpoSeconds | Should -Be 30
    }
}

Describe 'the items that the Learn pages show' {
    BeforeAll {
        # The samples of the Learn pages for Test Failover, Test Failover Cleanup and Test Migrate, cut to the members that the module reads, with the placeholder GUIDs replaced by the ids of the tests.
        $script:LearnJob = Get-AsrTestId -Kind 'job'
        $script:LearnVault = Get-AsrTestId -Kind 'vault'

        function ConvertTo-LearnItem {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
            param([Parameter(Mandatory)][hashtable]$Properties)
            ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject @{ id = (Get-AsrTestId -Kind 'item'); name = 'vm1'; properties = $Properties } -Depth 20)
        }
    }

    # The 200 sample of Test Failover: the item after the test failover started names the job in currentScenario, allows the cleanup and waits for the user.
    It 'reads the item of the Test Failover sample, and the pending-job proof is true for the job that it names and for no other' {
        $item = ConvertTo-LearnItem -Properties @{
            allowedOperations            = @('TestFailoverCleanup')
            currentScenario              = @{ jobId = "$($script:LearnVault)/replicationJobs/$($script:LearnJob)"; scenarioName = 'TestFailover'; startTime = '2017-04-25T09:57:57.0357829Z' }
            protectionStateDescription   = 'Cleanup test failover pending'
            testFailoverState            = 'WaitingForCompletion'
            testFailoverStateDescription = 'Waiting for user input'
            providerSpecificDetails      = @{ instanceType = 'HyperVReplicaAzure' }
        }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.CurrentScenarioName | Should -BeExactly 'TestFailover'
        $summary.CurrentJobName | Should -BeExactly $script:LearnJob
        $summary.CurrentScenarioStartUtc.ToString('o', [cultureinfo]::InvariantCulture) | Should -BeExactly '2017-04-25T09:57:57.0357829Z'
        $summary.AllowedOperations | Should -Be @('TestFailoverCleanup')
        $summary.TestFailoverState | Should -BeExactly 'WaitingForCompletion'
        foreach ($form in @($summary, $item)) {
            $proof = Test-AsrPendingJob -Item $form -JobId $script:LearnJob
            $proof.Pending | Should -BeTrue
            $proof.JobMatches | Should -BeTrue
            (Test-AsrPendingJob -Item $form -JobId 'another-job').JobMatches | Should -BeFalse
        }
    }

    # The idle item and the item of the cleanup sample: the scenario None, a job that is named None and the earliest date of the service, and no
    # cleanup operation. Such an item has no pending job, and the job named None is no job.
    It 'reads the item of the cleanup sample as an item with no pending job: the scenario None, a job named None, no cleanup operation' {
        $item = ConvertTo-LearnItem -Properties @{
            allowedOperations            = @('PlannedFailover', 'UnplannedFailover', 'DisableProtection', 'TestFailover')
            currentScenario              = @{ jobId = "$($script:LearnVault)/replicationJobs/None"; scenarioName = 'None'; startTime = '1753-01-01T01:01:01Z' }
            protectionState              = 'Protected'
            testFailoverState            = 'MarkedForDeletion'
            testFailoverStateDescription = 'Cleaning up test environment'
        }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.CurrentScenarioName | Should -BeExactly 'None'
        $summary.CurrentJobName | Should -BeExactly ''
        $summary.TestFailoverState | Should -BeExactly 'MarkedForDeletion'
        $summary.AllowedOperations | Should -Not -Contain 'TestFailoverCleanup'
        foreach ($form in @($summary, $item)) {
            (Test-AsrPendingJob -Item $form -JobId $script:LearnJob).Pending | Should -BeFalse
            (Test-AsrPendingJob -Item $form -JobId $script:LearnJob).JobMatches | Should -BeFalse
            (Test-AsrPendingJob -Item $form -JobId 'None').JobMatches | Should -BeFalse
        }
    }

    # A migration item shows currentJob { jobId, jobName, startTime }; the sample of Test Migrate shows only None as the jobName, and TestMigrate and TestMigrateCleanup are documented as
    # allowed operations only. The state and the times of the item below are the test's own.
    It 'reads a migration item: the current job from currentJob, the cleanup from the allowed operations and the state from testMigrateState' {
        $item = ConvertTo-LearnItem -Properties @{
            allowedOperations = @('TestMigrateCleanup', 'DisableMigration')
            testMigrateState  = 'TestMigrationSucceeded'
            currentJob        = @{ jobId = "$($script:LearnVault)/replicationJobs/$($script:LearnJob)"; jobName = 'None'; startTime = '2026-11-07T11:00:00Z' }
        }
        $summary = ConvertTo-AsrItemSummary -Item $item
        $summary.CurrentScenarioName | Should -BeExactly 'None'
        $summary.CurrentJobName | Should -BeExactly $script:LearnJob
        $summary.AllowedOperations | Should -Be @('TestMigrateCleanup', 'DisableMigration')
        $proof = Test-AsrPendingJob -Item $item -JobId $script:LearnJob -Kind migration
        $proof.Pending | Should -BeTrue
        $proof.JobMatches | Should -BeTrue
        $proof.State | Should -BeExactly 'TestMigrationSucceeded'
        (Test-AsrPendingJob -Item $item -JobId $script:LearnJob).Pending | Should -BeFalse
    }
}

Describe 'the provider-specific details that the Learn pages name' {

    # A2AReplicationDetails: all eight members that the module maps exist with these names. The test machine is tfoAzureVMName and not recoveryAzureVMName (the machine of
    # the recovery), and the recovery network is selectedRecoveryAzureNetworkId and not the test network selectedTfoAzureNetworkId.
    It 'maps the eight members of A2AReplicationDetails that Learn lists, with the test machine from tfoAzureVMName and the recovery network from selectedRecoveryAzureNetworkId' {
        $details = @{
            instanceType                   = 'A2A'
            fabricObjectId                 = (Get-AsrTestId -Kind 'source-machine')
            lastHeartbeat                  = '2026-11-07T11:59:55Z'
            lastRpoCalculatedTime          = '2026-11-07T11:59:30Z'
            recoveryAzureResourceGroupId   = (Get-AsrTestId -Kind 'recovery-group')
            recoveryFabricLocation         = 'eastus'
            rpoInSeconds                   = 42
            selectedRecoveryAzureNetworkId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Network/virtualNetworks/vnet-recovery'
            selectedTfoAzureNetworkId      = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Network/virtualNetworks/vnet-test'
            tfoAzureVMName                 = 'vm1-test'
            recoveryAzureVMName            = 'vm1-recovery'
            primaryFabricLocation          = 'westus'
        }
        $summary = ConvertTo-AsrItemSummary -Item @{ id = (Get-AsrTestId -Kind 'item'); properties = @{ providerSpecificDetails = $details } }
        $summary.Kind | Should -BeExactly 'a2a'
        $summary.RpoSeconds | Should -Be 42
        $summary.RpoCalculatedUtc.ToString('o', [cultureinfo]::InvariantCulture) | Should -BeExactly '2026-11-07T11:59:30.0000000Z'
        $summary.LastHeartbeatUtc.ToString('o', [cultureinfo]::InvariantCulture) | Should -BeExactly '2026-11-07T11:59:55.0000000Z'
        $summary.RecoveryResourceGroupId | Should -BeExactly (Get-AsrTestId -Kind 'recovery-group')
        $summary.RecoveryRegion | Should -BeExactly 'eastus'
        $summary.RecoveryNetworkId | Should -BeLike '*vnet-recovery'
        $summary.TestMachineName | Should -BeExactly 'vm1-test'
        $summary.SourceResourceGroup | Should -BeExactly 'rg-src-test'
    }

    # The members that Learn names for the other kinds differ from the Azure-to-Azure ones; the tables below carry some of them. The mapping is not
    # widened: every kind but A2A reads as empty fields, whatever members its details carry, until a live read confirms the member names of the other kinds.
    It 'reads the members that Learn names for <Kind> as empty fields, because only Azure-to-Azure is mapped' -ForEach @(
        @{
            Kind    = 'InMageRcm'
            Details = @{ instanceType = 'InMageRcm'; lastRpoInSeconds = 12; lastRpoCalculatedTime = '2026-11-07T10:00:00Z'; mobilityAgentDetails = @{ lastHeartbeatUtc = '2026-11-07T10:00:00Z' }; targetResourceGroupId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-x'; targetLocation = 'eastus'; targetNetworkId = 'n'; testNetworkId = 't'; targetVmName = 'm' }
        }
        @{
            Kind    = 'HyperVReplicaAzure'
            Details = @{ instanceType = 'HyperVReplicaAzure'; rpoInSeconds = 12; lastRpoCalculatedTime = '2026-11-07T10:00:00Z'; recoveryAzureResourceGroupId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-x'; selectedRecoveryAzureNetworkId = 'n'; recoveryAzureVmName = 'm' }
        }
        @{
            Kind    = 'InMageAzureV2'
            Details = @{ instanceType = 'InMageAzureV2'; rpoInSeconds = 12; lastRpoCalculatedTime = '2026-11-07T10:00:00Z'; lastHeartbeat = '2026-11-07T10:00:00Z'; recoveryAzureResourceGroupId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-x'; selectedRecoveryAzureNetworkId = 'n'; selectedTfoAzureNetworkId = 't'; recoveryAzureVMName = 'm' }
        }
        @{
            Kind    = 'VMwareCbt'
            Details = @{ instanceType = 'VMwareCbt'; lastRecoveryPointReceived = '2026-11-07T10:00:00Z'; targetResourceGroupId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-x'; targetLocation = 'eastus'; targetNetworkId = 'n'; testNetworkId = 't'; targetVmName = 'm' }
        }
    ) {
        $summary = ConvertTo-AsrItemSummary -Item @{ id = (Get-AsrTestId -Kind 'item'); properties = @{ providerSpecificDetails = $Details } }
        $summary.Kind | Should -Not -BeExactly 'a2a'
        $summary.RpoSeconds | Should -BeNullOrEmpty
        $summary.RpoCalculatedUtc | Should -BeNullOrEmpty
        $summary.LastHeartbeatUtc | Should -BeNullOrEmpty
        $summary.RecoveryResourceGroupId | Should -BeExactly ''
        $summary.RecoveryRegion | Should -BeExactly ''
        $summary.RecoveryNetworkId | Should -BeExactly ''
        $summary.TestMachineName | Should -BeExactly ''
        $summary.SourceResourceGroup | Should -BeExactly ''
    }
}

Describe 'Get-AsrRecoveryPoint and Select-AsrRecoveryPoint' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Item = Get-AsrTestId -Kind 'item'
        $point = { param($Name, $Time, $Type) @{ id = "$($script:Item)/recoveryPoints/$Name"; name = $Name; properties = @{ recoveryPointTime = $Time; recoveryPointType = $Type } } }
        $script:World.State.Points = @(
            (& $point 'rp-5' '2026-11-07T11:50:00Z' 'CrashConsistent')
            (& $point 'rp-4' '2026-11-07T11:00:00Z' 'ApplicationConsistent')
            (& $point 'rp-3' '2026-11-07T10:00:00Z' 'CrashConsistent')
            (& $point 'rp-2' '2026-11-07T09:00:00Z' 'ApplicationConsistent')
            (& $point 'rp-1' '2026-11-07T08:00:00Z' 'CrashConsistent')
        )
    }

    It 'lists the points of the item in the order of the service, with the id, the name, the UTC time and the type' {
        $points = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item)
        $points.Count | Should -Be 5
        ($points | ForEach-Object { $_.Name }) | Should -Be @('rp-5', 'rp-4', 'rp-3', 'rp-2', 'rp-1')
        $points[0].Id | Should -BeExactly "$($script:Item)/recoveryPoints/rp-5"
        $points[0].TimeUtc | Should -Be ([datetime]::new(2026, 11, 7, 11, 50, 0, [System.DateTimeKind]::Utc))
        $points[1].Type | Should -BeExactly 'ApplicationConsistent'
        $script:World.Calls[0].Path | Should -BeExactly "$($script:Item)/recoveryPoints"
        $script:World.Calls[0].Query | Should -BeExactly 'api-version=2026-07-01'
    }

    It 'returns nothing for an item with no point, and refuses an answer that is not a list' {
        $script:World.State.Points = @()
        @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item).Count | Should -Be 0
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/recoveryPoints$' -Reply { @{ value = 5 } }
        { @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item) } | Should -Throw -ErrorId 'Asr.Refused'
    }

    It 'maps latest-processed to the first point listed, even when it is crash consistent' {
        $chosen = Select-AsrRecoveryPoint -RecoveryPoint @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item) -Option 'latest-processed'
        $chosen.Name | Should -BeExactly 'rp-5'
        $chosen.Type | Should -BeExactly 'CrashConsistent'
        $chosen.Id | Should -BeExactly "$($script:Item)/recoveryPoints/rp-5"
        $chosen.Option | Should -BeExactly 'latest-processed'
    }

    It 'maps latest to a null id, with a list and with none' {
        $withList = Select-AsrRecoveryPoint -RecoveryPoint @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item) -Option 'latest'
        $withList.Id | Should -BeNullOrEmpty
        $withList.TimeUtc | Should -BeNullOrEmpty
        (Select-AsrRecoveryPoint -RecoveryPoint @() -Option 'latest').Id | Should -BeNullOrEmpty
        (Select-AsrRecoveryPoint -RecoveryPoint $null -Option 'latest').Option | Should -BeExactly 'latest'
    }

    It 'maps latest-app-consistent to the first application-consistent point listed' {
        $chosen = Select-AsrRecoveryPoint -RecoveryPoint @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item) -Option 'latest-app-consistent'
        $chosen.Name | Should -BeExactly 'rp-4'
    }

    It 'maps custom to the newest point at or before the instant, the instant itself included' {
        $points = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item)
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::new(2026, 11, 7, 10, 30, 0, [System.DateTimeKind]::Utc))).Name | Should -BeExactly 'rp-3'
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::new(2026, 11, 7, 10, 0, 0, [System.DateTimeKind]::Utc))).Name | Should -BeExactly 'rp-3'
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::new(2026, 11, 7, 9, 59, 59, [System.DateTimeKind]::Utc))).Name | Should -BeExactly 'rp-2'
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::new(2026, 11, 7, 23, 0, 0, [System.DateTimeKind]::Utc))).Name | Should -BeExactly 'rp-5'
    }

    It 'maps custom from a local instant as the same instant in UTC, and the newest point wins whatever the list order' {
        $points = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item)
        [array]::Reverse($points)
        $local = [datetime]::new(2026, 11, 7, 10, 30, 0, [System.DateTimeKind]::Utc).ToLocalTime()
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At $local).Name | Should -BeExactly 'rp-3'
    }

    It 'raises Asr.NoRecoveryPoint when no point fits the option' {
        $points = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item)
        { Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::new(2026, 11, 7, 7, 0, 0, [System.DateTimeKind]::Utc)) } | Should -Throw -ErrorId 'Asr.NoRecoveryPoint'
        $crashOnly = @($points | Where-Object { $_.Type -eq 'CrashConsistent' })
        { Select-AsrRecoveryPoint -RecoveryPoint $crashOnly -Option 'latest-app-consistent' } | Should -Throw -ErrorId 'Asr.NoRecoveryPoint'
    }

    It 'raises Asr.NoRecoveryPoint for an empty list with <Option>, and only latest answers for an empty list' -ForEach @(
        @{ Option = 'latest-processed' }, @{ Option = 'latest-app-consistent' }, @{ Option = 'custom' }
    ) {
        { Select-AsrRecoveryPoint -RecoveryPoint @() -Option $Option -At ([datetime]::UtcNow) } | Should -Throw -ErrorId 'Asr.NoRecoveryPoint'
        { Select-AsrRecoveryPoint -RecoveryPoint $null -Option $Option -At ([datetime]::UtcNow) } | Should -Throw -ErrorId 'Asr.NoRecoveryPoint'
    }

    It 'needs -At for custom, and refuses an instant of unspecified kind' {
        $points = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item)
        { Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::SpecifyKind([datetime]::UtcNow, [System.DateTimeKind]::Unspecified)) } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'refuses an option that is not one of the four, in another letter case and with an invisible character' -ForEach @(
        @{ Option = 'Latest' }, @{ Option = 'LATEST-PROCESSED' }, @{ Option = 'oldest' }, @{ Option = "latest$([char]0x200B)" }, @{ Option = "custom$([char]0xAD)" }, @{ Option = '' }
    ) {
        $points = @(Get-AsrRecoveryPoint -Context $script:Context -ItemId $script:Item)
        { Select-AsrRecoveryPoint -RecoveryPoint $points -Option $Option -At ([datetime]::UtcNow) } | Should -Throw
    }

    # a point type is the application-consistent type when it is the same characters; a zero-width space or a soft hyphen makes it another type.
    It 'does not read the type ApplicationConsistent with U+<Code> in it as the application-consistent type' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
        $points = @([pscustomobject]@{ Id = 'a'; Name = 'a'; TimeUtc = [datetime]::new(2026, 11, 7, 9, 0, 0, [System.DateTimeKind]::Utc); Type = ('Application' + $Mark + 'Consistent') }, [pscustomobject]@{ Id = 'b'; Name = 'b'; TimeUtc = [datetime]::new(2026, 11, 7, 8, 0, 0, [System.DateTimeKind]::Utc); Type = ('ApplicationConsistent' + $Mark) })
        { Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'latest-app-consistent' } | Should -Throw -ErrorId 'Asr.NoRecoveryPoint'
    }

    It 'reads the type ApplicationConsistent in another letter case as the application-consistent type' {
        $points = @([pscustomobject]@{ Id = 'a'; Name = 'a'; TimeUtc = [datetime]::new(2026, 11, 7, 9, 0, 0, [System.DateTimeKind]::Utc); Type = 'applicationconsistent' })
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'latest-app-consistent').Name | Should -BeExactly 'a'
    }

    It 'skips a point with no readable time when it looks for the newest at or before an instant' {
        $points = @(
            [pscustomobject]@{ Id = 'a'; Name = 'a'; TimeUtc = $null; Type = 'CrashConsistent' }
            [pscustomobject]@{ Id = 'b'; Name = 'b'; TimeUtc = [datetime]::new(2026, 11, 7, 9, 0, 0, [System.DateTimeKind]::Utc); Type = 'CrashConsistent' }
        )
        (Select-AsrRecoveryPoint -RecoveryPoint $points -Option 'custom' -At ([datetime]::new(2026, 11, 7, 10, 0, 0, [System.DateTimeKind]::Utc))).Name | Should -BeExactly 'b'
    }
}

Describe 'Get-AsrJob' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:JobName = Get-AsrTestId -Kind 'job'
        $script:JobId = "$($script:Vault)/replicationJobs/$($script:JobName)"
        $script:World.State.Jobs[$script:JobName] = @{
            id         = $script:JobId
            name       = $script:JobName
            properties = @{
                scenarioName       = 'TestFailover'
                state              = 'Succeeded'
                stateDescription   = 'Completed'
                startTime          = '2026-11-07T11:00:00Z'
                endTime            = '2026-11-07T11:12:30Z'
                errors             = @(
                    @{ serviceErrorDetails = @{ code = 'EC-1'; message = 'text that must not travel' }; errorLevel = 'Error' }
                    @{ providerErrorDetails = @{ errorCode = 151105; errorMessage = 'text' }; errorLevel = 'Warning' }
                    @{ serviceErrorDetails = @{ code = 'EC-3' }; providerErrorDetails = @{ errorCode = 151106 }; errorLevel = 'Error' }
                )
                customDetails      = @{ instanceType = 'TestFailoverJobDetails'; protectedItemDetails = @(@{ name = 'x'; testVmName = 'vm-app-01-test'; recoveryPointId = 'rp-id-1'; recoveryPointTime = '2026-11-07T10:55:00Z' }) }
            }
        }
    }

    It 'reads a job by its name and a vault, and by its full id alone, and returns the same facts' {
        $byName = Get-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault
        $byId = Get-AsrJob -Context $script:Context -JobId $script:JobId
        $byName.Id | Should -BeExactly $script:JobName
        $byId.Id | Should -BeExactly $script:JobName
        $byName.State | Should -BeExactly 'Succeeded'
        $byName.StateDescription | Should -BeExactly 'Completed'
        $byName.StartUtc | Should -Be ([datetime]::new(2026, 11, 7, 11, 0, 0, [System.DateTimeKind]::Utc))
        $byName.EndUtc | Should -Be ([datetime]::new(2026, 11, 7, 11, 12, 30, [System.DateTimeKind]::Utc))
        $byName.ScenarioName | Should -BeExactly 'TestFailover'
        $byName.TestVmName | Should -BeExactly 'vm-app-01-test'
        $byName.RecoveryPointId | Should -BeExactly 'rp-id-1'
        $byName.RecoveryPointTimeUtc | Should -Be ([datetime]::new(2026, 11, 7, 10, 55, 0, [System.DateTimeKind]::Utc))
        $script:World.Calls[0].Path | Should -BeExactly $script:JobId
        $script:World.Calls[0].Query | Should -BeExactly 'api-version=2026-07-01'
        $script:World.Calls[1].Path | Should -BeExactly $script:JobId
    }

    # Learn gives serviceErrorDetails.code as a string and providerErrorDetails.errorCode as an integer (int32). Each is kept in its own member,
    # the one as a string and the other as an integer, and neither is turned into the other.
    It 'keeps the service code, the provider code and the level of each error, and never a message' {
        $job = Get-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault
        @($job.Errors).Count | Should -Be 3
        @($job.Errors[0].PSObject.Properties.Name) | Should -Be @('Code', 'Level', 'ProviderErrorCode')
        $job.Errors[0].Code | Should -BeExactly 'EC-1'
        $job.Errors[0].Level | Should -BeExactly 'Error'
        $job.Errors[0].ProviderErrorCode | Should -BeNullOrEmpty
        $job.Errors[1].Code | Should -BeExactly ''
        $job.Errors[1].ProviderErrorCode | Should -Be 151105
        $job.Errors[1].ProviderErrorCode | Should -BeOfType ([int])
        $job.Errors[1].Level | Should -BeExactly 'Warning'
        $job.Errors[2].Code | Should -BeExactly 'EC-3'
        $job.Errors[2].ProviderErrorCode | Should -Be 151106
        ($job.Errors | ConvertTo-Json -Compress) | Should -Not -Match 'must not travel|text'
    }

    It 'reads the provider error code as a whole number only, and the service code as a text only: <Label>' -ForEach @(
        @{ Label = 'a provider code that is a text'; Entry = @{ providerErrorDetails = @{ errorCode = '151105' } }; Code = ''; Provider = '<none>' }
        @{ Label = 'a provider code with a fraction'; Entry = @{ providerErrorDetails = @{ errorCode = 1.5 } }; Code = ''; Provider = '<none>' }
        @{ Label = 'a provider code above the range of an int32'; Entry = @{ providerErrorDetails = @{ errorCode = 3000000000 } }; Code = ''; Provider = '<none>' }
        @{ Label = 'a provider code that is a negative whole number'; Entry = @{ providerErrorDetails = @{ errorCode = -1 } }; Code = ''; Provider = '-1' }
        @{ Label = 'a provider code of zero'; Entry = @{ providerErrorDetails = @{ errorCode = 0 } }; Code = ''; Provider = '0' }
        @{ Label = 'a provider code that is a whole number written with a fraction of zero'; Entry = @{ providerErrorDetails = @{ errorCode = 151105.0 } }; Code = ''; Provider = '151105' }
        @{ Label = 'a service code that is a number'; Entry = @{ serviceErrorDetails = @{ code = 5 } }; Code = ''; Provider = '<none>' }
        @{ Label = 'a service code and a provider code that disagree'; Entry = @{ serviceErrorDetails = @{ code = 'EC-9' }; providerErrorDetails = @{ errorCode = 12 } }; Code = 'EC-9'; Provider = '12' }
        @{ Label = 'a provider error with no code'; Entry = @{ providerErrorDetails = @{ errorId = 'x' } }; Code = ''; Provider = '<none>' }
    ) {
        $script:World.State.Jobs[$script:JobName] = @{ id = $script:JobId; name = $script:JobName; properties = @{ state = 'Failed'; errors = @($Entry) } }
        $job = Get-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault
        @($job.Errors).Count | Should -Be 1
        $job.Errors[0].Code | Should -BeExactly $Code
        if ($Provider -ceq '<none>') { $job.Errors[0].ProviderErrorCode | Should -BeNullOrEmpty }
        else {
            $job.Errors[0].ProviderErrorCode | Should -BeOfType ([int])
            $job.Errors[0].ProviderErrorCode | Should -Be ([int]$Provider)
        }
    }

    It 'reads a job that has no errors, no custom details and no times as empty facts' {
        $script:World.State.Jobs[$script:JobName] = @{ id = $script:JobId; name = $script:JobName; properties = @{ state = 'InProgress' } }
        $job = Get-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault
        $job.State | Should -BeExactly 'InProgress'
        @($job.Errors).Count | Should -Be 0
        $job.StartUtc | Should -BeNullOrEmpty
        $job.EndUtc | Should -BeNullOrEmpty
        $job.TestVmName | Should -BeExactly ''
        $job.RecoveryPointId | Should -BeExactly ''
        $job.RecoveryPointTimeUtc | Should -BeNullOrEmpty
    }

    It 'needs a vault for a bare name, and refuses a vault that is not the one of the job id' {
        { Get-AsrJob -Context $script:Context -JobId $script:JobName } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-AsrJob -Context $script:Context -JobId $script:JobId -VaultId ($script:Vault.Replace('rsv-test-01', 'rsv-test-02')) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses a job id that is neither a name nor a job id <Label>' -ForEach @(
        @{ Label = 'with a slash'; JobId = 'a/b' }, @{ Label = 'with a space'; JobId = 'job name' }, @{ Label = 'with a query'; JobId = 'job?x=1' }
        @{ Label = 'with a line feed'; JobId = "job`n" }, @{ Label = 'of dots'; JobId = '..' }, @{ Label = 'with an invisible character'; JobId = "job$([char]0x200B)1" }
    ) {
        { Get-AsrJob -Context $script:Context -JobId $JobId -VaultId (Get-AsrTestId -Kind 'vault') } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    # A full job id whose name has 100 characters is read, and one whose name has 101 characters is refused before any call
    # (the id pattern and the name pattern are two checks of the same bound: the id pattern alone decides whether a full id is read as an id).
    It 'reads a full job id whose name has 100 characters and refuses one of 101 characters before any call' {
        $name = 'j' + ('a' * 99)
        $script:World.State.Jobs[$name] = @{ id = 'x'; name = $name; properties = @{ state = 'Succeeded' } }
        (Get-AsrJob -Context $script:Context -JobId ($script:Vault + '/replicationJobs/' + $name)).State | Should -BeExactly 'Succeeded'
        $before = $script:World.Calls.Count
        { Get-AsrJob -Context $script:Context -JobId ($script:Vault + '/replicationJobs/' + $name + 'a') } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be $before
    }

    It 'raises Asr.NotFound for a job that does not exist and Asr.Refused for an empty answer' {
        { Get-AsrJob -Context $script:Context -JobId 'unknown-job' -VaultId $script:Vault } | Should -Throw -ErrorId 'Asr.NotFound'
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationJobs/[^/]+$' -Reply { $null }
        { Get-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault } | Should -Throw -ErrorId 'Asr.Refused'
    }
}

Describe 'Wait-AsrJob on the injected clock' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Clock = New-AsrFakeClock
        Install-AsrFakeClock -Clock $script:Clock
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:JobName = Get-AsrTestId -Kind 'job'
        $script:SetState = { param($Word) $script:World.State.Jobs[$script:JobName] = @{ id = 'x'; name = $script:JobName; properties = @{ state = $Word; scenarioName = 'TestFailover' } } }
        $script:Reads = { @($script:World.Calls | Where-Object { $_.Path -like '*/replicationJobs/*' }).Count }
        $script:Wait = { param($Minutes, $Poll, $Deadline) $arguments = @{ Context = $script:Context; JobId = $script:JobName; VaultId = $script:Vault; TimeoutMinutes = $Minutes; PollSeconds = $Poll }; if ($null -ne $Deadline) { $arguments['DeadlineUtc'] = $Deadline }; Wait-AsrJob @arguments }
    }

    It 'returns the job at once when it has succeeded: one read, no sleep' {
        & $script:SetState 'Succeeded'
        $job = & $script:Wait 60 30 $null
        $job.State | Should -BeExactly 'Succeeded'
        (& $script:Reads) | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'polls while the job is NotStarted or InProgress and returns when it succeeds, sleeping the poll interval between reads' {
        $script:World.State.Jobs[$script:JobName] = {
            $script:Count = $script:Count + 1
            $word = $(if ($script:Count -le 1) { 'NotStarted' } elseif ($script:Count -le 3) { 'InProgress' } else { 'Succeeded' })
            @{ id = 'x'; name = 'x'; properties = @{ state = $word } }
        }
        $script:Count = 0
        $job = & $script:Wait 60 30 $null
        $job.State | Should -BeExactly 'Succeeded'
        (& $script:Reads) | Should -Be 4
        $script:Clock.Sleeps | Should -Be @(30, 30, 30)
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 90
    }

    It 'returns a job that succeeded in the last second before the timeout instead of a timeout' {
        $script:World.State.Jobs[$script:JobName] = {
            $word = $(if (($script:Clock.Now - $script:Clock.Start).TotalSeconds -ge 60) { 'Succeeded' } else { 'InProgress' })
            @{ id = 'x'; name = 'x'; properties = @{ state = $word } }
        }
        (& $script:Wait 1 20 $null).State | Should -BeExactly 'Succeeded'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 60
    }

    It 'ends at the timeout and not before it, with Asr.JobTimeout, the job name, the state and the seconds waited' {
        & $script:SetState 'InProgress'
        $failure = Get-Failure { & $script:Wait 2 25 $null }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobTimeout'
        $failure.Exception.JobName | Should -BeExactly $script:JobName
        $failure.Exception.JobState | Should -BeExactly 'InProgress'
        $failure.Exception.SecondsWaited | Should -Be 120
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 120
        (& $script:Reads) | Should -Be 6
        $script:Clock.Sleeps[-1] | Should -Be 20
    }

    It 'ends at the deadline when it is earlier than the timeout, on the second and not before it' {
        & $script:SetState 'InProgress'
        $deadline = $script:Clock.Start.AddSeconds(30)
        { & $script:Wait 60 5 $deadline } | Should -Throw -ErrorId 'Asr.JobTimeout'
        $script:Clock.Now | Should -Be $deadline
        (& $script:Reads) | Should -Be 7
    }

    It 'ends at the timeout when the deadline is later than it' {
        & $script:SetState 'InProgress'
        { & $script:Wait 1 10 ($script:Clock.Start.AddHours(5)) } | Should -Throw -ErrorId 'Asr.JobTimeout'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 60
    }

    It 'cuts the last sleep to a fraction of a second and does not round it up to a whole second' {
        & $script:SetState 'InProgress'
        $deadline = $script:Clock.Start.AddSeconds(0.64)
        { & $script:Wait 60 30 $deadline } | Should -Throw -ErrorId 'Asr.JobTimeout'
        $script:Clock.Sleeps.Count | Should -Be 1
        $script:Clock.Sleeps[0] | Should -BeLessThan 0.65
        $script:Clock.Sleeps[0] | Should -BeGreaterThan 0.63
        $script:Clock.Now | Should -Be $deadline
    }

    It 'accepts a fraction of a second as the poll interval' {
        & $script:SetState 'InProgress'
        $deadline = $script:Clock.Start.AddSeconds(1)
        { & $script:Wait 60 0.25 $deadline } | Should -Throw -ErrorId 'Asr.JobTimeout'
        $script:Clock.Sleeps | Should -Be @(0.25, 0.25, 0.25, 0.25)
    }

    It 'handles a deadline years away and the end of time without an overflow, and ends at the timeout' {
        & $script:SetState 'InProgress'
        { & $script:Wait 1 30 $script:Clock.Start.AddYears(100) } | Should -Throw -ErrorId 'Asr.JobTimeout'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 60
        $script:Clock.Now = $script:Clock.Start
        $script:Clock.Sleeps.Clear()
        { & $script:Wait 1 30 ([datetime]::MaxValue) } | Should -Throw -ErrorId 'Asr.JobTimeout'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 60
    }

    It 'reads a deadline that has passed already once, and reports the timeout without a sleep' {
        & $script:SetState 'InProgress'
        { & $script:Wait 60 30 ($script:Clock.Start.AddSeconds(-5)) } | Should -Throw -ErrorId 'Asr.JobTimeout'
        (& $script:Reads) | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'reports a job that has succeeded although the deadline has passed as a success' {
        & $script:SetState 'Succeeded'
        (& $script:Wait 60 30 ($script:Clock.Start.AddSeconds(-5))).State | Should -BeExactly 'Succeeded'
    }

    It 'treats a deadline of unspecified kind as UTC' {
        & $script:SetState 'InProgress'
        $deadline = [datetime]::SpecifyKind($script:Clock.Start.AddSeconds(40), [System.DateTimeKind]::Unspecified)
        { & $script:Wait 60 10 $deadline } | Should -Throw -ErrorId 'Asr.JobTimeout'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 40
    }

    # The upper bounds of the timeout (10080 minutes, a week) and of the poll interval (3600 seconds); one more of either fails the validation before any read.
    It 'accepts <Label> and refuses the next one before any read' -ForEach @(
        @{ Label = 'a timeout of 10080 minutes'; Minutes = 10080; Poll = 30; Accepted = $true }, @{ Label = 'a timeout of 10081 minutes'; Minutes = 10081; Poll = 30; Accepted = $false }
        @{ Label = 'a poll interval of 3600 seconds'; Minutes = 60; Poll = 3600; Accepted = $true }, @{ Label = 'a poll interval of 3601 seconds'; Minutes = 60; Poll = 3601; Accepted = $false }
        @{ Label = 'a timeout of 0 minutes'; Minutes = 0; Poll = 30; Accepted = $false }, @{ Label = 'a poll interval of 0 seconds'; Minutes = 60; Poll = 0; Accepted = $false }
    ) {
        & $script:SetState 'Succeeded'
        if ($Accepted) { (& $script:Wait $Minutes $Poll $null).State | Should -BeExactly 'Succeeded' }
        else {
            { & $script:Wait $Minutes $Poll $null } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
            (& $script:Reads) | Should -Be 0
        }
    }

    # Learn lists the states of a job as NotStarted, InProgress, Succeeded, Failed, Cancelled, Suspended or Other, and a sample shows
    # Cancelling, so the list is not closed. The rule of this function: NotStarted, InProgress and Cancelling are polled; Succeeded is the success; Failed and Cancelled are failures;
    # Suspended, Other and every state that the list does not hold are neither: the wait stops at once and returns the job with its State and StateDescription, and the caller, who knows its
    # scenario, decides (a test failover job waits in Suspended with WaitingForStopTestFailover).
    It 'polls the state <State> and returns the job when it then succeeds' -ForEach @(@{ State = 'NotStarted' }, @{ State = 'InProgress' }, @{ State = 'Cancelling' }, @{ State = 'INPROGRESS' }, @{ State = 'cancelling' }) {
        $script:Polled = $State
        $script:Count = 0
        $script:World.State.Jobs[$script:JobName] = {
            $script:Count = $script:Count + 1
            $word = $(if ($script:Count -le 2) { $script:Polled } else { 'Succeeded' })
            @{ id = 'x'; name = 'x'; properties = @{ state = $word } }
        }
        (& $script:Wait 60 30 $null).State | Should -BeExactly 'Succeeded'
        (& $script:Reads) | Should -Be 3
        $script:Clock.Sleeps | Should -Be @(30, 30)
    }

    It 'raises Asr.JobFailed for the state <State> and records it on the error: the function classes it as a failure' -ForEach @(
        @{ State = 'Failed' }, @{ State = 'Cancelled' }, @{ State = 'failed' }, @{ State = 'CANCELLED' }
    ) {
        & $script:SetState $State
        $failure = Get-Failure { & $script:Wait 60 30 $null }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobFailed'
        $failure.Exception.JobState | Should -BeExactly $State
        $failure.Exception.JobName | Should -BeExactly $script:JobName
        $script:Clock.Sleeps.Count | Should -Be 0
        (& $script:Reads) | Should -Be 1
    }

    It 'returns the job at once for the state <State>, which is neither a success nor a failure, with its state and its description: one read, no sleep, no error' -ForEach @(
        @{ State = 'Suspended'; Description = 'WaitingForStopTestFailover' }
        @{ State = 'Other'; Description = 'AnythingElse' }
        @{ State = 'CompletedWithInformation'; Description = '' }
        @{ State = 'Canceled'; Description = '' }
        @{ State = 'Unheard'; Description = 'x' }
        @{ State = 'Succeeded!'; Description = '' }
        @{ State = "Succeeded$([char]0x200B)"; Description = '' }
        @{ State = 'a b'; Description = '' }
        @{ State = ''; Description = '' }
    ) {
        $script:World.State.Jobs[$script:JobName] = @{ id = 'x'; name = $script:JobName; properties = @{ state = $State; stateDescription = $Description; scenarioName = 'TestFailover' } }
        $job = & $script:Wait 60 30 $null
        [string]::Equals($job.State, $State, [System.StringComparison]::Ordinal) | Should -BeTrue
        $job.StateDescription | Should -BeExactly $Description
        [string]::Equals($job.State, 'Succeeded', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeFalse
        (& $script:Reads) | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    # -RequireSuccess raises Asr.JobNeedsAttention unless the State of the job is Succeeded when the wait ends. The default stays "return at once" for Suspended, because a test
    # failover job is legitimately Suspended with WaitingForStopTestFailover while its test machine is up and only completes after the cleanup. Failed and Cancelled stay Asr.JobFailed, a wait that never
    # settles stays Asr.JobTimeout.
    It 'is a switch of the function, off by default' {
        $parameter = (Get-Command -Name Wait-AsrJob -Module AsrReplication).Parameters['RequireSuccess']
        $parameter | Should -Not -BeNullOrEmpty
        $parameter.SwitchParameter | Should -BeTrue
        $parameter.Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeFalse
    }

    It 'with -RequireSuccess returns the job that has succeeded, as it does without the switch: <State>' -ForEach @(@{ State = 'Succeeded' }, @{ State = 'succeeded' }, @{ State = 'SUCCEEDED' }) {
        & $script:SetState $State
        $job = Wait-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault -TimeoutMinutes 60 -PollSeconds 30 -RequireSuccess
        [string]::Equals($job.State, $State, [System.StringComparison]::Ordinal) | Should -BeTrue
        (& $script:Reads) | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'with -RequireSuccess raises Asr.JobNeedsAttention for the state <Label>, with the job name and the state it saw' -ForEach @(
        @{ Label = 'Suspended'; State = 'Suspended'; Shown = 'Suspended' }
        @{ Label = 'Other'; State = 'Other'; Shown = 'Other' }
        @{ Label = 'CompletedWithInformation'; State = 'CompletedWithInformation'; Shown = 'CompletedWithInformation' }
        @{ Label = 'Canceled (one l)'; State = 'Canceled'; Shown = 'Canceled' }
        @{ Label = 'a state that Learn does not list'; State = 'Unheard'; Shown = 'Unheard' }
        @{ Label = 'a state of 40 letters'; State = ('S' * 40); Shown = ('S' * 40) }
        @{ Label = 'a state of 41 letters, which is not shown'; State = ('S' * 41); Shown = '?' }
        @{ Label = 'Succeeded with a bang, which is not shown'; State = 'Succeeded!'; Shown = '?' }
        @{ Label = 'Succeeded with a zero-width space, which is not shown'; State = "Succeeded$([char]0x200B)"; Shown = '?' }
        @{ Label = 'a state with a space, which is not shown'; State = 'a b'; Shown = '?' }
        @{ Label = 'an empty state, which is not shown'; State = ''; Shown = '?' }
    ) {
        $script:World.State.Jobs[$script:JobName] = @{ id = 'x'; name = $script:JobName; properties = @{ state = $State; stateDescription = 'WaitingForStopTestFailover'; scenarioName = 'TestFailover' } }
        $failure = Get-Failure { Wait-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault -TimeoutMinutes 60 -PollSeconds 30 -RequireSuccess }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobNeedsAttention'
        $failure.Exception.JobName | Should -BeExactly $script:JobName
        $failure.Exception.JobState | Should -BeExactly $Shown
        $failure.Exception.Message | Should -Not -Match 'WaitingForStop'
        (& $script:Reads) | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'with -RequireSuccess polls like the default and raises Asr.JobNeedsAttention at the read that shows Suspended' {
        $script:Count = 0
        $script:World.State.Jobs[$script:JobName] = {
            $script:Count = $script:Count + 1
            $word = $(if ($script:Count -le 2) { 'InProgress' } else { 'Suspended' })
            @{ id = 'x'; name = 'x'; properties = @{ state = $word; scenarioName = 'TestFailover' } }
        }
        $failure = Get-Failure { Wait-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault -TimeoutMinutes 60 -PollSeconds 30 -RequireSuccess }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobNeedsAttention'
        $failure.Exception.JobState | Should -BeExactly 'Suspended'
        (& $script:Reads) | Should -Be 3
        $script:Clock.Sleeps | Should -Be @(30, 30)
    }

    It 'with -RequireSuccess still raises Asr.JobFailed for the state <State>, never Asr.JobNeedsAttention' -ForEach @(@{ State = 'Failed' }, @{ State = 'Cancelled' }) {
        & $script:SetState $State
        $failure = Get-Failure { Wait-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault -TimeoutMinutes 60 -PollSeconds 30 -RequireSuccess }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobFailed'
        $failure.Exception.JobState | Should -BeExactly $State
    }

    It 'with -RequireSuccess still ends a wait that never settles at the bound, with Asr.JobTimeout' {
        & $script:SetState 'InProgress'
        $failure = Get-Failure { Wait-AsrJob -Context $script:Context -JobId $script:JobName -VaultId $script:Vault -TimeoutMinutes 1 -PollSeconds 30 -RequireSuccess }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobTimeout'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 60
    }

    It 'without the switch still returns the Suspended job of a test failover at once, so the cleanup that completes it can run' {
        $script:World.State.Jobs[$script:JobName] = @{ id = 'x'; name = $script:JobName; properties = @{ state = 'Suspended'; stateDescription = 'WaitingForStopTestFailover'; scenarioName = 'TestFailover' } }
        $job = & $script:Wait 60 30 $null
        $job.State | Should -BeExactly 'Suspended'
        $job.StateDescription | Should -BeExactly 'WaitingForStopTestFailover'
    }

    It 'returns a test failover job that turns Suspended while it is polled, at the read that shows it, with the test machine of its details' {
        $script:Count = 0
        $script:World.State.Jobs[$script:JobName] = {
            $script:Count = $script:Count + 1
            if ($script:Count -le 2) { return @{ id = 'x'; name = 'x'; properties = @{ state = 'InProgress'; scenarioName = 'TestFailover' } } }
            @{ id = 'x'; name = 'x'; properties = @{ state = 'Suspended'; stateDescription = 'WaitingForStopTestFailover'; scenarioName = 'TestFailover'; customDetails = @{ instanceType = 'TestFailoverJobDetails'; testFailoverStatus = 'Completed'; protectedItemDetails = @(@{ name = 'f8491e4f'; testVmName = 'vm1-test' }) }; errors = @() } }
        }
        $job = & $script:Wait 60 30 $null
        $job.State | Should -BeExactly 'Suspended'
        $job.StateDescription | Should -BeExactly 'WaitingForStopTestFailover'
        $job.ScenarioName | Should -BeExactly 'TestFailover'
        $job.TestVmName | Should -BeExactly 'vm1-test'
        (& $script:Reads) | Should -Be 3
        $script:Clock.Sleeps | Should -Be @(30, 30)
    }

    It 'accepts the states in another letter case' -ForEach @(@{ State = 'succeeded' }, @{ State = 'SUCCEEDED' }) {
        & $script:SetState $State
        (& $script:Wait 60 30 $null).Id | Should -BeExactly $script:JobName
    }

    It 'goes on when a read gets no answer, and returns when the job then succeeds' {
        $script:Count = 0
        $script:World.State.Jobs[$script:JobName] = {
            $script:Count = $script:Count + 1
            if ($script:Count -le 2) { throw (New-AsrWrapperError -Status 503 -Code 'ServiceUnavailable') }
            @{ id = 'x'; name = 'x'; properties = @{ state = 'Succeeded' } }
        }
        (& $script:Wait 60 15 $null).State | Should -BeExactly 'Succeeded'
        (& $script:Reads) | Should -Be 3
        $script:Clock.Sleeps | Should -Be @(15, 15)
    }

    It 'ends a wait whose reads never get an answer at the bound, with Asr.JobTimeout' {
        $script:World.State.Jobs[$script:JobName] = { throw (New-AsrWrapperError -Status $null) }
        $failure = Get-Failure { & $script:Wait 1 30 $null }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobTimeout'
        $failure.Exception.JobState | Should -BeNullOrEmpty
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 60
    }

    It 'passes every other error of a read on at once: <Status> is <ErrorId>' -ForEach @(
        @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }, @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 400; ErrorId = 'Asr.Refused' }
    ) {
        $record = New-AsrWrapperError -Status $Status -Code 'x'
        $script:World.State.Jobs[$script:JobName] = { throw $record }.GetNewClosure()
        { & $script:Wait 60 30 $null } | Should -Throw -ErrorId $ErrorId
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'waits for a job named by its full id without a vault' {
        & $script:SetState 'Succeeded'
        (Wait-AsrJob -Context $script:Context -JobId "$($script:Vault)/replicationJobs/$($script:JobName)" -TimeoutMinutes 5 -PollSeconds 5).State | Should -BeExactly 'Succeeded'
    }

    It 'refuses a timeout or a poll interval outside its range, before any read' -ForEach @(
        @{ Minutes = 0; Poll = 5 }, @{ Minutes = -1; Poll = 5 }, @{ Minutes = 20000; Poll = 5 }, @{ Minutes = 5; Poll = 0 }, @{ Minutes = 5; Poll = -1 }, @{ Minutes = 5; Poll = 4000 }
    ) {
        { & $script:Wait $Minutes $Poll $null } | Should -Throw
        $script:World.Calls.Count | Should -Be 0
    }

    It 'stops a loop that never sleeps: the fake clock throws instead of the run hanging' {
        $script:Clock.MaxReads = 50
        Mock -CommandName Start-AsrSleep -ModuleName AsrReplication -MockWith { }
        & $script:SetState 'InProgress'
        $failure = Get-Failure { & $script:Wait 60 30 $null }
        $failure.Exception.Message | Should -BeLike '*never sleeps*'
    }
}

Describe 'the cleanup budget' {

    It 'exports the wait bound and the margin as constants of 420 and 120 seconds that no scope can give another value' {
        $AsrCleanupWaitSeconds | Should -Be 420
        $AsrCleanupMarginSeconds | Should -Be 120
        { Set-Variable -Name AsrCleanupWaitSeconds -Value 1 -Scope Global -ErrorAction Stop } | Should -Throw
        { Set-Variable -Name AsrCleanupMarginSeconds -Value 1 -Scope Global -ErrorAction Stop } | Should -Throw
        { Set-Variable -Name AsrCleanupWaitSeconds -Value 0 -Scope Global -ErrorAction Stop } | Should -Throw
        { Set-Variable -Name AsrCleanupWaitSeconds -Value 421 -Scope Global -ErrorAction Stop } | Should -Throw
        $AsrCleanupWaitSeconds | Should -Be 420
        $AsrCleanupMarginSeconds | Should -Be 120
        (Get-AsrModuleConstant -Name 'AsrCleanupWaitSeconds') | Should -Be 420
        (Get-AsrModuleConstant -Name 'AsrCleanupMarginSeconds') | Should -Be 120
    }

    It 'can be removed again without -Force: a read-only exported variable would stop Remove-Module, and with it Remove-ModuleLoadedSince' {
        $script = Join-Path $TestDrive 'remove-module.ps1'
        $text = @"
`$ErrorActionPreference = 'Stop'
Import-Module -Name '$($script:ModulePath)'
if ((Get-Variable -Name AsrCleanupWaitSeconds -ValueOnly) -ne 420) { throw 'the constant was not imported' }
Remove-Module -Name AsrReplication
if (`$null -ne (Get-Module -Name AsrReplication)) { throw 'the module is still loaded' }
if (`$null -ne (Get-Variable -Name AsrCleanupWaitSeconds -ErrorAction SilentlyContinue)) { throw 'the constant is still there' }
'removed'
"@
        [System.IO.File]::WriteAllText($script, $text)
        $saved = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        try {
            $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $script 2>&1 | ForEach-Object { "$_" })
            $exit = $LASTEXITCODE
        }
        finally {
            if ($null -eq $saved) { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue } else { $global:LASTEXITCODE = $saved }
        }
        ($output -join "`n") | Should -BeExactly 'removed'
        $exit | Should -Be 0
    }

    It 'loads with its constants into a script that runs with -WhatIf: New-Variable follows the WhatIf preference of the importer' {
        $script = Join-Path $TestDrive 'import-whatif.ps1'
        $text = @"
`$ErrorActionPreference = 'Stop'
`$WhatIfPreference = `$true
Import-Module -Name '$($script:ModulePath)'
foreach (`$name in @('AsrCleanupWaitSeconds', 'AsrCleanupMarginSeconds')) { if (`$null -eq (Get-Variable -Name `$name -ErrorAction SilentlyContinue)) { throw "the constant `$name was not imported" } }
'budget ' + (Get-AsrCleanupBudgetSeconds -RefCount 1)
"@
        [System.IO.File]::WriteAllText($script, $text)
        $saved = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        try {
            $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $script 2>&1 | ForEach-Object { "$_" })
            $exit = $LASTEXITCODE
        }
        finally {
            if ($null -eq $saved) { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue } else { $global:LASTEXITCODE = $saved }
        }
        ($output -join "`n") | Should -BeExactly 'budget 660'
        $exit | Should -Be 0
    }

    It 'names the start confirmation bound and the clock skew as 300 and 120 seconds' {
        (Get-AsrModuleConstant -Name 'AsrStartConfirmSeconds') | Should -Be 300
        (Get-AsrModuleConstant -Name 'AsrClockSkewSeconds') | Should -Be 120
    }

    It 'returns refs x (wait + margin) + margin for <Refs> refs' -ForEach @(
        @{ Refs = 1; Expected = 660 }, @{ Refs = 2; Expected = 1200 }, @{ Refs = 3; Expected = 1740 }, @{ Refs = 4; Expected = 2280 }, @{ Refs = 5; Expected = 2820 }, @{ Refs = 6; Expected = 3360 }
    ) {
        Get-AsrCleanupBudgetSeconds -RefCount $Refs | Should -Be $Expected
        Get-AsrCleanupBudgetSeconds -RefCount $Refs | Should -Be ($Refs * ((Get-AsrModuleConstant -Name 'AsrCleanupWaitSeconds') + (Get-AsrModuleConstant -Name 'AsrCleanupMarginSeconds')) + (Get-AsrModuleConstant -Name 'AsrCleanupMarginSeconds'))
        Get-AsrCleanupBudgetSeconds -RefCount $Refs | Should -BeGreaterThan ($Refs * (Get-AsrModuleConstant -Name 'AsrCleanupWaitSeconds'))
    }

    It 'caps the budget at the 3600 seconds that the executor accepts for <Refs> refs' -ForEach @(
        @{ Refs = 7 }, @{ Refs = 8 }, @{ Refs = 9 }, @{ Refs = 10 }, @{ Refs = 1000 }, @{ Refs = 2147483647 }
    ) {
        Get-AsrCleanupBudgetSeconds -RefCount $Refs | Should -Be 3600
    }

    It 'returns a whole number and fits inside the range of the executor for every count' {
        foreach ($count in 1..12) {
            $budget = Get-AsrCleanupBudgetSeconds -RefCount $count
            ($budget -is [int]) | Should -BeTrue
            $budget | Should -BeGreaterOrEqual 1
            $budget | Should -BeLessOrEqual 3600
        }
    }

    It 'refuses a count below 1 and a count that is not a number' -ForEach @(@{ Count = 0 }, @{ Count = -1 }, @{ Count = -2147483648 }, @{ Count = $null }, @{ Count = 'many' }) {
        { Get-AsrCleanupBudgetSeconds -RefCount $Count } | Should -Throw
    }

    It 'is the only source of the budget: the module holds no other copy of 540 or of the formula' {
        (Get-AsrCleanupBudgetSeconds -RefCount 1) | Should -Be 660
        $copies = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.ConstantExpressionAst] -and $node.Value -is [int] -and $node.Value -in @(420, 540, 660, 3600) }, $true))
        @($copies | ForEach-Object { $_.Extent.StartLineNumber }).Count | Should -BeLessOrEqual 3
    }

    It 'fits inside the default budget of Invoke-RestoreCleanup, the executor that runs the cleanup handlers' {
        $default = Get-AsrExecutorBudgetDefault
        $default | Should -BeGreaterThan 0
        ((Get-AsrModuleConstant -Name 'AsrCleanupWaitSeconds') + (Get-AsrModuleConstant -Name 'AsrCleanupMarginSeconds')) | Should -BeLessOrEqual $default
    }
}

Describe 'the clock seam' {

    It 'Get-AsrNow returns the current instant in UTC' {
        $now = Get-AsrNow
        $now.Kind | Should -Be ([System.DateTimeKind]::Utc)
        [math]::Abs(([datetime]::UtcNow - $now).TotalSeconds) | Should -BeLessThan 5
    }

    It 'Start-AsrSleep waits about the time asked and takes a fraction of a second' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Start-AsrSleep -Seconds 0.2
        $watch.Stop()
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 0.15
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
    }

    It 'Start-AsrSleep refuses <Seconds> seconds' -ForEach @(@{ Seconds = 0 }, @{ Seconds = -1 }, @{ Seconds = 86401 }, @{ Seconds = 0.0001 }) {
        { Start-AsrSleep -Seconds $Seconds } | Should -Throw
    }

    It 'reads the clock and sleeps in these two functions only' {
        $inFunction = {
            param($Node)
            $parent = $Node.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            if ($null -eq $parent) { '' } else { $parent.Name }
        }
        $clock = @($script:ModuleAst.FindAll({ param($node)
                    ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Get-Date', 'Start-Sleep')) -or
                    ($node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Member.Extent.Text -in @('UtcNow', 'Now', 'Today') -and $node.Expression.Extent.Text -match 'datetime') }, $true))
        $clock.Count | Should -BeGreaterThan 1
        foreach ($node in $clock) { (& $inFunction $node) | Should -BeIn @('Get-AsrNow', 'Start-AsrSleep') }
    }
}

Describe 'the source of the module' {

    It 'parses, is ASCII and holds no GUID literal' {
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
        @([System.IO.File]::ReadAllBytes($script:ModulePath) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        [regex]::Matches($script:ModuleText, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}').Count | Should -Be 0
    }

    It 'passes the pattern scan: no Write-Host, no empty catch, no token written' {
        { Assert-NoForbiddenPatterns -Path $script:ModulePath } | Should -Not -Throw
    }

    It 'compares no text with the culture of the machine' {
        @(Get-CultureCompareViolation -Path $script:ModulePath).Count | Should -Be 0
    }

    It 'sees a culture compare that is planted in a copy' {
        $copy = Join-Path $TestDrive 'planted.psm1'
        [System.IO.File]::WriteAllText($copy, "`$planted = 'x'`n`$planted -ceq 'vm'`n")
        @(Get-CultureCompareViolation -Path $copy).Count | Should -BeGreaterThan 0
    }

    It 'names no function with the verb Remove, Disable, Enable, Failover, Commit or Reprotect' {
        $functions = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 20
        foreach ($function in $functions) { $function.Name.Split('-')[0] | Should -Not -BeIn @('Remove', 'Disable', 'Enable', 'Failover', 'Commit', 'Reprotect', 'Restart', 'Stop', 'Suspend', 'Resume', 'Invoke-Failover') }
    }

    It 'never calls the two cleanup starters: only the cleanup handlers of the providers do' {
        $calls = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Start-AsrTestFailoverCleanup', 'Start-AsrTestMigrateCleanup') }, $true))
        $calls.Count | Should -Be 0
    }

    It 'sends a request through Invoke-AsrRest only, and Invoke-AsrRest calls Invoke-ScanAzRest only' {
        $inFunction = {
            param($Node)
            $parent = $Node.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            $parent.Name
        }
        $calls = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-ScanAzRest' }, $true))
        $calls.Count | Should -Be 1
        (& $inFunction $calls[0]) | Should -BeExactly 'Invoke-AsrRest'
    }

    # Invoke-AsrRest sets the what-if preference off for a GET and nothing else in the module touches it.
    It 'turns the what-if preference off for a GET in Invoke-AsrRest, and nowhere else in the module' {
        $isPreference = { param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and [string]::Equals($node.Left.VariablePath.UserPath, 'WhatIfPreference', [System.StringComparison]::OrdinalIgnoreCase) }
        $all = @($script:ModuleAst.FindAll($isPreference, $true))
        $all.Count | Should -Be 1
        $all[0].Right.Extent.Text | Should -BeExactly '$false'
        $function = $null
        for ($parent = $all[0].Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $parent; break } }
        $function.Name | Should -BeExactly 'Invoke-AsrRest'
        $branch = $all[0].Parent
        while ($null -ne $branch -and $branch -isnot [System.Management.Automation.Language.IfStatementAst]) { $branch = $branch.Parent }
        $branch | Should -Not -BeNullOrEmpty
        $branch.Clauses[0].Item1.Extent.Text | Should -BeExactly '[string]::Equals($Method, ''GET'', [System.StringComparison]::Ordinal)'
    }

    It 'reaches Azure through nothing else: no az, no REST cmdlet, no process, no Az module, no import of the CLI wrapper of the scripts' {
        $script:ModuleText | Should -Not -Match 'Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-Expression|Connect-AzAccount|Get-AzAccessToken|AzCli|\bcurl\b|\bwget\b'
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('az', 'az.cmd') }, $true)).Count | Should -Be 0
    }

    # The allow-list of Get-AsrSourceEscape, over EVERY function of the module, called or not.
    It 'has no way out that a deny-list of command names does not know, in any function of the module, called or not' {
        @(Get-AsrSourceEscape -Tree $script:ModuleAst) | Should -Be @()
    }

    It 'finds <Name> in a function that nothing calls (<Id>)' -ForEach (Get-AsrSourceEscapeCase -Kind Flagged) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        @(Get-AsrSourceEscape -Tree $tree).Count | Should -BeGreaterThan 0
    }

    It 'finds nothing in <Name> (<Id>): the rules do not refuse what the module really does' -ForEach @(Get-AsrSourceEscapeCase -Kind Clean | Where-Object { $_.Id -cne 'C4' }) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        @(Get-AsrSourceEscape -Tree $tree) | Should -Be @()
    }

    It 'allows one call of Invoke-ScanAzRest, which is Invoke-AsrRest, and names no other command that reaches Azure or a network, in any function' {
        $names = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        @($names | Where-Object { [string]::Equals($_, 'Invoke-ScanAzRest', [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 1
        @($names | Where-Object { $_ -match '^(?:Invoke-ScanAz|Invoke-ScanLog|Invoke-Az|Invoke-.*Rest|Invoke-Web|Send-|Connect-)' -and -not [string]::Equals($_, 'Invoke-ScanAzRest', [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($_, 'Invoke-AsrRest', [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($_, 'Send-AsrStart', [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0
    }

    It 'never reads a header or an operation URL: no Azure-AsyncOperation, Location, Retry-After or header member' {
        $words = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'Azure-AsyncOperation|Retry-After|\bLocation\b|ResponseHeader|operationResults|operationStatus' }, $true))
        $words.Count | Should -Be 0
        $script:ModuleText | Should -Not -Match '-ResponseHeadersVariable|-StatusCodeVariable|\.Headers\b'
    }

    It 'holds each path of a write action and of a read in one place' {
        $constants = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        foreach ($word in @('testFailover', 'testFailoverCleanup', 'testMigrate', 'testMigrateCleanup')) { @($constants | Where-Object { $_ -ceq $word }).Count | Should -Be 1 }
        foreach ($word in @('/replicationProtectedItems', '/recoveryPoints', '/replicationJobs/', '/providers/Microsoft.Resources/tags/default')) { @($constants | Where-Object { $_ -ceq $word }).Count | Should -Be 1 }
        @($constants | Where-Object { $_ -ceq '2026-07-01' }).Count | Should -Be 1
        @($constants | Where-Object { $_ -ceq '2021-04-01' }).Count | Should -Be 1
    }

    It 'sends a POST from Send-AsrStart only, a PATCH from Set-AsrRunTags only, and never a PUT, a DELETE or any other verb' {
        $inFunction = {
            param($Node)
            $parent = $Node.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            $parent.Name
        }
        $requests = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-AsrRest' }, $true))
        $requests.Count | Should -BeGreaterThan 5
        $byMethod = @{ GET = [System.Collections.Generic.List[string]]::new(); POST = [System.Collections.Generic.List[string]]::new(); PATCH = [System.Collections.Generic.List[string]]::new() }
        foreach ($request in $requests) {
            $words = @($request.CommandElements | ForEach-Object { $_.Extent.Text })
            $at = [array]::IndexOf($words, '-Method')
            $at | Should -BeGreaterThan 0
            $method = $words[$at + 1]
            $byMethod.ContainsKey($method) | Should -BeTrue -Because "the verb $method"
            $byMethod[$method].Add((& $inFunction $request))
        }
        @($byMethod['POST'] | Sort-Object -Unique) | Should -Be @('Send-AsrStart')
        @($byMethod['PATCH'] | Sort-Object -Unique) | Should -Be @('Set-AsrRunTags')
        $byMethod['POST'].Count | Should -Be 1
        $byMethod['PATCH'].Count | Should -Be 1
    }

    It 'holds no word of a planned or unplanned failover, a commit, a reprotection or a switch of protection in any string' {
        $find = {
            param($Tree)
            @($Tree.FindAll({ param($node) ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and $node.Value -match 'plannedFailover|unplannedFailover|failoverCommit|reProtect|switchProtection|completeMigration|resync|reverseReplication|/migrate\b' }, $true))
        }
        (@(& $find $script:ModuleAst)).Count | Should -Be 0
        $planted = [System.Management.Automation.Language.Parser]::ParseInput('$uri = $item + "/plannedFailover"', [ref]$null, [ref]$null)
        (@(& $find $planted)).Count | Should -Be 1
    }

    It 'matches the canonical registry for the name and the unit of the one measurement it emits' {
        $row = Get-CanonicalMeasurementName -Name 'replication.rpo'
        $row | Should -Not -BeNullOrEmpty
        $row.Unit | Should -BeExactly 's'
        (Get-AsrModuleConstant -Name 'AsrRpoMeasurementName') | Should -BeExactly $row.Name
        (Get-AsrModuleConstant -Name 'AsrRpoMeasurementUnit') | Should -BeExactly $row.Unit
        (Get-AsrModuleConstant -Name 'AsrMeasurementSource') | Should -BeExactly 'platform'
    }

    Context 'one reader of the canonical registry' {
        BeforeAll {
            function Find-RegistryReaderViolation {
                param([Parameter(Mandatory)][string]$Path)
                $tokens = $null
                $errors = $null
                $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
                $found = [System.Collections.Generic.List[string]]::new()
                if (@($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-CanonicalMeasurementName' }, $true)).Count -gt 0) { $found.Add('defines the reader') }
                foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                    $name = $command.GetCommandName()
                    $words = @($command.CommandElements | ForEach-Object { $_.Extent.Text })
                    if ($name -in @('Set-Alias', 'New-Alias', 'Mock') -and @($words | Where-Object { $_ -match 'Get-CanonicalMeasurementName' }).Count -gt 0) { $found.Add("an alias or a Mock of the reader ($name)") }
                    if ($name -in @('Set-Item', 'New-Item', 'Get-Item') -and @($words | Where-Object { $_ -match 'function:.*Get-CanonicalMeasurementName' }).Count -gt 0) { $found.Add('a function: drive item of the reader') }
                }
                $text = [System.IO.File]::ReadAllText($Path)
                if ($text -match 'stage-module-specification\.md' -and ($text -match 'measurement names' -or $text -match 'Name \| Unit')) { $found.Add('parses the measurement table of the specification') }
                $found.ToArray()
            }
        }

        It 'finds no definition of the reader and no parse of the table in any file of the group but the one that holds the scan' {
            $files = @(
                Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline') -Recurse -File -Include 'Asr*.psm1', 'asr-*.ps1' -ErrorAction SilentlyContinue
                Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'tests' 'replication-restore') -Recurse -File -Include '*.ps1', '*.psm1' -ErrorAction SilentlyContinue
                Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'tests' 'unit' 'replication-restore') -File -Include '*.ps1' -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'AsrReplication.Tests.ps1' }
            )
            $names = @($files | ForEach-Object { $_.Name })
            $names | Should -Contain 'AsrReplication.psm1'
            $names | Should -Contain '_common.ps1'
            $names | Should -Contain 'AsrTestSupport.ps1'
            foreach ($file in $files) { @(Find-RegistryReaderViolation -Path $file.FullName) | Should -Be @() -Because $file.Name }
        }

        It 'fails the same scan for a file that defines the function' {
            $control = Join-Path $TestDrive 'control-define.ps1'
            [System.IO.File]::WriteAllText($control, "function Get-CanonicalMeasurementName { param([string]`$Name) 's' }`n")
            @(Find-RegistryReaderViolation -Path $control).Count | Should -BeGreaterThan 0
        }

        It 'fails the same scan for a file that parses the table of the specification' {
            $control = Join-Path $TestDrive 'control-parse.ps1'
            [System.IO.File]::WriteAllText($control, "`$spec = Get-Content 'stage-module-specification.md'`n`$start = `$spec | Select-String 'Name | Unit'`n")
            @(Find-RegistryReaderViolation -Path $control).Count | Should -BeGreaterThan 0
        }

        It 'fails the same scan for an alias and for a Mock of the reader' {
            $alias = Join-Path $TestDrive 'control-alias.ps1'
            [System.IO.File]::WriteAllText($alias, "Set-Alias -Name Get-CanonicalMeasurementName -Value Get-Item`n")
            @(Find-RegistryReaderViolation -Path $alias).Count | Should -BeGreaterThan 0
            $mock = Join-Path $TestDrive 'control-mock.ps1'
            [System.IO.File]::WriteAllText($mock, "Mock Get-CanonicalMeasurementName { 's' }`n")
            @(Find-RegistryReaderViolation -Path $mock).Count | Should -BeGreaterThan 0
        }

        It 'passes for a file that only calls the reader' {
            $call = Join-Path $TestDrive 'control-call.ps1'
            [System.IO.File]::WriteAllText($call, "`$row = Get-CanonicalMeasurementName -Name 'replication.rpo'`n")
            @(Find-RegistryReaderViolation -Path $call).Count | Should -Be 0
        }
    }
}
