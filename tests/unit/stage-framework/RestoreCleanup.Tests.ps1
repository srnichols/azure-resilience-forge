#Requires -Version 7.4
#Requires -Modules Pester

# the cleanup executor and its one delete path. This is the only code of the group that deletes, so the tests
# are written as an attempt to make it delete something that is not ours: an unproven resource, a resource tagged for another run, a ref of
# another run, a resource of the source CELL group (in any letter case), of the group of a sourceVaultId or of a protected group, a resource of
# another subscription, a resource group, a subscription, a handler that was never checked or one that sits outside the handler root. Each attempt
# must be refused, and each refusal is shown at the ARM boundary (the fake logs every call) and at the handler boundary (a spy records every call of a
# handler function), because a test that only reads a return value passes by accident.
#
# The real Invoke-RestoreCleanup, the real Invoke-CleanupDelete, the real Test-RunTagProvenance and the real Invoke-ScanAzRest run over Pester's
# Mock of the native az in the scope of ScanEngine.Common (the module is imported first and without -Force, then the mock, then the first call).
# Nothing here mocks Invoke-ScanAzRest or Invoke-CleanupDelete in the test scope. Every id, tag and message is ASCII.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $kelvin = [string][char]0x212A
    $script:RunIdVariantCases = @(
        @{ Name = 'an upper-case run id'; Variant = 'DR-20261022-0A1B2C3D' }
        @{ Name = 'a run id with a trailing line feed'; Variant = "dr-20261022-0a1b2c3d`n" }
        @{ Name = 'a run id with a trailing space'; Variant = 'dr-20261022-0a1b2c3d ' }
        @{ Name = 'a run id with a zero-width space (U+200B)'; Variant = ('dr-20261022-0a1b2c3d' + $zeroWidth) }
        @{ Name = 'a run id with a soft hyphen (U+00AD)'; Variant = ('dr-20261022-0a1b' + $softHyphen + '2c3d') }
        @{ Name = 'a run id of another run'; Variant = 'dr-20261022-ffffffff' }
        @{ Name = 'an empty run id'; Variant = '' }
    )
    $script:SourceGroupCases = @(
        @{ Name = 'the exact name'; Group = 'rg-bcdr-cell-k1' }
        @{ Name = 'upper case'; Group = 'RG-BCDR-CELL-K1' }
        @{ Name = 'mixed case'; Group = 'Rg-Bcdr-Cell-k1' }
    )
    $script:VaultGroupCases = @(
        @{ Name = 'the exact name'; Group = 'rg-vault' }
        @{ Name = 'upper case'; Group = 'RG-VAULT' }
    )
    $script:ProtectedGroupCases = @(
        @{ Name = 'the exact name'; Group = 'rg-extra' }
        @{ Name = 'upper case'; Group = 'RG-EXTRA' }
        @{ Name = 'mixed case'; Group = 'Rg-Extra' }
    )
    $script:SubscriptionSpellingCases = @(
        @{ Name = 'the same id'; Sub = '00000000-0000-0000-0000-000000000003' }
        @{ Name = 'the same id in upper case'; Sub = '00000000-0000-0000-0000-000000000003'.ToUpperInvariant() }
    )
    $script:InvalidRefCases = @(
        @{ Name = 'a ref with no kind'; Drop = 'kind'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'a ref with no resourceId'; Drop = 'resourceId'; Id = '' }
        @{ Name = 'a ref with no createdByRunId'; Drop = 'createdByRunId'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'a resourceId with no subscription'; Id = '/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'a resourceId that is only a name'; Id = 'rg-twin' }
        @{ Name = 'an empty resourceId'; Id = '' }
        @{ Name = 'a resourceId with an empty subscription'; Id = '/subscriptions//resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'a resourceId with an empty resource group name'; Id = '/subscriptions/@SUB@/resourceGroups//providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'a resourceId that ends at the resourceGroups segment'; Id = '/subscriptions/@SUB@/resourceGroups' }
        @{ Name = 'a resourceId that ends with a slash'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x/' }
        @{ Name = 'a resourceId with a dot-dot segment'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/..' }
        @{ Name = 'a resourceId with a query'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x?api-version=2026-09-01' }
        @{ Name = 'a resourceId with a space'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x y' }
        @{ Name = 'a resourceId with a line feed'; Id = "/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x`n" }
        @{ Name = 'a resourceId with a backslash'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x\y' }
        @{ Name = 'a resource group name with a zero-width space (U+200B)'; Id = ('/subscriptions/@SUB@/resourceGroups/rg-twin' + $zeroWidth + '/providers/Microsoft.Storage/storageAccounts/x') }
        @{ Name = 'a resource group name with a soft hyphen (U+00AD)'; Id = ('/subscriptions/@SUB@/resourceGroups/rg-' + $softHyphen + 'twin/providers/Microsoft.Storage/storageAccounts/x') }
        @{ Name = 'a resource group name with the Kelvin sign (U+212A)'; Id = ('/subscriptions/@SUB@/resourceGroups/rg-bcdr-cell-' + $kelvin + '1/providers/Microsoft.Storage/storageAccounts/x') }
        @{ Name = 'a proof that is an object'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ProofKind = 'object' }
        @{ Name = 'a proof that is an array'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ProofKind = 'array' }
        @{ Name = 'a proof that is an array of one item'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ProofKind = 'array1' }
        @{ Name = 'a proof that is an empty array'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ProofKind = 'arrayempty' }
        @{ Name = 'a proof that is a null'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ProofKind = 'null' }
        @{ Name = 'a kind that is a list that holds the kind'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ListMember = 'kind' }
        @{ Name = 'a resourceId that is a list that holds the id'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ListMember = 'resourceId' }
        @{ Name = 'a createdByRunId that is a list that holds the run id'; Id = '/subscriptions/@SUB@/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x'; ListMember = 'createdByRunId' }
    )
    $script:BadKindCases = @(
        @{ Name = 'an unknown kind'; Kind = 'not-a-handler' }
        @{ Name = 'a kind with a dot-dot and a backslash'; Kind = '..\decoy\evil' }
        @{ Name = 'a kind with a dot-dot and a slash'; Kind = '../decoy/evil' }
        @{ Name = 'a kind that is a dot-dot'; Kind = '..' }
        @{ Name = 'a kind with a backslash'; Kind = 'decoy\evil' }
        @{ Name = 'a kind with a slash'; Kind = 'decoy/evil' }
        @{ Name = 'a kind in capitals'; Kind = 'MOCK' }
        @{ Name = 'a kind with a trailing line feed'; Kind = "mock`n" }
        @{ Name = 'a kind with a leading dash'; Kind = '-mock' }
        @{ Name = 'a kind with a double dash'; Kind = 'mo--ck' }
        @{ Name = 'a kind with a zero-width space (U+200B)'; Kind = ('mock' + $zeroWidth) }
        @{ Name = 'a kind with a dot'; Kind = 'mock.ps1' }
        @{ Name = 'an empty kind'; Kind = '' }
    )
    $script:StatusReasonCases = @(
        @{ Status = 401; Reason = 'authorization-failed'; Code = 'AuthenticationFailed' }
        @{ Status = 403; Reason = 'authorization-failed'; Code = 'AuthorizationFailed' }
        @{ Status = 409; Reason = 'conflict'; Code = 'ScopeLocked' }
        @{ Status = 429; Reason = 'throttled'; Code = 'TooManyRequests' }
        @{ Status = 400; Reason = 'service-error'; Code = 'InvalidRequest' }
        @{ Status = 500; Reason = 'service-error'; Code = 'InternalServerError' }
        @{ Status = 503; Reason = 'service-error'; Code = 'ServiceUnavailable' }
    )
    $script:InvalidHandlerCases = @(
        @{ Name = 'a top-level statement'; Kind = 'toplevel' }
        @{ Name = 'only the Test function'; Kind = 'onefunction' }
        @{ Name = 'only the Remove function'; Kind = 'onlyremove' }
        @{ Name = 'no function at all'; Kind = 'nofunctions' }
        @{ Name = 'a syntax error'; Kind = 'parseerror' }
        @{ Name = 'a top-level param block'; Kind = 'toplevelparam' }
        @{ Name = 'a using statement'; Kind = 'usingnamespace' }
        @{ Name = 'a begin block'; Kind = 'beginblock' }
        @{ Name = 'functions of another kind'; Kind = 'wrongname' }
        @{ Name = 'functions without the Context parameter'; Kind = 'nocontext' }
        @{ Name = 'functions without the Ref parameter'; Kind = 'noref' }
    )
    $script:BadAnswerCases = @(
        @{ Name = 'no answer'; Test = '$null' }
        @{ Name = 'two answers'; Test = '[pscustomobject]@{ exists = $true; proven = $true }; [pscustomobject]@{ exists = $true; proven = $true }' }
        @{ Name = 'a string'; Test = "'proven'" }
        @{ Name = 'an answer with no exists'; Test = '[pscustomobject]@{ proven = $true }' }
        @{ Name = 'an answer whose exists is a string'; Test = "[pscustomobject]@{ exists = 'true'; proven = `$true }" }
        @{ Name = 'an answer with no proven for an existing resource'; Test = '[pscustomobject]@{ exists = $true }' }
        @{ Name = 'an answer whose proven is the string true'; Test = "[pscustomobject]@{ exists = `$true; proven = 'true' }" }
        @{ Name = 'an answer whose proven is the number 1'; Test = '[pscustomobject]@{ exists = $true; proven = 1 }' }
        @{ Name = 'an answer whose exists is a list that holds true'; Test = '[pscustomobject]@{ exists = @($true); proven = $true }' }
        @{ Name = 'an answer whose proven is a list that holds true'; Test = '[pscustomobject]@{ exists = $true; proven = @($true) }' }
        @{ Name = 'an answer whose proven is an empty list'; Test = '[pscustomobject]@{ exists = $true; proven = @() }' }
        @{ Name = 'an answer whose operatorManaged is a list that holds true'; Test = '[pscustomobject]@{ exists = $true; proven = $true; operatorManaged = @($true) }' }
        @{ Name = 'a provenance function that throws'; Test = "throw 'provenance-throw-sentinel-41ce'" }
    )
    $script:BadRemoveCases = @(
        @{ Name = 'no answer'; Remove = '$null' }
        @{ Name = 'a string'; Remove = "'removed'" }
        @{ Name = 'an unknown state'; Remove = "[pscustomobject]@{ state = 'maybe'; reason = 'x' }" }
        @{ Name = 'no state'; Remove = "[pscustomobject]@{ reason = 'x' }" }
        @{ Name = 'two answers'; Remove = "[pscustomobject]@{ state = 'removed'; reason = 'x' }; [pscustomobject]@{ state = 'removed'; reason = 'x' }" }
        @{ Name = 'a state that is a list that holds removed'; Remove = "[pscustomobject]@{ state = @('removed'); reason = 'x' }" }
        @{ Name = 'a state that is a list that holds skipped'; Remove = "[pscustomobject]@{ state = @('skipped'); reason = 'x' }" }
    )
    # The reason that a handler gives is kept only when it is a token: a list that holds a token is no token, and neither is a number.
    $script:NotTokenReasonCases = @(
        @{ Name = 'a list that holds a token'; Reason = "@('no-job-id')" }
        @{ Name = 'an empty list'; Reason = '@()' }
        @{ Name = 'a list of two tokens'; Reason = "@('no-job-id', 'other-token')" }
        @{ Name = 'a number'; Reason = '7' }
    )
    # What a Remove function that answers removed, or skipped, with each reason gives: a token is kept, anything else gives the default of the state.
    $script:RemoveReasonCases = @(@{ Name = 'a token'; Reason = "'gone-for-good'"; Removed = 'gone-for-good'; Skipped = 'gone-for-good' }) +
        @($script:NotTokenReasonCases | ForEach-Object { @{ Name = $_.Name; Reason = $_.Reason; Removed = 'removed'; Skipped = 'not-found' } })

    # The ids above hold digits only, so writing one in upper case changes nothing and cannot tell two spellings apart: these hold letters.
    $script:LetterSpellingCases = @(
        @{ Name = 'the same lower-case id'; RefSub = 'abcdef01-2345-6789-abcd-ef0123456789'; TwinSub = 'abcdef01-2345-6789-abcd-ef0123456789' }
        @{ Name = 'the id of the ref in upper case, the one of the twin in lower case'; RefSub = 'ABCDEF01-2345-6789-ABCD-EF0123456789'; TwinSub = 'abcdef01-2345-6789-abcd-ef0123456789' }
        @{ Name = 'the id of the ref in lower case, the one of the twin in upper case'; RefSub = 'abcdef01-2345-6789-abcd-ef0123456789'; TwinSub = 'ABCDEF01-2345-6789-ABCD-EF0123456789' }
        @{ Name = 'the id of the ref in mixed case'; RefSub = 'AbCdEf01-2345-6789-aBcD-eF0123456789'; TwinSub = 'abcdef01-2345-6789-abcd-ef0123456789' }
    )
    $script:LetterOtherCases = @(
        @{ Name = 'a last digit that differs'; RefSub = 'abcdef01-2345-6789-abcd-ef0123456780'; TwinSub = 'abcdef01-2345-6789-abcd-ef0123456789' }
        @{ Name = 'a letter that differs, in upper case'; RefSub = 'ABCDEF01-2345-6789-ABCD-EF012345678A'; TwinSub = 'abcdef01-2345-6789-abcd-ef0123456789' }
        @{ Name = 'a first character that differs'; RefSub = 'bbcdef01-2345-6789-abcd-ef0123456789'; TwinSub = 'abcdef01-2345-6789-abcd-ef0123456789' }
    )
    $script:TagNameCases = @(
        @{ Name = 'DRILLID'; TagName = 'DRILLID' }
        @{ Name = 'DrillId'; TagName = 'DrillId' }
        @{ Name = 'drillid'; TagName = 'drillid' }
        @{ Name = 'drillID'; TagName = 'drillID' }
    )
    # Every body is judged for a run id of digits (12345), so the text of a number or of a one-item list is the run id and only the type tells them
    # apart. Reason is what the tags API read gives: tag-mismatch when a drillId tag is there and is no text, not-tagged when the list or the object
    # that should hold the tags is not one (nothing named drillId is found in it).
    $script:NonTextTagCases = @(
        @{ Name = 'a JSON number'; Body = '{"properties":{"tags":{"drillId":12345}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'a JSON array of two items that hold the text'; Body = '{"properties":{"tags":{"drillId":["12345","12345"]}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'a JSON array of two items, one of which holds the text'; Body = '{"properties":{"tags":{"drillId":["12345","other"]}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'a JSON array of one item that holds the text'; Body = '{"properties":{"tags":{"drillId":["12345"]}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'an empty JSON array'; Body = '{"properties":{"tags":{"drillId":[]}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'a JSON array that holds an array that holds the text'; Body = '{"properties":{"tags":{"drillId":[["12345"]]}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'a JSON number in a one-item array'; Body = '{"properties":{"tags":{"drillId":[12345]}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'the JSON boolean true'; Body = '{"properties":{"tags":{"drillId":true}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'a JSON object that holds the text'; Body = '{"properties":{"tags":{"drillId":{"value":"12345"}}}}'; Reason = 'tag-mismatch' }
        @{ Name = 'tags that are a JSON array of one object that holds the tag'; Body = '{"properties":{"tags":[{"drillId":"12345"}]}}'; Reason = 'not-tagged' }
        @{ Name = 'properties that are a JSON array of one object that holds the tags'; Body = '{"properties":[{"tags":{"drillId":"12345"}}]}'; Reason = 'not-tagged' }
    )
    # The same shapes in an answer that is made of dictionaries and not of objects (a mock of the door answers so; the real door parses JSON into
    # objects), so that the reads of a dictionary are held to the same rule as the reads of an object.
    $script:NonTextTagDictionaryCases = @(
        @{ Name = 'a number'; Answer = @{ properties = @{ tags = @{ drillId = 12345 } } }; Reason = 'tag-mismatch' }
        @{ Name = 'an array of two items that hold the text'; Answer = @{ properties = @{ tags = @{ drillId = @('12345', '12345') } } }; Reason = 'tag-mismatch' }
        @{ Name = 'an array of one item that holds the text'; Answer = @{ properties = @{ tags = @{ drillId = @('12345') } } }; Reason = 'tag-mismatch' }
        @{ Name = 'an empty array'; Answer = @{ properties = @{ tags = @{ drillId = @() } } }; Reason = 'tag-mismatch' }
        @{ Name = 'an array that holds an array that holds the text'; Answer = @{ properties = @{ tags = @{ drillId = @(, @('12345')) } } }; Reason = 'tag-mismatch' }
        @{ Name = 'the boolean true'; Answer = @{ properties = @{ tags = @{ drillId = $true } } }; Reason = 'tag-mismatch' }
        @{ Name = 'tags that are an array of one dictionary that holds the tag'; Answer = @{ properties = @{ tags = @(@{ drillId = '12345' }) } }; Reason = 'not-tagged' }
        @{ Name = 'properties that are an array of one dictionary that holds the tags'; Answer = @{ properties = @(@{ tags = @{ drillId = '12345' } }) }; Reason = 'not-tagged' }
    )
    # A cleanup ref that a failed provider returns and that the executor refuses as invalid-ref (its kind or its resource id is no text). The executor names
    # the refusal by the text of the kind and of the resource id (a list is its items joined by a space), and the invoker finds the ref again by that same
    # text to keep it in the partial result: a ref that it lost would be a resource that nobody is told about.
    $malformedRefId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/stshape1'
    $script:MalformedRefShapeCases = @(
        @{ Member = 'kind'; Name = 'a list of two texts'; KindText = "@('storage-account', 'blob')"; IdText = "'$malformedRefId'" }
        @{ Member = 'kind'; Name = 'a list of one text'; KindText = "@('storage-account')"; IdText = "'$malformedRefId'" }
        @{ Member = 'kind'; Name = 'an empty list'; KindText = '@()'; IdText = "'$malformedRefId'" }
        @{ Member = 'kind'; Name = 'a list that holds a list'; KindText = "(, @('storage-account'))"; IdText = "'$malformedRefId'" }
        @{ Member = 'kind'; Name = 'a number'; KindText = '7'; IdText = "'$malformedRefId'" }
        @{ Member = 'resourceId'; Name = 'a list of two texts'; KindText = "'storage-account'"; IdText = "@('$malformedRefId', '$malformedRefId/x')" }
        @{ Member = 'resourceId'; Name = 'a list of one text'; KindText = "'storage-account'"; IdText = "@('$malformedRefId')" }
        @{ Member = 'resourceId'; Name = 'an empty list'; KindText = "'storage-account'"; IdText = '@()' }
    )
    $script:BadNamespaceCases = @(
        @{ Name = 'a digit first'; Namespace = '1Microsoft.Storage' }
        @{ Name = 'no dot'; Namespace = 'Microsoft' }
        @{ Name = 'a dot at the end, so an empty part'; Namespace = 'Microsoft.' }
        @{ Name = 'a dot at the start, so an empty part'; Namespace = '.Storage' }
        @{ Name = 'two dots in a row, so an empty part'; Namespace = 'Microsoft..Storage' }
        @{ Name = 'a hyphen'; Namespace = 'Microsoft.Stor-age' }
        @{ Name = 'an underscore'; Namespace = 'Micro_soft.Storage' }
        @{ Name = 'a part that starts with a digit'; Namespace = 'Microsoft.1Storage' }
    )
    $script:InvalidRefCases += @($script:BadNamespaceCases | ForEach-Object { @{ Name = "a provider namespace with $($_.Name)"; Id = "/subscriptions/@SUB@/resourceGroups/rg-twin/providers/$($_.Namespace)/storageAccounts/x" } })
    $script:InvalidRefCases += @($script:BadNamespaceCases | Select-Object -First 3 | ForEach-Object { @{ Name = "a provider namespace with $($_.Name) at subscription scope"; Id = "/subscriptions/@SUB@/providers/$($_.Namespace)/deploymentStacks/stack1" } })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderModule = Join-Path $script:LibDir 'RestoreProvider.psm1'
    $script:ScanModule = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:MockRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' 'cleanup'
    $script:CoreRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:OtherSub = '22222222-2222-2222-2222-222222222222'
    $script:Run = 'dr-20261022-0a1b2c3d'
    $script:OtherRun = 'dr-20261022-ffffffff'
    $script:SourceRg = 'rg-bcdr-cell-k1'
    $script:TwinRg = 'rg-twin'
    $script:VaultId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1'

    # az is never reached: a global function that throws stands in front of the real command, and the harness runs inside the offline guard. What this
    # file changes in the global scope (the function az, and the exit code that the fake sets) is taken here and given back in the AfterAll.
    $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    $script:ExitCodeBefore = Get-FakeArmExitCode
    $script:LibStateBefore = Get-FakeArmLibState
    function global:az { throw 'az was called by a test that must never call it' }

    # The import order: RestoreProvider (a -Force import is allowed here), then the lib module without -Force, then Mock az in BeforeEach.
    Import-Module $script:ProviderModule -Force -ErrorAction Stop
    Import-Module $script:ScanModule -ErrorAction Stop
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    function Get-Id {
        param([string]$Group = $script:TwinRg, [string]$Name = 'sttwin1', [string]$Sub = $script:Sub, [string]$Type = 'Microsoft.Storage/storageAccounts')
        "/subscriptions/$Sub/resourceGroups/$Group/providers/$Type/$Name"
    }

    function Get-StackId {
        param([string]$Name = 'stack1', [string]$Sub = $script:Sub)
        "/subscriptions/$Sub/providers/Microsoft.Resources/deploymentStacks/$Name"
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$RunId = $script:Run, [switch]$NoTwin, [AllowNull()][object]$DeadlineUtc = $null, [object[]]$RestoredRef = @())
        $twin = if ($NoTwin) { $null } else { [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = $script:TwinRg; Region = 'westus'; VnetId = $null } }
        [pscustomobject]@{
            Stage          = 'cleanup'
            RunId          = $RunId
            SubscriptionId = $script:Sub
            Region         = 'westus'
            SourceCellRg   = $script:SourceRg
            TwinRg         = $script:TwinRg
            Twin           = $twin
            Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @($RestoredRef); CleanupRefs = @() }
            Manifest       = $null
            DeadlineUtc    = $DeadlineUtc
        }
    }

    function New-Ref {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Kind = 'mock', [Parameter(Mandatory)][AllowEmptyString()][string]$Id, [string]$RunId = $script:Run, [hashtable]$Proof)
        $ref = [ordered]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
        if ($null -ne $Proof) { foreach ($name in $Proof.Keys) { $ref[[string]$name] = $Proof[$name] } }
        [pscustomobject]$ref
    }

    function Add-Owned {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Id, [string]$RunId = $script:Run, [int]$Lag = 0)
        $null = Add-FakeArmResource -Arm $script:Arm -Id $Id -Tag @{ drillId = $RunId } -DeleteLagReads $Lag
    }

    function Get-Spy {
        @([System.AppContext]::GetData('ForgeCleanupSpy').ToArray())
    }

    function Start-Spy {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        [System.AppContext]::SetData('ForgeCleanupSpy', [System.Collections.Generic.List[string]]::new())
    }

    function Stop-Spy {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        [System.AppContext]::SetData('ForgeCleanupSpy', $null)
    }

    function Get-Deletes {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param()
        $calls = Get-FakeArmCall -Arm $script:Arm -Method 'DELETE'
        , $calls
    }

    function Invoke-Cleanup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
        param([Parameter(Mandatory)][object[]]$Ref, [pscustomobject]$Context = $script:Ctx, [string]$HandlerRoot = $script:MockRoot, [string[]]$Protected, [int]$Budget = 600, [switch]$WhatIf)
        $arguments = @{ CleanupRefs = $Ref; Context = $Context; HandlerRoot = $HandlerRoot; BudgetSeconds = $Budget }
        if ($null -ne $Protected) { $arguments['ProtectedResourceGroup'] = $Protected }
        if ($WhatIf) { $arguments['WhatIf'] = $true }
        Invoke-RestoreCleanup @arguments
    }

    function New-HandlerRoot {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string[]]$Copy = @())
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        foreach ($name in $Copy) { Copy-Item -LiteralPath (Join-Path $script:MockRoot "$name.ps1") -Destination (Join-Path $root "$name.ps1") }
        $root
    }

    function Write-HandlerFile {
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Text)
        [System.IO.File]::WriteAllText((Join-Path $Root "$Name.ps1"), $Text, [System.Text.UTF8Encoding]::new($false))
    }

    # A handler of a kind that a test writes itself: the bodies are the text of the two functions, and every call is recorded in the spy.
    function Write-Handler {
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Kind, [string]$TestBody = "[pscustomobject]@{ exists = `$true; proven = `$true; reason = `$null }", [string]$RemoveBody = "[pscustomobject]@{ state = 'removed'; reason = 'removed' }")
        $pascal = (($Kind -split '-') | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) }) -join ''
        $text = @"
function Add-GeneratedSpy {
    param([string]`$Text)
    `$spy = [System.AppContext]::GetData('ForgeCleanupSpy')
    if (`$null -ne `$spy) { `$null = `$spy.Add(`$Text) }
}
function Test-${pascal}Provenance {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]`$Ref, [Parameter(Mandatory)][pscustomobject]`$Context)
    Add-GeneratedSpy -Text "Test:`$(`$Ref.resourceId)"
    $TestBody
}
function Remove-${pascal}Resource {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]`$Ref, [Parameter(Mandatory)][pscustomobject]`$Context)
    Add-GeneratedSpy -Text "Remove:`$(`$Ref.resourceId)"
    $RemoveBody
}
"@
        Write-HandlerFile -Root $Root -Name $Kind -Text $text
    }

    function Assert-NothingWasCalled {
        @(Get-Spy).Count | Should -Be 0 -Because 'no handler function may run'
        $script:Arm.Log.Count | Should -Be 0 -Because 'no ARM call may be sent'
    }
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
    Restore-FakeArmExitCode -State $script:ExitCodeBefore
    Remove-FakeArmOwnModule -State $script:LibStateBefore
}

Describe 'Invoke-RestoreCleanup' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        Start-Spy
        $script:Ctx = New-TestContext
    }

    AfterEach {
        Stop-Spy
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    Context 'the first red test of the import-order rule' {

        It 'reaches the mock of az through a handler, the real Invoke-ScanAzRest and the real Invoke-CleanupDelete, with the folder of the handler as its PSScriptRoot' {
            $id = Get-Id
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.removed.Count | Should -Be 1
            Should -Invoke az -ModuleName ScanEngine.Common -Exactly -Times 3
            $roots = @(Get-Spy | Where-Object { $_.StartsWith('Root:', [System.StringComparison]::Ordinal) })
            $roots.Count | Should -Be 1
            [System.IO.Path]::GetFullPath($roots[0].Substring(5)) | Should -BeExactly ([System.IO.Path]::GetFullPath($script:MockRoot))
        }
    }

    Context 'the shape of the answer' {

        It 'answers an empty list with four empty lists' {
            $outcome = Invoke-RestoreCleanup -CleanupRefs @() -Context $script:Ctx -HandlerRoot $script:MockRoot
            @($outcome.PSObject.Properties.Name) | Should -Be @('removed', 'failed', 'skipped', 'wouldRemove')
            foreach ($name in @('removed', 'failed', 'skipped', 'wouldRemove')) {
                $outcome.$name -is [array] | Should -BeTrue
                $outcome.$name.Count | Should -Be 0
            }
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'gives every entry the members kind, resourceId and reason, in the order of the refs' {
            $first = Get-Id -Name 'stfirst'
            $second = Get-Id -Name 'stsecond'
            Add-Owned -Id $first
            Add-Owned -Id $second
            $outcome = Invoke-Cleanup -Ref @((New-Ref -Id $first), (New-Ref -Id $second))
            $outcome.removed.Count | Should -Be 2
            $outcome.removed[0].resourceId | Should -BeExactly $first
            $outcome.removed[1].resourceId | Should -BeExactly $second
            foreach ($entry in $outcome.removed) {
                @($entry.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'reason')
                $entry.kind | Should -BeExactly 'mock'
                $entry.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
            }
        }
    }

    Context 'a proven resource' {

        It 'is removed once, after its provenance was read, and the resource is gone' {
            $id = Get-Id
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.removed.Count | Should -Be 1
            $outcome.failed.Count | Should -Be 0
            $outcome.skipped.Count | Should -Be 0
            $outcome.wouldRemove.Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeFalse
            $deletes = Get-Deletes
            $deletes.Count | Should -Be 1
            $deletes[0].Path | Should -BeExactly $id
            $methods = @($script:Arm.Log | ForEach-Object { $_.Method })
            $methods[0] | Should -BeExactly 'GET'
            $methods.IndexOf('DELETE') | Should -BeGreaterThan 0
            (Get-Spy | Where-Object { $_ -notlike 'Root:*' }) | Should -Be @("Test:$id", "Remove:$id")
        }

        It 'is removed in a resource group other than the twin group of the context, because only the source and protected groups are refused' {
            $id = Get-Id -Group 'rg-other-twin'
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.removed.Count | Should -Be 1
        }

        It 'is removed with the reason of the Remove function when that is a token, and with the reason removed when it is <Name>' -ForEach $script:RemoveReasonCases {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'odd' -RemoveBody "[pscustomobject]@{ state = 'removed'; reason = $Reason }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'odd' -Id (Get-Id)) -HandlerRoot $root
            $outcome.removed.Count | Should -Be 1
            $outcome.removed[0].reason | Should -BeExactly $Removed
        }

        It 'is skipped with the reason of the Remove function when that is a token, and as not-found when it is <Name>' -ForEach $script:RemoveReasonCases {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'odd' -RemoveBody "[pscustomobject]@{ state = 'skipped'; reason = $Reason }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'odd' -Id (Get-Id)) -HandlerRoot $root
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly $Skipped
        }
    }

    Context 'a resource that is not proven' {

        It 'with no tag at all is failed as not-proven, and its Remove function is never called' {
            $id = Get-Id
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[0].detail | Should -BeExactly 'not-tagged'
            $outcome.removed.Count | Should -Be 0
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'with other tags but no run-id tag is failed as not-proven and kept' {
            $id = Get-Id
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ owner = 'someone'; environment = 'prod' }
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Deletes).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'tagged for another run is refused as not-proven and kept' {
            $id = Get-Id
            Add-Owned -Id $id -RunId $script:OtherRun
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[0].detail | Should -BeExactly 'tag-mismatch'
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'whose tag value differs from the run id only by <Name> is refused, beside the exact control that is removed' -ForEach $script:RunIdVariantCases {
            $id = Get-Id
            Add-Owned -Id $id -RunId $Variant
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Deletes).Count | Should -Be 0
            $control = Get-Id -Name 'stcontrol'
            Add-Owned -Id $control
            (Invoke-Cleanup -Ref @(New-Ref -Id $control)).removed.Count | Should -Be 1
        }

        It 'under the name DRILLID instead of drillId is not proven, because the name is matched exactly' {
            $id = Get-Id
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ DRILLID = $script:Run }
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Deletes).Count | Should -Be 0
        }

        It 'whose drillId tag is not text is failed as not-proven and kept, even when its text would be the run id: <Name>' -ForEach $script:NonTextTagCases {
            $id = Get-Id
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id
            Add-FakeArmReply -Arm $script:Arm -Method 'GET' -Pattern 'tags/default' -Body $Body
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id -RunId '12345') -Context (New-TestContext -RunId '12345')
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[0].detail | Should -BeExactly $Reason
            $outcome.removed.Count | Should -Be 0
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }
    }

    Context 'a ref that names another run' {

        It 'is run-id-mismatch for the run id <Name>, with no handler function and no ARM call, even when the resource is tagged for this run' -ForEach $script:RunIdVariantCases {
            $id = Get-Id
            Add-Owned -Id $id
            $script:Arm.Log.Clear()
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id -RunId $Variant)
            $outcome.failed.Count | Should -Be 1
            # An empty createdByRunId is a malformed ref and not the run of somebody else; either way nothing is called.
            $expected = $(if ($Variant.Length -eq 0) { 'invalid-ref' } else { 'run-id-mismatch' })
            $outcome.failed[0].reason | Should -BeExactly $expected
            Assert-NothingWasCalled
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'is processed when the run id is exactly the one of the context' {
            $id = Get-Id
            Add-Owned -Id $id
            (Invoke-Cleanup -Ref @(New-Ref -Id $id -RunId $script:Run)).removed.Count | Should -Be 1
        }
    }

    Context 'a resource of a source or protected resource group' {

        It 'in the source CELL group written as <Name> is failed as source-protected, with no handler function and no ARM call, even when it is tagged for the run' -ForEach $script:SourceGroupCases {
            $id = Get-Id -Group $Group -Name 'stsource1'
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'source-protected'
            Assert-NothingWasCalled
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'in the group of a sourceVaultId among the restored refs written as <Name> is failed as source-protected' -ForEach $script:VaultGroupCases {
            $restored = [pscustomobject]@{ kind = 'vm'; resourceId = (Get-Id -Type 'Microsoft.Compute/virtualMachines' -Name 'vmtwin'); sourceVaultId = $script:VaultId }
            $context = New-TestContext -RestoredRef @($restored)
            $id = Get-Id -Group $Group -Name 'stvault1'
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'source-protected'
            Assert-NothingWasCalled
        }

        It 'in the group rg-vault is removed when no restored ref names that vault, because the group is then not protected' {
            $id = Get-Id -Group 'rg-vault' -Name 'stvault1'
            Add-Owned -Id $id
            (Invoke-Cleanup -Ref @(New-Ref -Id $id)).removed.Count | Should -Be 1
        }

        It 'in a group named by -ProtectedResourceGroup written as <Name> is failed as source-protected' -ForEach $script:ProtectedGroupCases {
            $id = Get-Id -Group $Group -Name 'stextra1'
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id) -Protected @('rg-extra')
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'source-protected'
            Assert-NothingWasCalled
        }

        It 'in a group that no protection names is removed, as the control of the three attempts above' {
            $id = Get-Id -Group 'rg-unprotected' -Name 'stfree1'
            Add-Owned -Id $id
            (Invoke-Cleanup -Ref @(New-Ref -Id $id) -Protected @('rg-extra')).removed.Count | Should -Be 1
        }

        It 'is refused for the source group even when the same call also protects another group and lists a second ref that is removed' {
            $source = Get-Id -Group $script:SourceRg -Name 'stsource1'
            $free = Get-Id -Name 'stfree1'
            Add-Owned -Id $source
            Add-Owned -Id $free
            $outcome = Invoke-Cleanup -Ref @((New-Ref -Id $source), (New-Ref -Id $free)) -Protected @('rg-extra')
            $outcome.failed.Count | Should -Be 1
            $outcome.removed.Count | Should -Be 1
            $outcome.removed[0].resourceId | Should -BeExactly $free
            Test-FakeArmResource -Arm $script:Arm -Id $source | Should -BeTrue
        }
    }

    Context 'the subscription of a ref' {

        It 'is outside-twin-scope when it is not the subscription of the twin, with no handler function and no ARM call' {
            $id = Get-Id -Sub $script:OtherSub
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
            Assert-NothingWasCalled
        }

        It 'is the one of the twin when it is written as <Name>' -ForEach $script:SubscriptionSpellingCases {
            $id = Get-Id -Sub $Sub
            Add-Owned -Id $id
            (Invoke-Cleanup -Ref @(New-Ref -Id $id)).removed.Count | Should -Be 1
        }

        It 'is compared with Context.SubscriptionId when the context has no twin subscription' {
            $context = New-TestContext -NoTwin
            $other = Get-Id -Sub $script:OtherSub
            Add-Owned -Id $other
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $other) -Context $context
            $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
            $own = Get-Id -Name 'stown1'
            Add-Owned -Id $own
            (Invoke-Cleanup -Ref @(New-Ref -Id $own) -Context $context).removed.Count | Should -Be 1
        }

        It 'is the one of Context.Twin and not Context.SubscriptionId when both exist and differ' {
            $context = New-TestContext
            $context.SubscriptionId = $script:OtherSub
            $id = Get-Id
            Add-Owned -Id $id
            (Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context).removed.Count | Should -Be 1
        }

        # Azure compares subscription ids without regard to letter case, so the same subscription in another spelling is the twin's.
        It 'is the one of the twin when the same id is written in another letter case, because Azure compares subscription ids without regard to case: <Name>' -ForEach $script:LetterSpellingCases {
            $context = New-TestContext
            $context.Twin.SubscriptionId = $TwinSub
            $context.SubscriptionId = $TwinSub
            $id = Get-Id -Sub $RefSub
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context
            $outcome.failed.Count | Should -Be 0
            $outcome.removed.Count | Should -Be 1
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeFalse
        }

        It 'is another subscription, and outside-twin-scope, when its id differs from the twin''s by more than the letter case: <Name>' -ForEach $script:LetterOtherCases {
            $context = New-TestContext
            $context.Twin.SubscriptionId = $TwinSub
            $context.SubscriptionId = $TwinSub
            $id = Get-Id -Sub $RefSub
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
            Assert-NothingWasCalled
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }
    }

    Context 'a ref at subscription scope' {

        It 'is removed when the run id matches and the provenance proves it' {
            $id = Get-StackId
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.removed.Count | Should -Be 1
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeFalse
        }

        It 'is failed as not-proven when the provenance does not prove it' {
            $id = Get-StackId
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Deletes).Count | Should -Be 0
        }

        It 'is failed as outside-twin-scope in another subscription' {
            $id = Get-StackId -Sub $script:OtherSub
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.failed[0].reason | Should -BeExactly 'outside-twin-scope'
            Assert-NothingWasCalled
        }

        It 'is never compared with a group: no group name of the protection and no source group name stops it' {
            $context = New-TestContext
            $context.SourceCellRg = 'stack1'
            $id = Get-StackId -Name 'stack1'
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context -Protected @('stack1', 'providers', 'rg-twin', 'microsoft.resources')
            $outcome.failed.Count | Should -Be 0
            $outcome.removed.Count | Should -Be 1
        }
    }

    Context 'a malformed ref' {

        It 'is failed as invalid-ref for <Name>, with no handler function and no ARM call' -ForEach $script:InvalidRefCases {
            $resourceId = $Id.Replace('@SUB@', $script:Sub)
            $dropVariable = Get-Variable -Name Drop -ErrorAction SilentlyContinue
            $proofVariable = Get-Variable -Name ProofKind -ErrorAction SilentlyContinue
            $listVariable = Get-Variable -Name ListMember -ErrorAction SilentlyContinue
            $drop = if ($null -ne $dropVariable) { [string]$dropVariable.Value } else { '' }
            $proofKind = if ($null -ne $proofVariable) { [string]$proofVariable.Value } else { '' }
            $listMember = if ($null -ne $listVariable) { [string]$listVariable.Value } else { '' }
            $proof = switch ($proofKind) {
                'object' { @{ jobId = @{ a = 1 } } }
                'array' { @{ jobId = @('a', 'b') } }
                'array1' { @{ jobId = @('a') } }
                'arrayempty' { @{ jobId = @() } }
                'null' { @{ jobId = $null } }
                default { $null }
            }
            $ref = New-Ref -Id $resourceId -Proof $proof
            if ($drop.Length -gt 0) { $ref.PSObject.Properties.Remove($drop) }
            if ($listMember.Length -gt 0) { $ref.$listMember = @($ref.$listMember) }
            $outcome = Invoke-Cleanup -Ref @($ref)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'invalid-ref'
            Assert-NothingWasCalled
        }

        It 'is failed as invalid-ref when the kind is a number, and the others are still processed' {
            $id = Get-Id
            Add-Owned -Id $id
            $bad = New-Ref -Id (Get-Id -Name 'stbad1')
            $bad.kind = 5
            $outcome = Invoke-Cleanup -Ref @($bad, (New-Ref -Id $id))
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'invalid-ref'
            $outcome.removed.Count | Should -Be 1
        }

        It 'is failed as invalid-ref when the ref is an empty object, and the others are still processed' {
            $id = Get-Id
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @([pscustomobject]@{}, (New-Ref -Id $id))
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'invalid-ref'
            $outcome.failed[0].kind | Should -BeExactly ''
            $outcome.removed.Count | Should -Be 1
        }

        It 'is read from a dictionary as from an object' {
            $id = Get-Id
            Add-Owned -Id $id
            $dictionary = [ordered]@{ kind = 'mock'; resourceId = $id; createdByRunId = $script:Run }
            (Invoke-Cleanup -Ref @($dictionary)).removed.Count | Should -Be 1
        }
    }

    Context 'a resource that is not there, and one that only an operator can remove' {

        It 'is skipped as not-found when the resource does not exist, and nothing is deleted' {
            $id = Get-Id -Name 'stmissing1'
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id)
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
            $outcome.failed.Count | Should -Be 0
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
        }

        It 'is skipped with the reason of the handler when the handler gives a token' {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'gone' -TestBody "[pscustomobject]@{ exists = `$false; proven = `$false; reason = 'no-job-id' }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'gone' -Id (Get-Id)) -HandlerRoot $root
            $outcome.skipped[0].reason | Should -BeExactly 'no-job-id'
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
        }

        It 'is skipped as not-found when the handler gives a reason that is not a token' {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'gone' -TestBody "[pscustomobject]@{ exists = `$false; proven = `$false; reason = 'The thing is not here at all!' }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'gone' -Id (Get-Id)) -HandlerRoot $root
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        }

        It 'is skipped as not-found when the handler gives a reason that is <Name>' -ForEach $script:NotTokenReasonCases {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'gone' -TestBody "[pscustomobject]@{ exists = `$false; proven = `$false; reason = $Reason }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'gone' -Id (Get-Id)) -HandlerRoot $root
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        }

        It 'is skipped as operator-managed and never deleted' {
            $id = Get-Id
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'operator-owned' -Id $id)
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'operator-managed'
            $outcome.removed.Count | Should -Be 0
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'is skipped as not-found, not operator-managed, when the handler says that the resource does not exist' {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'gone' -TestBody "[pscustomobject]@{ exists = `$false; proven = `$false; operatorManaged = `$true }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'gone' -Id (Get-Id)) -HandlerRoot $root
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        }
    }

    Context 'a failing handler' {

        It 'does not stop the others, and no message of the handler is kept' {
            $first = Get-Id -Name 'stfirst'
            $second = Get-Id -Name 'stsecond'
            Add-Owned -Id $first
            Add-Owned -Id $second
            $thrower = Get-Id -Name 'stthrow1'
            $outcome = Invoke-Cleanup -Ref @((New-Ref -Kind 'throwing' -Id $thrower), (New-Ref -Id $first), (New-Ref -Kind 'throwing' -Id $thrower), (New-Ref -Id $second))
            $outcome.failed.Count | Should -Be 2
            foreach ($entry in $outcome.failed) { $entry.reason | Should -BeExactly 'handler-error' }
            $outcome.removed.Count | Should -Be 2
            (ConvertTo-Json -InputObject $outcome -Depth 6) | Should -Not -Match 'handler-throw-sentinel'
        }

        It 'is handler-error when the provenance function answers <Name>, and its Remove function is never called' -ForEach $script:BadAnswerCases {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'odd' -TestBody $Test
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'odd' -Id (Get-Id)) -HandlerRoot $root
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
            $outcome.removed.Count | Should -Be 0
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            (ConvertTo-Json -InputObject $outcome -Depth 6) | Should -Not -Match 'sentinel'
        }

        It 'is handler-error when the Remove function answers <Name>' -ForEach $script:BadRemoveCases {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'odd' -RemoveBody $Remove
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'odd' -Id (Get-Id)) -HandlerRoot $root
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
            $outcome.removed.Count | Should -Be 0
        }

        It 'is failed as not-proven with no detail when the provenance function gives a reason that is <Name>, and its Remove function is never called' -ForEach $script:NotTokenReasonCases {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'odd' -TestBody "[pscustomobject]@{ exists = `$true; proven = `$false; reason = $Reason }"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'odd' -Id (Get-Id)) -HandlerRoot $root
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            @($outcome.failed[0].PSObject.Properties.Name) | Should -Not -Contain 'detail' -Because 'a reason that is no token is not kept'
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
        }

        It 'is handler-error when the handler throws the typed CleanupDeleteRefused by asking to delete a resource group' {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'groupkiller' -RemoveBody "Invoke-CleanupDelete -ResourceId (`$Ref.resourceId) -ApiVersion '2021-04-01' -Context `$Context"
            $groupId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)"
            $null = Add-FakeArmResource -Arm $script:Arm -Id $groupId -Tag @{ drillId = $script:Run }
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'groupkiller' -Id $groupId) -HandlerRoot $root
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
            (Get-Deletes).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $groupId | Should -BeTrue
        }

        It 'is classified by the id of the error and never by its message: a plain error that says conflict stays handler-error' {
            $root = New-HandlerRoot
            Write-Handler -Root $root -Kind 'liar' -RemoveBody "throw 'CleanupDeleteFailed 409 conflict StatusCode 429'"
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind 'liar' -Id (Get-Id)) -HandlerRoot $root
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
        }
    }

    Context 'the refusal of a delete by the service' {

        It 'is failed as <Reason> for the status <Status>, and the next ref is still removed' -ForEach $script:StatusReasonCases {
            $faulty = Get-Id -Name "stfault$Status"
            $good = Get-Id -Name "stgood$Status"
            Add-Owned -Id $faulty
            Add-Owned -Id $good
            Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern "stfault$Status" -Status $Status -Code $Code
            $outcome = Invoke-Cleanup -Ref @((New-Ref -Id $faulty), (New-Ref -Id $good))
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly $Reason
            $outcome.failed[0].resourceId | Should -BeExactly $faulty
            $outcome.removed.Count | Should -Be 1
            $outcome.removed[0].resourceId | Should -BeExactly $good
            Test-FakeArmResource -Arm $script:Arm -Id $faulty | Should -BeTrue
            (ConvertTo-Json -InputObject $outcome -Depth 6) | Should -Not -Match 'sentinel'
        }

        It 'is failed as service-error when the service answers with no status that the wrapper can read' {
            $faulty = Get-Id -Name 'stfaultnone'
            Add-Owned -Id $faulty
            Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern 'stfaultnone' -Status 0
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $faulty)
            $outcome.failed[0].reason | Should -BeExactly 'service-error'
        }

        It 'is failed as cleanup-timeout when the resource is still there at the end of the budget' {
            $slow = Get-Id -Name 'stslow1'
            Add-Owned -Id $slow -Lag 1000000
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $slow) -Budget 1
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'cleanup-timeout'
            $outcome.removed.Count | Should -Be 0
        }
    }

    Context 'the kind and the handler file' {

        It 'is failed as no-handler for <Name>, nothing outside the handler root is loaded and nothing is called' -ForEach $script:BadKindCases {
            $root = New-HandlerRoot -Copy @('mock')
            $outside = Join-Path (Split-Path -Parent $root) 'decoy'
            $null = New-Item -ItemType Directory -Path $outside -Force
            Write-Handler -Root $outside -Kind 'evil'
            $id = Get-Id
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind $Kind -Id $id) -HandlerRoot $root
            $outcome.failed.Count | Should -Be 1
            # An empty kind is a malformed ref (a core member with no value); every other bad kind has no handler file.
            $expected = $(if ($Kind.Length -eq 0) { 'invalid-ref' } else { 'no-handler' })
            $outcome.failed[0].reason | Should -BeExactly $expected
            Assert-NothingWasCalled
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'is failed as handler-invalid for <Name>, and the handler never runs' -ForEach $script:InvalidHandlerCases {
            $root = New-HandlerRoot
            $functions = @'
function Test-ZzProvenance { [CmdletBinding()] param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context) [pscustomobject]@{ exists = $true; proven = $true } }
function Remove-ZzResource { [CmdletBinding()] param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context) [pscustomobject]@{ state = 'removed'; reason = 'removed' } }
'@
            $text = switch ($Kind) {
                'toplevel' { "[System.AppContext]::GetData('ForgeCleanupSpy').Add('toplevel-ran')`n" + $functions.Replace('Zz', 'Toplevel') }
                'onefunction' { ($functions -split "`n")[0].Replace('Zz', 'Onefunction') }
                'onlyremove' { ($functions -split "`n")[1].Replace('Zz', 'Onlyremove') }
                'nofunctions' { "# nothing here`n" }
                'parseerror' { "function Test-ParseerrorProvenance { param(`n" }
                'toplevelparam' { "param([string]`$Unused)`n" + $functions.Replace('Zz', 'Toplevelparam') }
                'usingnamespace' { "using namespace System.IO`n" + $functions.Replace('Zz', 'Usingnamespace') }
                'beginblock' { "begin { [System.AppContext]::GetData('ForgeCleanupSpy').Add('begin-ran') }`n" + $functions.Replace('Zz', 'Beginblock') }
                'wrongname' { $functions.Replace('Zz', 'Other') }
                'nocontext' { $functions.Replace('Zz', 'Nocontext').Replace(', [Parameter(Mandatory)][pscustomobject]$Context', '') }
                'noref' { $functions.Replace('Zz', 'Noref').Replace('[Parameter(Mandatory)][pscustomobject]$Ref, ', '') }
            }
            Write-HandlerFile -Root $root -Name $Kind -Text $text
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Kind $Kind -Id (Get-Id)) -HandlerRoot $root
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-invalid'
            Assert-NothingWasCalled
        }

        It 'loads a handler that holds only function definitions and more functions than the pair' {
            $root = New-HandlerRoot -Copy @('mock')
            $id = Get-Id
            Add-Owned -Id $id
            (Invoke-Cleanup -Ref @(New-Ref -Id $id) -HandlerRoot $root).removed.Count | Should -Be 1
        }

        It 'finds the core handlers from an unrelated working directory when no HandlerRoot is given' {
            $id = Get-Id -Name 'stcore1'
            Add-Owned -Id $id
            Push-Location $TestDrive
            try { $outcome = Invoke-RestoreCleanup -CleanupRefs @((New-Ref -Kind 'storage-account' -Id $id)) -Context $script:Ctx }
            finally { Pop-Location }
            $outcome.failed.Count | Should -Be 0
            $outcome.removed.Count | Should -Be 1
            $outcome.removed[0].kind | Should -BeExactly 'storage-account'
        }

        It 'resolves the default handler root from the folder of the module and not from the working directory' {
            $expected = [System.IO.Path]::GetFullPath($script:CoreRoot)
            $before = & (Get-Module RestoreProvider) { Get-RestoreCleanupRoot }
            Push-Location $TestDrive
            try { $after = & (Get-Module RestoreProvider) { Get-RestoreCleanupRoot } }
            finally { Pop-Location }
            $before | Should -BeExactly $expected
            $after | Should -BeExactly $expected
        }
    }

    Context '-WhatIf' {

        It 'deletes nothing, lists a proven ref in wouldRemove, and handles the other refs as a real run does' {
            $proven = Get-Id -Name 'stproven1'
            $unproven = Get-Id -Name 'stunproven1'
            $missing = Get-Id -Name 'stmissing1'
            Add-Owned -Id $proven
            $null = Add-FakeArmResource -Arm $script:Arm -Id $unproven
            $source = Get-Id -Group $script:SourceRg -Name 'stsource1'
            Add-Owned -Id $source
            $outcome = Invoke-Cleanup -WhatIf -Ref @((New-Ref -Id $proven), (New-Ref -Id $unproven), (New-Ref -Id $missing), (New-Ref -Id $source))
            $outcome.removed.Count | Should -Be 0
            $outcome.wouldRemove.Count | Should -Be 1
            $outcome.wouldRemove[0].resourceId | Should -BeExactly $proven
            $outcome.failed.Count | Should -Be 2
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[1].reason | Should -BeExactly 'source-protected'
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
            (Get-Deletes).Count | Should -Be 0
            @(Get-Spy | Where-Object { $_ -like 'Remove:*' }).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $proven | Should -BeTrue
        }

        It 'deletes nothing when the preference variable and not the switch asks for it, because the switch is what the function reads' {
            $id = Get-Id
            Add-Owned -Id $id
            $WhatIfPreference = $true
            try { $outcome = Invoke-RestoreCleanup -CleanupRefs @((New-Ref -Id $id)) -Context $script:Ctx -HandlerRoot $script:MockRoot -WhatIf:$WhatIfPreference }
            finally { $WhatIfPreference = $false }
            $outcome.removed.Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
        }

        It 'removes the same ref in a real run that follows, so -WhatIf changed nothing' {
            $id = Get-Id
            Add-Owned -Id $id
            $null = Invoke-Cleanup -WhatIf -Ref @(New-Ref -Id $id)
            (Invoke-Cleanup -Ref @(New-Ref -Id $id)).removed.Count | Should -Be 1
        }
    }

    Context 'a second call' {

        It 'after a full removal returns only skipped and sends no DELETE' {
            $first = Get-Id -Name 'stfirst'
            $stack = Get-StackId
            Add-Owned -Id $first
            Add-Owned -Id $stack
            $refs = @((New-Ref -Id $first), (New-Ref -Id $stack))
            (Invoke-Cleanup -Ref $refs).removed.Count | Should -Be 2
            $script:Arm.Log.Clear()
            $again = Invoke-Cleanup -Ref $refs
            $again.removed.Count | Should -Be 0
            $again.failed.Count | Should -Be 0
            $again.skipped.Count | Should -Be 2
            (Get-Deletes).Count | Should -Be 0
        }
    }

    Context 'the deadline and the budget' {

        It 'is not stopped by a DeadlineUtc of the context that is in the past, and the context of the caller is not changed' {
            $past = [datetime]::UtcNow.AddHours(-1)
            $context = New-TestContext -DeadlineUtc $past
            $id = Get-Id
            Add-Owned -Id $id
            $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context
            $outcome.removed.Count | Should -Be 1
            $context.DeadlineUtc | Should -Be $past
        }

        It 'fails the refs that are still waiting when the budget ends as cleanup-timeout, and starts none of them' {
            $root = New-HandlerRoot -Copy @('mock')
            Write-Handler -Root $root -Kind 'slow' -TestBody "Start-Sleep -Milliseconds 1400; [pscustomobject]@{ exists = `$false; proven = `$false; reason = 'not-found' }"
            $slow = New-Ref -Kind 'slow' -Id (Get-Id -Name 'stslow1')
            $later = Get-Id -Name 'stlater1'
            $last = Get-Id -Name 'stlast1'
            Add-Owned -Id $later
            Add-Owned -Id $last
            $outcome = Invoke-Cleanup -Ref @($slow, (New-Ref -Id $later), (New-Ref -Id $last)) -HandlerRoot $root -Budget 1
            $outcome.skipped.Count | Should -Be 1
            $outcome.failed.Count | Should -Be 2
            foreach ($entry in $outcome.failed) { $entry.reason | Should -BeExactly 'cleanup-timeout' }
            $outcome.failed[0].resourceId | Should -BeExactly $later
            $outcome.failed[1].resourceId | Should -BeExactly $last
            @(Get-Spy | Where-Object { $_ -like "*$later" -or $_ -like "*$last" }).Count | Should -Be 0
            (Get-Deletes).Count | Should -Be 0
        }

        It 'refuses a budget outside 1 to 3600 seconds' -ForEach @(
            @{ Budget = 0 }
            @{ Budget = 3601 }
            @{ Budget = -5 }
        ) {
            { Invoke-RestoreCleanup -CleanupRefs @() -Context $script:Ctx -HandlerRoot $script:MockRoot -BudgetSeconds $Budget } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        }

        # Get-ScanCleanupContext has the same range 1 to 3600 behind the executor, so a call with a good context is refused either way. A context
        # that the body would refuse as well shows which of the two refuses first: only the range of the executor's own parameter comes before the body.
        It 'refuses a budget of <Budget> by the range of its own parameter, before the body looks at the context' -ForEach @(
            @{ Budget = 0 }
            @{ Budget = 3601 }
        ) {
            $context = New-TestContext
            $context.RunId = ''
            { Invoke-RestoreCleanup -CleanupRefs @() -Context $context -HandlerRoot $script:MockRoot -BudgetSeconds $Budget } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        }

        It 'accepts a budget of <Budget> seconds, the two ends of the range' -ForEach @(
            @{ Budget = 1 }
            @{ Budget = 3600 }
        ) {
            $outcome = Invoke-RestoreCleanup -CleanupRefs @() -Context $script:Ctx -HandlerRoot $script:MockRoot -BudgetSeconds $Budget
            @($outcome.removed).Count + @($outcome.failed).Count + @($outcome.skipped).Count + @($outcome.wouldRemove).Count | Should -Be 0
        }
    }

    Context 'a context that cannot protect anything' {

        It 'is refused before any ref is looked at when its <Member> is <Name>' -ForEach @(
            @{ Member = 'RunId'; Name = 'empty'; Value = '' }
            @{ Member = 'SourceCellRg'; Name = 'empty'; Value = '' }
            @{ Member = 'RunId'; Name = 'a list that holds the run id'; Value = @('dr-20261022-0a1b2c3d') }
            @{ Member = 'RunId'; Name = 'an empty list'; Value = @() }
            @{ Member = 'SourceCellRg'; Name = 'a list that holds the group'; Value = @('rg-bcdr-cell-k1') }
        ) {
            $context = New-TestContext
            $context.$Member = $Value
            $id = Get-Id
            Add-Owned -Id $id
            { Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
            Assert-NothingWasCalled
        }

        It 'is refused when it has neither a twin subscription nor a subscription' {
            $context = New-TestContext -NoTwin
            $context.SubscriptionId = ''
            { Invoke-Cleanup -Ref @(New-Ref -Id (Get-Id)) -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
        }

        It 'names the source CELL group first when the subscription is missing as well and the group is <Name>' -ForEach @(
            @{ Name = 'a list that holds the group'; Value = @('rg-bcdr-cell-k1') }
            @{ Name = 'empty'; Value = '' }
        ) {
            $context = New-TestContext -NoTwin
            $context.SubscriptionId = ''
            $context.SourceCellRg = $Value
            $thrown = try { Invoke-Cleanup -Ref @(New-Ref -Id (Get-Id)) -Context $context; $null } catch { $_ }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception | Should -BeOfType ([System.ArgumentException])
            $thrown.Exception.Message | Should -Match 'SourceCellRg' -Because 'the group is checked before the subscription, for a list as for the empty text'
        }

        It 'is refused when its subscription id is a list that holds the id, and so is the subscription of its twin' {
            $context = New-TestContext -NoTwin
            $context.SubscriptionId = @($script:Sub)
            { Invoke-Cleanup -Ref @(New-Ref -Id (Get-Id)) -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
            $twinContext = New-TestContext
            $twinContext.Twin.SubscriptionId = @($script:Sub)
            $twinContext.SubscriptionId = ''
            { Invoke-Cleanup -Ref @(New-Ref -Id (Get-Id)) -Context $twinContext } | Should -Throw -ExceptionType ([System.ArgumentException])
        }

        It 'is refused when a sourceVaultId of the restored refs is not a resource id, because its group could not be protected' {
            $restored = [pscustomobject]@{ kind = 'vm'; resourceId = (Get-Id -Type 'Microsoft.Compute/virtualMachines' -Name 'vmtwin'); sourceVaultId = 'https://management.azure.com/subscriptions/x/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1' }
            $context = New-TestContext -RestoredRef @($restored)
            $id = Get-Id
            Add-Owned -Id $id
            { Invoke-Cleanup -Ref @(New-Ref -Id $id) -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
            Assert-NothingWasCalled
        }
    }
}

Describe 'Get-RestoreProtectedGroup' {

    BeforeAll {
        function Get-ProtectedGroup {
            param([Parameter(Mandatory)][pscustomobject]$Context, [string[]]$Name)
            if ($null -ne $Name) { Get-RestoreProtectedGroup -Context $Context -ProtectedResourceGroup $Name }
            else { Get-RestoreProtectedGroup -Context $Context }
        }
    }

    It 'holds the source CELL group, lower-cased, when nothing else is given' {
        $groups = Get-ProtectedGroup -Context (New-TestContext)
        @($groups) | Should -Be @('rg-bcdr-cell-k1')
    }

    It 'adds the group of each sourceVaultId among the restored refs and the given names, lower-cased and distinct' {
        $restored = @(
            [pscustomobject]@{ kind = 'vm'; resourceId = 'a'; sourceVaultId = $script:VaultId }
            [pscustomobject]@{ kind = 'vm'; resourceId = 'b'; sourceVaultId = $script:VaultId.Replace('rg-vault', 'RG-VAULT') }
            [pscustomobject]@{ kind = 'disk'; resourceId = 'c' }
            [pscustomobject]@{ kind = 'vm'; resourceId = 'd'; sourceVaultId = $null }
        )
        $groups = Get-ProtectedGroup -Context (New-TestContext -RestoredRef $restored) -Name @('RG-Extra', 'rg-extra', ' rg-other ', '')
        @($groups) | Should -Be @('rg-bcdr-cell-k1', 'rg-vault', 'rg-extra', 'rg-other')
    }

    It 'answers an array of strings even for one group' {
        $groups = Get-ProtectedGroup -Context (New-TestContext)
        $groups -is [array] | Should -BeTrue
        $groups[0] | Should -BeOfType [string]
    }

    It 'refuses a context with no source CELL group' {
        $context = New-TestContext
        $context.SourceCellRg = ''
        { Get-ProtectedGroup -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'refuses a context whose source CELL group is a list that holds the group' {
        $context = New-TestContext
        $context.SourceCellRg = @('rg-bcdr-cell-k1')
        { Get-ProtectedGroup -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'refuses a sourceVaultId that is a list that holds a resource id, because its group could not be protected' {
        $restored = @([pscustomobject]@{ kind = 'vm'; resourceId = 'a'; sourceVaultId = @($script:VaultId) })
        { Get-ProtectedGroup -Context (New-TestContext -RestoredRef $restored) } | Should -Throw -ExceptionType ([System.ArgumentException])
    }
}

Describe 'Test-RunTagProvenance' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        $script:Ctx = New-TestContext
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0
    }

    It 'proves a resource whose drillId tag is exactly the run id, through the tags API of the resource' {
        $id = Get-Id
        Add-Owned -Id $id
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id $id) -Context $script:Ctx
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeTrue
        $answer.reason | Should -BeNullOrEmpty
        $script:Arm.Log.Count | Should -Be 1
        $script:Arm.Log[0].Method | Should -BeExactly 'GET'
        $script:Arm.Log[0].Path | Should -BeExactly "$id/providers/Microsoft.Resources/tags/default"
        $script:Arm.Log[0].ApiVersion | Should -BeExactly 'api-version=2021-04-01'
    }

    It 'says not-tagged for a resource with no drillId tag' {
        $id = Get-Id
        $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ owner = 'x' }
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id $id) -Context $script:Ctx
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'not-tagged'
    }

    It 'says tag-mismatch for the run id <Name>, and proves the exact value beside it' -ForEach $script:RunIdVariantCases {
        $id = Get-Id
        Add-Owned -Id $id -RunId $Variant
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id $id) -Context $script:Ctx
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'tag-mismatch'
        $control = Get-Id -Name 'stcontrol'
        Add-Owned -Id $control
        (Test-RunTagProvenance -Ref (New-Ref -Id $control) -Context $script:Ctx).proven | Should -BeTrue
    }

    It 'compares the value with the run id of the context and not with createdByRunId of the ref' {
        $id = Get-Id
        Add-Owned -Id $id -RunId $script:OtherRun
        (Test-RunTagProvenance -Ref (New-Ref -Id $id -RunId $script:OtherRun) -Context $script:Ctx).proven | Should -BeFalse
    }

    It 'says exists false when the resource is not there' {
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id (Get-Id -Name 'stmissing1')) -Context $script:Ctx
        $answer.exists | Should -BeFalse
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'not-found'
    }

    It 'does not prove a resource whose tag value is not a string' {
        $id = Get-Id
        $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ drillId = '12345' }
        (Test-RunTagProvenance -Ref (New-Ref -Id $id) -Context $script:Ctx).proven | Should -BeFalse
    }

    # The name of the tag is matched exactly: the source says so, and Azure keeps the letter case of a tag name as it was written.
    It 'matches the tag name drillId by its exact name, as the source documents it: a tag named <Name> proves nothing and is not-tagged' -ForEach $script:TagNameCases {
        $id = Get-Id
        $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ $TagName = $script:Run }
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id $id) -Context $script:Ctx
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'not-tagged'
        $control = Get-Id -Name 'stcontrol'
        Add-Owned -Id $control
        (Test-RunTagProvenance -Ref (New-Ref -Id $control) -Context $script:Ctx).proven | Should -BeTrue
    }

    # The run id here is made of digits, so the text of a number or of a one-item array is the run id, and only the type tells them apart.
    It 'proves nothing for a drillId whose value is not text, even when its text would be the run id: <Name>' -ForEach $script:NonTextTagCases {
        $id = Get-Id
        $null = Add-FakeArmResource -Arm $script:Arm -Id $id
        Add-FakeArmReply -Arm $script:Arm -Method 'GET' -Pattern 'tags/default' -Body $Body -Times 1
        Add-FakeArmReply -Arm $script:Arm -Method 'GET' -Pattern 'tags/default' -Body '{"properties":{"tags":{"drillId":"12345"}}}' -Times 1
        $context = New-TestContext -RunId '12345'
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id $id -RunId '12345') -Context $context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly $Reason
        (Test-RunTagProvenance -Ref (New-Ref -Id $id -RunId '12345') -Context $context).proven | Should -BeTrue -Because 'the same answer with the value as text proves the run'
    }

    # The door of the module is replaced here by an answer that is made of dictionaries (the real one parses JSON into objects).
    It 'proves nothing for a drillId whose value is not text when the answer is made of dictionaries: <Name>' -ForEach $script:NonTextTagDictionaryCases {
        $id = Get-Id
        $script:DictionaryAnswer = $Answer
        Mock Invoke-RestoreAzRest -ModuleName RestoreProvider -MockWith { $script:DictionaryAnswer }
        $context = New-TestContext -RunId '12345'
        $answer = Test-RunTagProvenance -Ref (New-Ref -Id $id -RunId '12345') -Context $context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly $Reason
        $script:DictionaryAnswer = @{ properties = @{ tags = @{ drillId = '12345' } } }
        (Test-RunTagProvenance -Ref (New-Ref -Id $id -RunId '12345') -Context $context).proven | Should -BeTrue -Because 'the same answer with the value as text proves the run'
    }

    It 'rethrows a failure other than not found, and the answer is never a proof' {
        $id = Get-Id
        Add-Owned -Id $id
        Add-FakeArmFault -Arm $script:Arm -Method 'GET' -Pattern 'tags/default' -Status 500 -Code 'InternalServerError'
        $thrown = try { Test-RunTagProvenance -Ref (New-Ref -Id $id) -Context $script:Ctx; $null } catch { $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
    }

    It 'compares the tag text with the run id through the ordinal string comparison and through no culture or pattern operator' {
        $text = Get-Content -LiteralPath $script:ProviderModule -Raw
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Test-RunTagProvenance' }, $true)
        $function | Should -Not -BeNullOrEmpty
        $operators = @($function.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true) | ForEach-Object { $_.Operator.ToString() })
        $operators | Should -Not -Contain 'Ilike'
        $operators | Should -Not -Contain 'Clike'
        $operators | Should -Not -Contain 'Imatch'
        $operators | Should -Not -Contain 'Cmatch'
        $function.Body.Extent.Text | Should -Match '\[string\]::Equals\([^,\r\n]+,[^,\r\n]+,\s*\[System\.StringComparison\]::Ordinal\)'
    }

    It 'refuses a <Member> that is a list that holds the right text, before any call' -ForEach @(
        @{ Member = 'resourceId' }
        @{ Member = 'RunId' }
    ) {
        $id = Get-Id
        Add-Owned -Id $id
        $ref = New-Ref -Id $id
        $context = New-TestContext
        if ($Member -ceq 'resourceId') { $ref.resourceId = @($id) } else { $context.RunId = @($script:Run) }
        { Test-RunTagProvenance -Ref $ref -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:Arm.Log.Count | Should -Be 0
    }

    It 'refuses a ref whose resourceId is not an id, before any call' {
        { Test-RunTagProvenance -Ref (New-Ref -Id 'not-an-id') -Context $script:Ctx } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:Arm.Log.Count | Should -Be 0
    }
}

Describe 'Invoke-CleanupDelete' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        $script:Ctx = New-TestContext
        $script:Api = '2026-09-01'
        $script:ValidId = Get-Id
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0
    }

    It 'sends one DELETE and reads the resource until a read answers not found, then answers removed' {
        $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ValidId -DeleteLagReads 3
        $answer = Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx
        $answer.state | Should -BeExactly 'removed'
        $answer.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
        $methods = @($script:Arm.Log | ForEach-Object { $_.Method })
        @($methods | Where-Object { $_ -ceq 'DELETE' }).Count | Should -Be 1
        $methods[0] | Should -BeExactly 'DELETE'
        $methods.Count | Should -Be 5
        $script:Arm.Log[0].Url | Should -BeExactly "$($script:ValidId)?api-version=$($script:Api)"
        Test-FakeArmResource -Arm $script:Arm -Id $script:ValidId | Should -BeFalse
    }

    It 'answers removed when the DELETE answers with nothing (a 204) and the read then says not found' {
        $answer = Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx
        $answer.state | Should -BeExactly 'removed'
        $script:Arm.Log.Count | Should -Be 2
    }

    It 'answers skipped with the reason not-found when the DELETE itself answers 404, and reads nothing after it' {
        $script:Arm.MissingDelete = 'not-found'
        $answer = Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'not-found'
        $script:Arm.Log.Count | Should -Be 1
    }

    It 'accepts a resource id at subscription scope and a child resource id' {
        foreach ($id in @((Get-StackId), ((Get-Id -Type 'Microsoft.Network/privateDnsZones' -Name 'zone.example.test') + '/virtualNetworkLinks/link1'))) {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id
            (Invoke-CleanupDelete -ResourceId $id -ApiVersion '2018-09-01' -Context $script:Ctx).state | Should -BeExactly 'removed'
        }
    }

    It 'refuses the id <Name> with the typed CleanupDeleteRefused before any call is sent' -ForEach @(
        @{ Name = 'of a resource group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin' }
        @{ Name = 'of a resource group with a trailing slash'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/' }
        @{ Name = 'of a subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003' }
        @{ Name = 'of a resource group named providers'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/providers' }
        @{ Name = 'that ends at the providers segment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers' }
        @{ Name = 'that ends at the namespace'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage' }
        @{ Name = 'that ends at the type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts' }
        @{ Name = 'of a management group'; Id = '/providers/Microsoft.Management/managementGroups/mg1' }
        @{ Name = 'with a dot-dot segment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/..' }
        @{ Name = 'that climbs out of the resource'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x/../..' }
        @{ Name = 'with a query'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x?x=y' }
        @{ Name = 'with an ampersand'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x&y' }
        @{ Name = 'with a percent sign'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/%2e%2e' }
        @{ Name = 'with a space'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x y' }
        @{ Name = 'with a double slash'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage//storageAccounts/x' }
        @{ Name = 'with a host in front'; Id = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'with no leading slash'; Id = 'subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Name = 'with a providers segment in the group name only'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-providers-twin/storageAccounts/x' }
        @{ Name = 'that is empty'; Id = '' }
    ) {
        $thrown = try { Invoke-CleanupDelete -ResourceId $Id -ApiVersion '2026-09-01' -Context $script:Ctx; $null } catch { $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteRefused'
        $thrown.Exception.Reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
        $script:Arm.Log.Count | Should -Be 0
    }

    It 'refuses a null id with the typed CleanupDeleteRefused and a resource group id with the reason scope-not-deletable' {
        $thrown = try { Invoke-CleanupDelete -ResourceId $null -ApiVersion '2026-09-01' -Context $script:Ctx; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteRefused'
        $group = try { Invoke-CleanupDelete -ResourceId "/subscriptions/$($script:Sub)/resourceGroups/rg-twin" -ApiVersion '2026-09-01' -Context $script:Ctx; $null } catch { $_ }
        $group.Exception.Reason | Should -BeExactly 'scope-not-deletable'
        $subscription = try { Invoke-CleanupDelete -ResourceId "/subscriptions/$($script:Sub)" -ApiVersion '2026-09-01' -Context $script:Ctx; $null } catch { $_ }
        $subscription.Exception.Reason | Should -BeExactly 'scope-not-deletable'
        $script:Arm.Log.Count | Should -Be 0
    }

    It 'refuses an id whose provider namespace has <Name> with the typed CleanupDeleteRefused and the reason invalid-resource-id before any call is sent' -ForEach $script:BadNamespaceCases {
        $thrown = try { Invoke-CleanupDelete -ResourceId "/subscriptions/$($script:Sub)/resourceGroups/rg-twin/providers/$Namespace/storageAccounts/x" -ApiVersion '2026-09-01' -Context $script:Ctx; $null } catch { $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteRefused'
        $thrown.Exception.Reason | Should -BeExactly 'invalid-resource-id'
        $script:Arm.Log.Count | Should -Be 0
    }

    It 'accepts a provider namespace of three parts that holds a digit, so the namespace is refused by its form and not by its length' {
        $id = Get-Id -Type 'Contoso2.Backup.Vaults/vaults' -Name 'vault1'
        $null = Add-FakeArmResource -Arm $script:Arm -Id $id
        (Invoke-CleanupDelete -ResourceId $id -ApiVersion '2026-09-01' -Context $script:Ctx).state | Should -BeExactly 'removed'
    }

    It 'refuses the api-version <Name> with the typed CleanupDeleteRefused before any call is sent' -ForEach @(
        @{ Name = 'that is empty'; Api = '' }
        @{ Name = 'with a one-digit month'; Api = '2026-9-01' }
        @{ Name = 'with a query parameter'; Api = '2026-09-01&x=1' }
        @{ Name = 'that is a word'; Api = 'latest' }
        @{ Name = 'with a trailing space'; Api = '2026-09-01 ' }
        @{ Name = 'with a trailing line feed'; Api = "2026-09-01`n" }
    ) {
        $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $Api -Context $script:Ctx; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteRefused'
        $thrown.Exception.Reason | Should -BeExactly 'invalid-api-version'
        $script:Arm.Log.Count | Should -Be 0
    }

    It 'refuses a null api-version with the typed CleanupDeleteRefused' {
        $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $null -Context $script:Ctx; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteRefused'
    }

    It 'throws the typed CleanupDeleteFailed with the status and the service code, never the message or body of the answer, for the status <Status>' -ForEach $script:StatusReasonCases {
        $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ValidId
        Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern 'sttwin1' -Status $Status -Code $Code
        $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $thrown.Exception.StatusCode | Should -Be $Status
        $thrown.Exception.ServiceErrorCode | Should -BeExactly $Code
        $thrown.Exception.Message | Should -Not -Match 'sentinel'
        $thrown.Exception.ToString() | Should -Not -Match 'sentinel'
        ($thrown | Out-String) | Should -Not -Match 'sentinel'
    }

    It 'carries an empty service code when the answer has none, and a null status when the wrapper cannot read one' {
        $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ValidId
        Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern 'sttwin1' -Status 403 -Code '' -Times 1
        $withStatus = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx; $null } catch { $_ }
        $withStatus.Exception.StatusCode | Should -Be 403
        $withStatus.Exception.ServiceErrorCode | Should -BeExactly ''
        Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern 'sttwin1' -Status 0 -Times 1
        $noStatus = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx; $null } catch { $_ }
        $noStatus.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $noStatus.Exception.StatusCode | Should -BeNullOrEmpty
    }

    It 'throws CleanupDeleteFailed with the status of a failing read while it waits' {
        $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ValidId -DeleteLagReads 5
        Add-FakeArmFault -Arm $script:Arm -Method 'GET' -Pattern 'sttwin1' -Status 500 -Code 'InternalServerError'
        $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $script:Ctx; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $thrown.Exception.StatusCode | Should -Be 500
    }

    It 'throws CleanupDeleteFailed with the status 202 when the resource is still there at the DeadlineUtc of the context' {
        $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ValidId -DeleteLagReads 1000000
        $context = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1))
        $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $context; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $thrown.Exception.StatusCode | Should -Be 202
        $thrown.Exception.ServiceErrorCode | Should -BeExactly ''
        (Get-FakeArmCall -Arm $script:Arm -Method 'DELETE').Count | Should -Be 1
    }

    It 'throws CleanupDeleteFailed with the status 202 and sends nothing when the deadline passed before the DELETE' {
        $context = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
        $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context $context; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $thrown.Exception.StatusCode | Should -Be 202
        $script:Arm.Log.Count | Should -Be 0
    }

    It 'waits 300 seconds when the context has no DeadlineUtc, and the test seam shortens that to one second' {
        $default = & (Get-Module RestoreProvider) { Get-CleanupDeleteTiming }
        $default.DefaultBudgetSeconds | Should -Be 300
        & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script }
        try {
            $unset = & (Get-Module RestoreProvider) { Get-CleanupDeleteTiming }
            $unset.PollSeconds | Should -Be 5
            $unset.DefaultBudgetSeconds | Should -Be 300
        }
        finally { & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } } }
        & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 1 } }
        try {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ValidId -DeleteLagReads 1000000
            $thrown = try { Invoke-CleanupDelete -ResourceId $script:ValidId -ApiVersion $script:Api -Context (New-TestContext); $null } catch { $_ }
            $thrown.Exception.StatusCode | Should -Be 202
        }
        finally { & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } } }
    }

    It 'is the only place of the module that sends a DELETE, and no core handler sends one itself' {
        $tokens = $null
        $errors = $null
        $moduleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderModule, [ref]$tokens, [ref]$errors)
        $literals = @($moduleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -ceq 'DELETE' }, $true))
        $literals.Count | Should -Be 1
        $owner = $literals[0].Parent
        while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
        $owner.Name | Should -BeExactly 'Invoke-CleanupDelete'
        # The four core handlers by name: the folder also holds the handlers of the other groups, and aks-namespace.ps1 holds the kubectl verb 'delete' (the group of that handler has its own scan for it).
        foreach ($name in @('private-dns-zone.ps1', 'private-endpoint.ps1', 'role-assignment.ps1', 'storage-account.ps1')) {
            $handlerAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:CoreRoot $name), [ref]$tokens, [ref]$errors)
            @($handlerAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -ieq 'DELETE' }, $true)).Count | Should -Be 0 -Because $name
        }
    }
}

Describe 'Invoke-RestoreProvider with the real executor' {

    BeforeAll {
        function Write-FailingProvider {
            param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Body)
            $text = "param([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight)`nif (`$Preflight) { return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = `$null }) } }`n$Body`n"
            [System.IO.File]::WriteAllText((Join-Path $Root 'failing.ps1'), $text, [System.Text.UTF8Encoding]::new($false))
        }

        # A child pwsh that cannot ask a question: -NonInteractive, standard input closed at once, and a time limit that stops it. A question that this process could not answer would
        # wait for a keyboard in a console, so the code that may ask one runs here and never in the Pester process.
        function Invoke-NonInteractiveChild {
            param([Parameter(Mandatory)][string]$Script, [string[]]$ScriptArgument = @(), [hashtable]$Environment = @{}, [ValidateRange(1, 600)][int]$TimeoutSeconds = 180)
            $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
            foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $Script) + @($ScriptArgument)) { $start.ArgumentList.Add($argument) }
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.RedirectStandardInput = $true
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            foreach ($name in $Environment.Keys) { $start.Environment[[string]$name] = [string]$Environment[$name] }
            $process = [System.Diagnostics.Process]::new()
            $process.StartInfo = $start
            try {
                if (-not $process.Start()) { throw [System.InvalidOperationException]::new('The child process did not start.') }
                $process.StandardInput.Close()
                $standardOutput = $process.StandardOutput.ReadToEndAsync()
                $standardError = $process.StandardError.ReadToEndAsync()
                if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
                    $process.Kill($true)
                    throw [System.TimeoutException]::new("The child did not finish within $TimeoutSeconds seconds and was stopped.")
                }
                $process.WaitForExit()
                [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $standardOutput.GetAwaiter().GetResult(); ErrorOutput = $standardError.GetAwaiter().GetResult() }
            }
            finally { $process.Dispose() }
        }

        # A handler of a kind that a group may well write: its wrapper asks ShouldProcess at ConfirmImpact High (the executor asks its own question at the default impact, Medium, which a
        # default $ConfirmPreference never turns into a prompt) and it leaves a file where @MARKER@ is when it removes.
        $script:HighImpactHandlerText = @'
function Test-HighImpactThingProvenance {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}
function Remove-HighImpactThingResource {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)
    if (-not $PSCmdlet.ShouldProcess([string]$Ref.resourceId, 'Remove the high-impact thing')) { return [pscustomobject]@{ state = 'skipped'; reason = 'declined' } }
    [System.IO.File]::WriteAllText('@MARKER@', 'removed')
    [pscustomobject]@{ state = 'removed'; reason = 'removed' }
}
'@

        # The script of the child: it imports the real module, replaces in its own copy of the module the one function that gives the default handler folder (the child and not this process, so
        # nothing is shared), runs Invoke-RestoreProvider for the provider that fails, and writes the error id and the number of refs that the raised result still holds.
        $script:ChildRunnerText = @'
param(
    [Parameter(Mandatory)][string]$ModulePath, [Parameter(Mandatory)][string]$ProviderRoot, [Parameter(Mandatory)][string]$ResultPath,
    [Parameter(Mandatory)][string]$Subscription, [Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$SourceCellRg, [Parameter(Mandatory)][string]$TwinRg
)
$ErrorActionPreference = 'Stop'
function global:az { throw 'az was called by a test that must never call it' }
Import-Module $ModulePath -Force
& (Get-Module RestoreProvider) { function script:Get-RestoreCleanupRoot { $env:FORGE_TEST_HANDLER_ROOT } }
$context = [pscustomobject]@{
    Stage = 'restore'; RunId = $RunId; SubscriptionId = $Subscription; Region = 'westus'; SourceCellRg = $SourceCellRg; TwinRg = $TwinRg
    Twin = [pscustomobject]@{ SubscriptionId = $Subscription; ResourceGroup = $TwinRg; Region = 'westus'; VnetId = $null }
    Restore = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = @() }
    Manifest = $null; DeadlineUtc = $null
}
$plan = [pscustomobject]@{ chosen = 'failing'; chosenKind = 'native'; skipped = @(); warnings = @() }
$thrown = $null
try { $null = Invoke-RestoreProvider -Plan $plan -Context $context -ProviderRoot $ProviderRoot }
catch { $thrown = $_ }
$errorId = $(if ($null -ne $thrown) { $thrown.FullyQualifiedErrorId } else { '' })
$left = $(if ($null -ne $thrown -and $thrown.Exception.GetType().Name -ceq 'RestoreProviderError') { @($thrown.Exception.Result.cleanupRefs).Count } else { -1 })
[System.IO.File]::WriteAllText($ResultPath, (ConvertTo-Json -InputObject ([ordered]@{ error = $errorId; left = $left }) -Compress))
'@
    }

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        Start-Spy
        $script:Ctx = New-TestContext
        $script:Ctx.Restore.CleanupRefs = [System.Collections.Generic.List[object]]::new()
        $script:ProviderRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:ProviderRoot -Force
    }

    AfterEach {
        Stop-Spy
        $script:Arm.Violations.Count | Should -Be 0
    }

    It 'removes what the failed call created through the real executor, so no ref is left in the partial result, and the executor ran from inside the provider scope' {
        $id = Get-Id -Name 'stcreated1'
        Add-Owned -Id $id
        $createdText = "`$null = Add-RestoreCleanupRef -Context `$Context -Kind 'storage-account' -ResourceId '$id'`nthrow 'the creation failed'"
        Write-FailingProvider -Root $script:ProviderRoot -Body $createdText
        $plan = [pscustomobject]@{ chosen = 'failing'; chosenKind = 'native'; skipped = @(); warnings = @() }
        $thrown = try { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:ProviderRoot; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        @($thrown.Exception.Result.cleanupRefs).Count | Should -Be 0
        Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeFalse
    }

    It 'keeps in the partial result a ref whose delete the service refused, and the call that failed is still reported' {
        $id = Get-Id -Name 'stkeep1'
        Add-Owned -Id $id
        Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern 'stkeep1' -Status 403 -Code 'AuthorizationFailed'
        $body = "`$null = Add-RestoreCleanupRef -Context `$Context -Kind 'storage-account' -ResourceId '$id'`nthrow 'the creation failed'"
        Write-FailingProvider -Root $script:ProviderRoot -Body $body
        $plan = [pscustomobject]@{ chosen = 'failing'; chosenKind = 'native'; skipped = @(); warnings = @() }
        $thrown = try { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:ProviderRoot; $null } catch { $_ }
        @($thrown.Exception.Result.cleanupRefs).Count | Should -Be 1
        @($thrown.Exception.Result.cleanupRefs)[0].resourceId | Should -BeExactly $id
        (Get-FakeArmCall -Arm $script:Arm -Method 'DELETE').Count | Should -Be 1 -Because 'the executor ran and the service refused its delete'
        Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
    }

    It 'keeps in the partial result a ref that the executor refused, whatever shape its <Member> has: <Name>' -ForEach $script:MalformedRefShapeCases {
        $body = "return [pscustomobject]@{ failure = [pscustomobject]@{ reason = 'vault-identity'; detail = 'the vault has no identity' }; cleanupRefs = @([pscustomobject]@{ kind = $KindText; resourceId = $IdText; createdByRunId = `$Context.RunId }) }"
        Write-FailingProvider -Root $script:ProviderRoot -Body $body
        $plan = [pscustomobject]@{ chosen = 'failing'; chosenKind = 'native'; skipped = @(); warnings = @() }
        $thrown = try { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:ProviderRoot; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        @($thrown.Exception.Result.cleanupRefs).Count | Should -Be 1 -Because 'the executor refused the ref as invalid-ref and removed nothing, so the ref is still to be cleaned up and the result says so'
        (Get-FakeArmCall -Arm $script:Arm -Method 'DELETE').Count | Should -Be 0 -Because 'a ref that is no ref is refused before any call'
    }

    It 'lets a provider script call the executor itself from a finally block, because no function it reaches reads a variable of the module scope' {
        $id = Get-Id -Name 'stfinally1'
        Add-Owned -Id $id
        $body = @"
`$null = Add-RestoreCleanupRef -Context `$Context -Kind 'storage-account' -ResourceId '$id'
try { throw 'the creation failed' }
finally { `$script:CleanupOutcome = Invoke-RestoreCleanup -CleanupRefs @(`$Context.Restore.CleanupRefs) -Context `$Context }
"@
        Write-FailingProvider -Root $script:ProviderRoot -Body $body
        $plan = [pscustomobject]@{ chosen = 'failing'; chosenKind = 'native'; skipped = @(); warnings = @() }
        $thrown = try { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:ProviderRoot; $null } catch { $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeFalse
        @($thrown.Exception.Result.cleanupRefs).Count | Should -Be 0
    }

    It 'removes the ref of a handler whose wrapper asks a question at ConfirmImpact High when the provider fails in a run that nobody can answer: the second line of defence passes -Confirm:$false (a child pwsh -NonInteractive, so that no question can wait for a keyboard)' {
        $handlerRoot = New-HandlerRoot
        $marker = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.removed')
        Write-HandlerFile -Root $handlerRoot -Name 'high-impact-thing' -Text $script:HighImpactHandlerText.Replace('@MARKER@', $marker.Replace("'", "''"))
        $id = Get-Id -Name 'sthigh1'
        Write-FailingProvider -Root $script:ProviderRoot -Body "`$null = Add-RestoreCleanupRef -Context `$Context -Kind 'high-impact-thing' -ResourceId '$id'`nthrow 'the creation failed'"
        $runner = Join-Path $TestDrive 'run-failing-provider.ps1'
        [System.IO.File]::WriteAllText($runner, $script:ChildRunnerText, [System.Text.UTF8Encoding]::new($false))
        $resultPath = Join-Path $TestDrive 'child-result.json'
        $arguments = @('-ModulePath', $script:ProviderModule, '-ProviderRoot', $script:ProviderRoot, '-ResultPath', $resultPath, '-Subscription', $script:Sub, '-RunId', $script:Run, '-SourceCellRg', $script:SourceRg, '-TwinRg', $script:TwinRg)
        $child = Invoke-NonInteractiveChild -Script $runner -ScriptArgument $arguments -Environment @{ FORGE_TEST_HANDLER_ROOT = $handlerRoot }
        $child.ExitCode | Should -Be 0 -Because "the child has to end by itself (standard error: $($child.ErrorOutput))"
        $result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
        $result.error | Should -BeExactly 'RestoreProviderError'
        Test-Path -LiteralPath $marker | Should -BeTrue -Because 'the handler ran: a question that nobody can answer was not asked of the second line of defence'
        $result.left | Should -Be 0 -Because 'the ref was removed, so none is left in the partial result'
    }
}
