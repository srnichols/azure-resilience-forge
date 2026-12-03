#Requires -Version 7.4
#Requires -Modules Pester

# The parity of Invoke-StageModules -Stage scan with Invoke-ScanEngines of the scan foundation.
# One set of fixture modules (each <id>.ps1 is valid as a scan engine and as a stage module: it returns a scan result of schemaVersion 1.0, which the
# stage orchestrator accepts for the stage scan) and one set of decisions (enabled, recommended, weight, mode, required, class, options) go through both
# orchestrators, and what each one did is compared as text: the order in which the modules ran, the ids of the results that each module received in
# PriorResults (only the ai-triage modules get any), the order and the state of results[], the three lists of coverage, the whole gate object, the
# diagnostics and the files that were written. The matrix below is written out in this file, case by case, and each case also states what the run must
# say, so that two orchestrators that are wrong in the same way do not pass. Get-StageGateOutcome is held against Get-ScanGateOutcome over the cross
# product of mode, required, state and severity. Nothing here calls Azure: Resolve-TwinContext is mocked and no fixture module reads anything.

BeforeDiscovery {
    # The cross product of the gate truth table; the expectation is the module's own answer (the comparison is between the two functions), and the rows
    # that the truth table of the scan foundation names are asserted apart, with their outcome written out.
    $script:GateCombination = foreach ($combinationMode in @('gate', 'advisory')) {
        foreach ($combinationRequired in @($true, $false)) {
            foreach ($combinationState in @('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')) {
                foreach ($combinationSeverity in @('', 'info', 'low', 'medium', 'high', 'critical')) {
                    @{ Mode = $combinationMode; Required = $combinationRequired; State = $combinationState; Severity = $combinationSeverity }
                }
            }
        }
    }

    # The rows of the gate truth table of the scan foundation, each with its verdict. A weight is no input of a gate function, so
    # the weight of each row is carried by the run-level cases below.
    $script:GateRowVerdict = @(
        @{ Label = 'required, partial'; Mode = 'gate'; Required = $true; State = 'partial'; Severity = ''; Outcome = 'failed'; Reasons = 'required-incomplete:m-x' }
        @{ Label = 'required, unavailable'; Mode = 'gate'; Required = $true; State = 'unavailable'; Severity = ''; Outcome = 'failed'; Reasons = 'required-incomplete:m-x' }
        @{ Label = 'required, skipped (the same as partial)'; Mode = 'gate'; Required = $true; State = 'skipped'; Severity = ''; Outcome = 'failed'; Reasons = 'required-incomplete:m-x' }
        @{ Label = 'required, complete'; Mode = 'gate'; Required = $true; State = 'complete'; Severity = ''; Outcome = 'passed'; Reasons = '' }
        @{ Label = 'required, not-applicable (neither met nor failed)'; Mode = 'gate'; Required = $true; State = 'not-applicable'; Severity = ''; Outcome = 'passed'; Reasons = '' }
        @{ Label = 'advisory, required, unavailable'; Mode = 'advisory'; Required = $true; State = 'unavailable'; Severity = ''; Outcome = 'passed'; Reasons = '' }
        @{ Label = 'advisory, required, partial, with a critical finding'; Mode = 'advisory'; Required = $true; State = 'partial'; Severity = 'critical'; Outcome = 'passed'; Reasons = '' }
        @{ Label = 'gate, not required, complete, with a high finding'; Mode = 'gate'; Required = $false; State = 'complete'; Severity = 'high'; Outcome = 'failed'; Reasons = 'gate-finding:m-x' }
        @{ Label = 'gate, required, partial, with a critical finding (both reasons, gate-finding first)'; Mode = 'gate'; Required = $true; State = 'partial'; Severity = 'critical'; Outcome = 'failed'; Reasons = 'gate-finding:m-x,required-incomplete:m-x' }
        @{ Label = 'gate, not required, complete, with a medium finding'; Mode = 'gate'; Required = $false; State = 'complete'; Severity = 'medium'; Outcome = 'passed'; Reasons = '' }
    )

    # What each fixture module can be told to do. Every key of a module spec is optional: Id (required), State (the coverage state it returns: complete,
    # partial, unavailable, unavailable-timeout, skipped, not-applicable), Finding (the severity of one finding), Fault (what goes wrong, see the module
    # text), Class, Weight (the weight of the descriptor, and of the row), NoWeight (the descriptor and the row name no weight), Enabled, Recommended
    # (the default of the descriptor for the CELL type), Mode, Required and NoScript (the script is not written).
    $script:ParityCase = @(
        # ---- the shape of a run
        @{ Name = 'an empty profile'; Modules = @(); Expect = @{ Order = ''; Results = ''; Recommended = ''; Incomplete = ''; Required = ''; Gate = 'passed|'; Files = '' } }
        @{ Name = 'one module'; Modules = @(@{ Id = 'a-one' }); Expect = @{ Order = 'a-one|'; Results = 'a-one:complete'; Recommended = 'a-one'; Incomplete = ''; Required = ''; Gate = 'passed|'; Files = 'a-one.json' } }
        @{ Name = 'ai-triage modules only'; Modules = @(@{ Id = 'b-triage'; Class = 'ai-triage'; State = 'partial' }, @{ Id = 'a-triage'; Class = 'ai-triage' })
            Expect = @{ Order = 'a-triage|;b-triage|a-triage'; Results = 'a-triage:complete,b-triage:partial:timeout'; Incomplete = 'b-triage'; Gate = 'passed|' } }
        @{ Name = 'an ai-triage module that sorts first runs after the plain ones and is the only one that sees their results'
            Modules = @(@{ Id = 'a-triage'; Class = 'ai-triage' }, @{ Id = 'c-plain' }, @{ Id = 'b-plain' })
            Expect = @{ Order = 'b-plain|;c-plain|;a-triage|b-plain,c-plain'; Results = 'a-triage:complete,b-plain:complete,c-plain:complete'; Recommended = 'a-triage,b-plain,c-plain' } }
        @{ Name = 'two ai-triage modules see the plain modules and the earlier triage module, a module that threw included, and not the one that is switched off'
            Modules = @(@{ Id = 'z-triage'; Class = 'ai-triage' }, @{ Id = 'm-plain' }, @{ Id = 'a-triage'; Class = 'ai-triage' }, @{ Id = 'd-off'; Enabled = $false }, @{ Id = 'c-throws'; Fault = 'throw' }, @{ Id = 'b-plain' })
            Expect = @{ Order = 'b-plain|;c-throws|;m-plain|;a-triage|b-plain,c-throws,m-plain;z-triage|b-plain,c-throws,m-plain,a-triage'
                Results = 'a-triage:complete,b-plain:complete,c-throws:unavailable:engine-error,d-off:skipped:disabled,m-plain:complete,z-triage:complete' } }
        @{ Name = 'ids that a culture would sort another way (a hyphen, a digit and a letter) are run and listed in ordinal order'
            Modules = @(@{ Id = 'ab' }, @{ Id = 'a1' }, @{ Id = 'a-z' })
            Expect = @{ Order = 'a-z|;a1|;ab|'; Results = 'a-z:complete,a1:complete,ab:complete'; Recommended = 'a-z,a1,ab' } }

        # ---- the gate rows (one run for each row; the weight goes with the row)
        @{ Name = 'a required gate module of weight 3 that is partial'; Modules = @(@{ Id = 'm-x'; State = 'partial'; Mode = 'gate'; Required = $true; Weight = 3 })
            Expect = @{ Results = 'm-x:partial:timeout'; Incomplete = 'm-x'; Required = 'm-x'; Gate = 'failed|required-incomplete:m-x' } }
        @{ Name = 'a required gate module of weight 0 that is unavailable blocks as one of weight 3 (it is outside the denominator of the score and in requiredIncomplete)'
            Modules = @(@{ Id = 'm-x'; State = 'unavailable'; Mode = 'gate'; Required = $true; Weight = 0 })
            Expect = @{ Results = 'm-x:unavailable:customer-config'; Incomplete = ''; Required = 'm-x'; Gate = 'failed|required-incomplete:m-x' } }
        @{ Name = 'a required gate module of weight 0 that is complete'; Modules = @(@{ Id = 'm-x'; Mode = 'gate'; Required = $true; Weight = 0 })
            Expect = @{ Results = 'm-x:complete'; Incomplete = ''; Required = ''; Gate = 'passed|' } }
        @{ Name = 'a required gate module of weight 3 that is not-applicable'; Modules = @(@{ Id = 'm-x'; State = 'not-applicable'; Mode = 'gate'; Required = $true; Weight = 3 })
            Expect = @{ Results = 'm-x:not-applicable:no-matching-workload'; Incomplete = ''; Required = ''; Gate = 'passed|' } }
        @{ Name = 'a required gate module of weight 0 that is not-applicable'; Modules = @(@{ Id = 'm-x'; State = 'not-applicable'; Mode = 'gate'; Required = $true; Weight = 0 })
            Expect = @{ Results = 'm-x:not-applicable:no-matching-workload'; Incomplete = ''; Required = ''; Gate = 'passed|' } }
        @{ Name = 'an advisory module of weight 3 that is unavailable'; Modules = @(@{ Id = 'm-x'; State = 'unavailable'; Weight = 3 })
            Expect = @{ Results = 'm-x:unavailable:customer-config'; Incomplete = 'm-x'; Required = ''; Gate = 'passed|' } }
        @{ Name = 'an advisory module of weight 0 that is unavailable'; Modules = @(@{ Id = 'm-x'; State = 'unavailable'; Weight = 0 })
            Expect = @{ Incomplete = ''; Required = ''; Gate = 'passed|' } }
        @{ Name = 'a required gate module that the module itself reports as skipped'; Modules = @(@{ Id = 'm-x'; State = 'skipped'; Mode = 'gate'; Required = $true })
            Expect = @{ Results = 'm-x:skipped:customer-config'; Incomplete = 'm-x'; Required = 'm-x'; Gate = 'failed|required-incomplete:m-x' } }
        @{ Name = 'a gate module with a high finding'; Modules = @(@{ Id = 'm-x'; Finding = 'high'; Mode = 'gate' })
            Expect = @{ Results = 'm-x:complete'; Incomplete = ''; Required = ''; Gate = 'failed|gate-finding:m-x' } }
        @{ Name = 'a required gate module that is partial and has a critical finding fails both ways, gate-finding first'; Modules = @(@{ Id = 'm-x'; State = 'partial'; Finding = 'critical'; Mode = 'gate'; Required = $true })
            Expect = @{ Required = 'm-x'; Gate = 'failed|gate-finding:m-x,required-incomplete:m-x' } }
        @{ Name = 'an advisory module with a critical finding never blocks'; Modules = @(@{ Id = 'm-x'; Finding = 'critical' }); Expect = @{ Gate = 'passed|' } }
        @{ Name = 'a gate module with a medium finding does not block'; Modules = @(@{ Id = 'm-x'; Finding = 'medium'; Mode = 'gate' }); Expect = @{ Gate = 'passed|' } }
        @{ Name = 'every row of the truth table in one run, with their reasons in id order'
            Modules = @(
                @{ Id = 'a-req-w3-partial'; State = 'partial'; Mode = 'gate'; Required = $true; Weight = 3 }
                @{ Id = 'b-req-w0-unavailable'; State = 'unavailable'; Mode = 'gate'; Required = $true; Weight = 0 }
                @{ Id = 'c-req-w0-complete'; Mode = 'gate'; Required = $true; Weight = 0 }
                @{ Id = 'd-req-w3-na'; State = 'not-applicable'; Mode = 'gate'; Required = $true; Weight = 3 }
                @{ Id = 'e-req-w0-na'; State = 'not-applicable'; Mode = 'gate'; Required = $true; Weight = 0 }
                @{ Id = 'f-adv-w3-unavailable'; State = 'unavailable'; Weight = 3 }
                @{ Id = 'g-adv-w0-unavailable'; State = 'unavailable'; Weight = 0 }
                @{ Id = 'h-gate-high'; Finding = 'high'; Mode = 'gate' }
            )
            Expect = @{ Incomplete = 'a-req-w3-partial,f-adv-w3-unavailable'; Required = 'a-req-w3-partial,b-req-w0-unavailable'
                Gate = 'failed|required-incomplete:a-req-w3-partial,required-incomplete:b-req-w0-unavailable,gate-finding:h-gate-high' } }

        # ---- recommended and enabled
        @{ Name = 'a recommended module that the profile switched off, required and gate, gets a skipped(disabled) result and blocks'
            Modules = @(@{ Id = 'm-x'; Enabled = $false; Mode = 'gate'; Required = $true })
            Expect = @{ Order = ''; Results = 'm-x:skipped:disabled'; Recommended = 'm-x'; Incomplete = 'm-x'; Required = 'm-x'; Gate = 'failed|required-incomplete:m-x'; Files = 'm-x.json' } }
        @{ Name = 'a recommended module that the profile switched off, advisory, gets a skipped result and does not block'
            Modules = @(@{ Id = 'm-x'; Enabled = $false })
            Expect = @{ Results = 'm-x:skipped:disabled'; Recommended = 'm-x'; Incomplete = 'm-x'; Required = ''; Gate = 'passed|' } }
        @{ Name = 'a recommended module of weight 0 that the profile switched off, required and gate: a result, recommended, not incomplete, and it blocks'
            Modules = @(@{ Id = 'm-x'; Enabled = $false; Mode = 'gate'; Required = $true; Weight = 0 })
            Expect = @{ Results = 'm-x:skipped:disabled'; Recommended = 'm-x'; Incomplete = ''; Required = 'm-x'; Gate = 'failed|required-incomplete:m-x' } }
        @{ Name = 'a module that the descriptor does not recommend and the profile switched on runs, is not recommended and is incomplete when it is'
            Modules = @(@{ Id = 'm-x'; Recommended = $false; State = 'partial' })
            Expect = @{ Order = 'm-x|'; Results = 'm-x:partial:timeout'; Recommended = ''; Incomplete = 'm-x'; Required = ''; Gate = 'passed|' } }
        @{ Name = 'a module that the descriptor does not recommend and the profile switched on, required and gate, blocks when it is unavailable'
            Modules = @(@{ Id = 'm-x'; Recommended = $false; State = 'unavailable'; Mode = 'gate'; Required = $true })
            Expect = @{ Recommended = ''; Incomplete = 'm-x'; Required = 'm-x'; Gate = 'failed|required-incomplete:m-x' } }
        @{ Name = 'a module that is not recommended and is switched off, required and gate, has no result and no file and cannot block'
            Modules = @(@{ Id = 'm-x'; Recommended = $false; Enabled = $false; Mode = 'gate'; Required = $true })
            Expect = @{ Order = ''; Results = ''; Recommended = ''; Incomplete = ''; Required = ''; Gate = 'passed|'; Files = '' } }
        @{ Name = 'a module of each kind in one run: on and recommended, off and recommended, on and not recommended, off and not recommended'
            Modules = @(
                @{ Id = 'a-on-rec' }
                @{ Id = 'b-off-rec'; Enabled = $false; Mode = 'gate'; Required = $true }
                @{ Id = 'c-on-plain'; Recommended = $false; State = 'partial' }
                @{ Id = 'd-off-plain'; Recommended = $false; Enabled = $false; Mode = 'gate'; Required = $true }
            )
            Expect = @{ Order = 'a-on-rec|;c-on-plain|'; Results = 'a-on-rec:complete,b-off-rec:skipped:disabled,c-on-plain:partial:timeout'; Recommended = 'a-on-rec,b-off-rec'; Incomplete = 'b-off-rec,c-on-plain'
                Required = 'b-off-rec'; Gate = 'failed|required-incomplete:b-off-rec'; Files = 'a-on-rec.json,b-off-rec.json,c-on-plain.json' } }

        # ---- the states a module reports
        @{ Name = 'not-applicable, partial, unavailable(timeout) and skipped, reported by the modules themselves'
            Modules = @(@{ Id = 'a-na'; State = 'not-applicable'; Mode = 'gate'; Required = $true }, @{ Id = 'b-partial'; State = 'partial' }, @{ Id = 'c-timeout'; State = 'unavailable-timeout' }, @{ Id = 'd-skipped'; State = 'skipped'; Mode = 'gate'; Required = $true })
            Expect = @{ Results = 'a-na:not-applicable:no-matching-workload,b-partial:partial:timeout,c-timeout:unavailable:timeout,d-skipped:skipped:customer-config'; Incomplete = 'b-partial,c-timeout,d-skipped'
                Required = 'd-skipped'; Gate = 'failed|required-incomplete:d-skipped' } }

        # ---- what the orchestrator replaces (a module that fails, answers wrongly, has no script or fails its preflight), with the same reason for the same fault
        @{ Name = 'a module that throws: engine-error, the others still run, and the diagnostic holds the text of the exception'
            Modules = @(@{ Id = 'a-throws'; Fault = 'throw'; Mode = 'gate'; Required = $true }, @{ Id = 'b-ok' }); SameMessages = $true
            Expect = @{ Order = 'a-throws|;b-ok|'; Results = 'a-throws:unavailable:engine-error,b-ok:complete'; Diagnostics = 'a-throws|engine-error'; Required = 'a-throws'; Gate = 'failed|required-incomplete:a-throws' } }
        @{ Name = 'a module that throws a text with credentials in it: the diagnostic is redacted the same way'
            Modules = @(@{ Id = 'a-leaks'; Fault = 'secret' }); SameMessages = $true; Expect = @{ Results = 'a-leaks:unavailable:engine-error'; Diagnostics = 'a-leaks|engine-error' } }
        @{ Name = 'a module that throws ScanDeadlineExceeded is unavailable(timeout)'
            Modules = @(@{ Id = 'a-late'; Fault = 'deadline'; Mode = 'gate'; Required = $true }); SameMessages = $true
            Expect = @{ Results = 'a-late:unavailable:timeout'; Diagnostics = 'a-late|timeout'; Gate = 'failed|required-incomplete:a-late' } }
        @{ Name = 'a module that returns two objects, one that returns a string and one that returns nothing'
            Modules = @(@{ Id = 'a-two'; Fault = 'two-objects' }, @{ Id = 'b-string'; Fault = 'string' }, @{ Id = 'c-nothing'; Fault = 'nothing' }); SameMessages = $true
            Expect = @{ Results = 'a-two:unavailable:engine-error,b-string:unavailable:engine-error,c-nothing:unavailable:engine-error'; Diagnostics = 'a-two|engine-error;b-string|engine-error;c-nothing|engine-error' } }
        @{ Name = 'a result that breaks the contract: the id of another module, times in the wrong order, complete but short, an object that is no result'
            Modules = @(@{ Id = 'a-wrong-id'; Fault = 'wrong-id' }, @{ Id = 'b-times'; Fault = 'time-order' }, @{ Id = 'c-short'; Fault = 'complete-short' }, @{ Id = 'd-bad'; Fault = 'bad-schema' })
            Expect = @{ Results = 'a-wrong-id:unavailable:engine-error,b-times:unavailable:engine-error,c-short:unavailable:engine-error,d-bad:unavailable:engine-error'
                Diagnostics = 'a-wrong-id|engine-error;b-times|engine-error;c-short|engine-error;d-bad|engine-error' } }
        @{ Name = 'a finding in the category advisory: refused from a module that is not ai-triage, kept from one that is'
            Modules = @(@{ Id = 'a-plain'; Fault = 'advisory-finding' }, @{ Id = 'b-triage'; Class = 'ai-triage'; Fault = 'advisory-finding' })
            Expect = @{ Results = 'a-plain:unavailable:engine-error,b-triage:complete'; Diagnostics = 'a-plain|engine-error' } }
        @{ Name = 'a finding above info is refused from an ai-triage module'
            Modules = @(@{ Id = 'a-triage'; Class = 'ai-triage'; Finding = 'high' }, @{ Id = 'b-plain'; Finding = 'high' })
            Expect = @{ Results = 'a-triage:unavailable:engine-error,b-plain:complete'; Diagnostics = 'a-triage|engine-error' } }
        @{ Name = 'a complete result whose fraction is below 1'
            Modules = @(@{ Id = 'a-fraction'; Fault = 'complete-fraction' }); Expect = @{ Results = 'a-fraction:unavailable:engine-error'; Diagnostics = 'a-fraction|engine-error' } }
        @{ Name = 'a failed preflight is unavailable(<id of the first row that is not ok>) and the body never runs'
            Modules = @(@{ Id = 'a-pre'; Fault = 'preflight-fail'; Mode = 'gate'; Required = $true }); Expect = @{ Order = ''; Results = 'a-pre:unavailable:target-vnet'; Diagnostics = ''; Gate = 'failed|required-incomplete:a-pre' } }
        @{ Name = 'a preflight that throws is unavailable(engine-error) with its message'
            Modules = @(@{ Id = 'a-pre'; Fault = 'preflight-throw' }); SameMessages = $true; Expect = @{ Order = ''; Results = 'a-pre:unavailable:engine-error'; Diagnostics = 'a-pre|engine-error' } }
        @{ Name = 'a preflight that runs past the deadline is unavailable(timeout)'
            Modules = @(@{ Id = 'a-pre'; Fault = 'preflight-deadline' }); SameMessages = $true; Expect = @{ Results = 'a-pre:unavailable:timeout'; Diagnostics = 'a-pre|timeout' } }
        @{ Name = 'a preflight row that is no row is unavailable(engine-error)'
            Modules = @(@{ Id = 'a-pre'; Fault = 'preflight-bad-row' }); SameMessages = $true; Expect = @{ Results = 'a-pre:unavailable:engine-error'; Diagnostics = 'a-pre|engine-error' } }
        @{ Name = 'a module with no script is unavailable(not-implemented), and the others run'
            Modules = @(@{ Id = 'a-missing'; NoScript = $true; Mode = 'gate'; Required = $true }, @{ Id = 'b-here' })
            Expect = @{ Order = 'b-here|'; Results = 'a-missing:unavailable:not-implemented,b-here:complete'; Diagnostics = 'a-missing|not-implemented'; Gate = 'failed|required-incomplete:a-missing' } }
        @{ Name = 'a recommended module that is switched off needs no script to get its skipped result'
            Modules = @(@{ Id = 'a-missing'; NoScript = $true; Enabled = $false; Mode = 'gate'; Required = $true })
            Expect = @{ Results = 'a-missing:skipped:disabled'; Diagnostics = ''; Gate = 'failed|required-incomplete:a-missing' } }
    )

    # the weight of a descriptor, and the same value on the row. Every one of these is a partial module of gate mode that is required, so that the
    # run also shows that the weight never decides blocking: only a weight of 0 or less takes the module out of coverage.incomplete, and a weight that is no
    # finite number of a number type counts as 1.
    $script:WeightParityCase = @(
        @{ Label = 'weight 3'; Weight = 3; Listed = $true }
        @{ Label = 'weight 1'; Weight = 1; Listed = $true }
        @{ Label = 'weight 2.5'; Weight = 2.5; Listed = $true }
        @{ Label = 'weight 0'; Weight = 0; Listed = $false }
        @{ Label = 'a weight below 0'; Weight = -1; Listed = $false }
        @{ Label = 'no weight member'; NoWeight = $true; Weight = 0; Listed = $true }
        @{ Label = 'a weight that is null'; Weight = $null; Listed = $true }
        @{ Label = 'a weight that is text'; Weight = 'heavy'; Listed = $true }
        @{ Label = 'a weight that is the text 0'; Weight = '0'; Listed = $true }
        @{ Label = 'a weight that is a boolean'; Weight = $true; Listed = $true }
        @{ Label = 'a weight that is not a number'; Weight = [double]::NaN; Listed = $true }
        @{ Label = 'a weight of positive infinity'; Weight = [double]::PositiveInfinity; Listed = $true }
        @{ Label = 'a weight of negative infinity'; Weight = [double]::NegativeInfinity; Listed = $true }
        @{ Label = 'a weight of [uint64]::MaxValue'; Weight = [uint64]::MaxValue; Listed = $true }
        @{ Label = 'a weight of [decimal]::MaxValue'; Weight = [decimal]::MaxValue; Listed = $true }
        @{ Label = 'a big integer above [long]::MaxValue'; Weight = [System.Numerics.BigInteger]::Pow(2, 70); Listed = $true }
        @{ Label = 'a big integer that no double holds'; Weight = [System.Numerics.BigInteger]::Pow(10, 400); Listed = $true }
    )

    # The recommended and enabled cases of the rows that the two resolvers give for one catalog and one profile file (the end-to-end half of the matrix).
    # Spec: the modules of the catalog; Profile: the profile file (JSON text).
    $script:ResolverCase = @(
        @{ Name = 'a recommended module that the profile file switches off, required and gate'
            Modules = @(@{ Id = 'a-rec-off'; Mode = 'gate'; Required = $true; Weight = 2 }, @{ Id = 'b-rec-on'; Weight = 1 }); Profile = '{"a-rec-off":{"enabled":false}}'
            Expect = @{ Results = 'a-rec-off:skipped:disabled,b-rec-on:complete'; Recommended = 'a-rec-off,b-rec-on'; Incomplete = 'a-rec-off'; Required = 'a-rec-off'; Gate = 'failed|required-incomplete:a-rec-off' } }
        @{ Name = 'a module that the descriptor leaves off and the profile file switches on'
            Modules = @(@{ Id = 'a-plain-on'; Recommended = $false; State = 'partial'; Weight = 2 }, @{ Id = 'b-rec-on' }); Profile = '{"a-plain-on":{"enabled":true}}'
            Expect = @{ Order = 'a-plain-on|;b-rec-on|'; Results = 'a-plain-on:partial:timeout,b-rec-on:complete'; Recommended = 'b-rec-on'; Incomplete = 'a-plain-on'; Required = ''; Gate = 'passed|' } }
        @{ Name = 'a module that the descriptor leaves off and nobody switches on'
            Modules = @(@{ Id = 'a-plain-off'; Recommended = $false; Mode = 'gate'; Required = $true; Weight = 2 }, @{ Id = 'b-rec-on' }); Profile = '{}'
            Expect = @{ Results = 'b-rec-on:complete'; Recommended = 'b-rec-on'; Incomplete = ''; Required = ''; Gate = 'passed|'; Files = 'b-rec-on.json' } }
        @{ Name = 'a partial module of weight 0 and one of weight 2, a profile file that makes the first one required and gate'
            Modules = @(@{ Id = 'a-w0'; State = 'partial'; Weight = 0 }, @{ Id = 'b-w2'; State = 'partial'; Weight = 2 }, @{ Id = 'c-triage'; Class = 'ai-triage'; State = 'unavailable'; Weight = 0 })
            Profile = '{"a-w0":{"enabled":true,"mode":"gate","required":true}}'
            Expect = @{ Order = 'a-w0|;b-w2|;c-triage|a-w0,b-w2'; Recommended = 'a-w0,b-w2,c-triage'; Incomplete = 'b-w2'; Required = 'a-w0'; Gate = 'failed|required-incomplete:a-w0' } }
    )
}

BeforeAll {
    # Recorded before the first import: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:TemplateDescriptor = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'stage-profile' 'catalog' 'scan-engines' 'defender-posture.json'
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:SubscriptionId = '00000000-0000-0000-0000-000000000000'

    # No -Force on any of these: a mock in a module scope must survive an import, and a second load would replace the module that the others hold.
    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanProfile.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanOrchestrator.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageProfile.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageOrchestrator.psm1')

    # The fixture module: one script text, written once for each id. It is a scan engine (it returns a scan result of schemaVersion 1.0, which the scan foundation
    # accepts) and a stage module (the stage orchestrator accepts and converts it for the stage scan). The order of the runs and the ids that PriorResults
    # held are appended to parity.log under the ArtifactsDir of the context, which each orchestrator has of its own. Behaviour comes from the options.
    $script:ModuleText = @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module '@@LIB@@'
$id = '@@ID@@'
function Get-Option {
    param([string]$Name, [string]$Default)
    if ($Options.ContainsKey($Name)) { [string]$Options[$Name] } else { $Default }
}
$fault = Get-Option 'fault' ''
if ($Preflight) {
    switch ($fault) {
        'preflight-fail' { return @([pscustomobject]@{ id = 'prereq-a'; ok = $true; kind = 'tool'; message = 'ready' }, [pscustomobject]@{ id = 'target-vnet'; ok = $false; kind = 'customer-config'; message = 'no network' }, [pscustomobject]@{ id = 'later-check'; ok = $false; kind = 'tool'; message = 'x' }) }
        'preflight-throw' { throw 'the preflight failed' }
        'preflight-deadline' { throw [ScanDeadlineExceeded]::new('late') }
        'preflight-bad-row' { return @([pscustomobject]@{ id = 'prereq-a'; ok = 'true'; kind = 'tool'; message = 'x' }) }
        default { return @([pscustomobject]@{ id = 'prereq-a'; ok = $true; kind = 'tool'; message = 'ready' }) }
    }
}
$null = [System.IO.Directory]::CreateDirectory([string]$Context.ArtifactsDir)
$prior = @($Context.PriorResults | ForEach-Object { if ($null -ne $_.PSObject.Properties['module']) { $_.module.id } else { $_.engine.id } })
[System.IO.File]::AppendAllText((Join-Path ([string]$Context.ArtifactsDir) 'parity.log'), ($id + '|' + ($prior -join ',') + "`n"))
[System.IO.File]::AppendAllText((Join-Path ([string]$Context.ArtifactsDir) 'deadline.log'), ($id + '|' + ([datetime]$Context.DeadlineUtc).ToUniversalTime().ToString('o') + "`n"))
switch ($fault) {
    'throw' { throw 'the module failed' }
    'secret' { throw (Get-Option 'secret' 'a secret') }
    'deadline' { throw [ScanDeadlineExceeded]::new('the deadline passed') }
    'nothing' { return }
    'string' { return 'done' }
}
$state = Get-Option 'state' 'complete'
$arguments = @{ EngineId = $id; EngineVersion = '1.0.0'; Mode = 'advisory'; Required = $false; StartedAt = [datetime]::UtcNow; CompletedAt = [datetime]::UtcNow; CoverageState = $state }
switch ($state) {
    'complete' { $arguments['Scope'] = @{ unit = 'files'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    'partial' { $arguments['Scope'] = @{ unit = 'files'; total = 4; inspected = 2; skipped = 0; timedOut = 2; failed = 0 }; $arguments['Reason'] = 'timeout' }
    'unavailable' { $arguments['Reason'] = 'customer-config' }
    'unavailable-timeout' { $arguments['CoverageState'] = 'unavailable'; $arguments['Reason'] = 'timeout' }
    'skipped' { $arguments['Reason'] = 'customer-config' }
    'not-applicable' { $arguments['Reason'] = 'no-matching-workload' }
}
if ($fault -ceq 'wrong-id') { $arguments['EngineId'] = 'another-mod' }
$finding = Get-Option 'finding' ''
if ($finding) { $arguments['Finding'] = @(New-ScanFinding -Id 'f-1' -Severity $finding -Category posture -Title 'A finding') }
if ($fault -ceq 'advisory-finding') { $arguments['Finding'] = @(New-ScanFinding -Id 'f-1' -Severity info -Category advisory -Title 'An advisory') }
$result = New-ScanEngineResult @arguments
switch ($fault) {
    'two-objects' { $result; $result; return }
    'time-order' { $result.startedAt = '2026-11-04T12:00:00.000Z'; $result.completedAt = '2026-11-04T11:00:00.000Z' }
    'complete-short' { $result.coverage.scope.inspected = 0 }
    'complete-fraction' { $result.coverage.fraction = 0.5 }
    'bad-schema' { return [pscustomobject]@{ schemaVersion = '1.0'; engine = [pscustomobject]@{ id = $id }; extra = 1 } }
}
$result
'@

    function Write-ParityModule {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Id)
        $text = $script:ModuleText.Replace('@@LIB@@', (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')).Replace('@@ID@@', $Id)
        [System.IO.File]::WriteAllText((Join-Path $Root "$Id.ps1"), $text, $script:Utf8)
    }

    function Get-ParitySpec {
        # A module spec of a case with the defaults filled in. The local is named apart from the parameter: PowerShell variables are case-insensitive.
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Spec)
        $merged = @{ State = 'complete'; Finding = ''; Fault = ''; Class = 'posture'; Weight = 1; NoWeight = $false; Enabled = $true; Recommended = $true; Mode = 'advisory'; Required = $false; NoScript = $false; DataOnly = $false }
        foreach ($key in $Spec.Keys) { $merged[$key] = $Spec[$key] }
        $merged
    }

    function Get-ParityOption {
        # The options of a row or an entry: what the fixture module reads. A new dictionary on every call.
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Spec)
        $options = [ordered]@{ state = $Spec.State; finding = $Spec.Finding; fault = $Spec.Fault }
        if ($Spec.Fault -ceq 'secret') {
            # Built from fragments: no secret-shaped literal is written whole in a committed file.
            $options['secret'] = 'Authorization: Bearer ' + ('abcdef', 'ghijkl', 'mnopqr' -join '.') + ' and password=' + 'hunter' + '2'
        }
        $options
    }

    function ConvertTo-ParityEntry {
        # The entry that Resolve-ScanProfile would hand to Invoke-ScanEngines, built by hand so that a descriptor that the schema refuses can be tried: the
        # descriptor holds what Get-ScanEngineRow reads (class, weight, appliesTo, the default of the CELL type, the script).
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Spec, [Parameter(Mandatory)][string]$CellType)
        $s = Get-ParitySpec -Spec $Spec
        $descriptor = [ordered]@{
            id             = $s.Id
            class          = $s.Class
            appliesTo      = $(if ($s.DataOnly) { @('files') } else { @('environment') })
            defaults       = [pscustomobject]@{ byCellType = [pscustomobject]@{ $CellType = [pscustomobject]@{ enabled = $s.Recommended; mode = $s.Mode; required = $s.Required } } }
            implementation = [pscustomobject]@{ script = "$($s.Id).ps1" }
        }
        if (-not $s.NoWeight) { $descriptor['weight'] = $s.Weight }
        [pscustomobject][ordered]@{ id = $s.Id; enabled = $s.Enabled; mode = $s.Mode; required = $s.Required; options = (Get-ParityOption -Spec $s); source = 'default'; descriptor = [pscustomobject]$descriptor }
    }

    function ConvertTo-ParityRow {
        # The row that Resolve-StageProfile -Stage scan would give for the same decisions (class, recommended and weight after reason).
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Spec)
        $s = Get-ParitySpec -Spec $Spec
        $row = [ordered]@{
            id = $s.Id; stage = 'scan'; enabled = $s.Enabled; mode = $s.Mode; required = $s.Required; options = (Get-ParityOption -Spec $s); source = 'default'
            reason = $(if ($s.Enabled) { $null } else { 'disabled' }); class = $s.Class; recommended = $s.Recommended
        }
        if (-not $s.NoWeight) { $row['weight'] = $s.Weight }
        [pscustomobject]$row
    }

    function New-ParityScanContext {
        # The context of the scan foundation's orchestrator, as the stage 4 builds it.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$CellType, [Parameter(Mandatory)][string]$ArtifactsDir, [object[]]$RestoredRefs = @(), [AllowNull()][object]$DeadlineUtc = $null)
        $context = [pscustomobject]@{
            RunId = 'parity-1'; SubscriptionId = $script:SubscriptionId; Region = 'westeurope'; SourceCellRg = 'rg-source'; TwinRg = 'rg-twin'; CellType = $CellType
            WorkspaceResourceId = ''; DrillWindow = [pscustomobject]@{ Start = $null; End = $null }; RestoredRefs = @($RestoredRefs); WorkloadShapes = @(); ArtifactsDir = $ArtifactsDir
        }
        if ($null -ne $DeadlineUtc) { Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue $DeadlineUtc }
        $context
    }

    function New-ParityFolder {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $path = Join-Path $TestDrive ('parity-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $path -Force
        $path
    }

    function Get-ParityView {
        # What one run did, as text that can be compared: the order of the runs (parity.log), the results in the order they came back, the three lists of
        # the coverage, the gate, the diagnostics, the files written. -Stage tells a the scan foundation run (engine.id, scan-engines) from a stage run (module.id, stage-modules/scan).
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Run, [Parameter(Mandatory)][string]$Artifacts, [switch]$Stage)
        $idOf = { param($result) if ($Stage) { [string]$result.module.id } else { [string]$result.engine.id } }
        $reasonOf = { param($result) if ($null -ne $result.coverage.PSObject.Properties['reason']) { [string]$result.coverage.reason } else { '' } }
        $short = foreach ($result in @($Run.results)) {
            $reason = & $reasonOf $result
            "$(& $idOf $result):$($result.coverage.state)" + $(if ($reason) { ":$reason" } else { '' })
        }
        $full = foreach ($result in @($Run.results)) {
            '{0}|{1}|{2}|{3}|{4}|{5}' -f (& $idOf $result), $result.coverage.state, (& $reasonOf $result), $result.mode, $result.required, ((@($result.findings | ForEach-Object { "$($_.severity):$($_.id)" })) -join ';')
        }
        $logPath = Join-Path $Artifacts 'parity.log'
        $order = if (Test-Path -LiteralPath $logPath) { (@([System.IO.File]::ReadAllLines($logPath)) -join ';') } else { '' }
        $deadlinePath = Join-Path $Artifacts 'deadline.log'
        $deadlines = if (Test-Path -LiteralPath $deadlinePath) { (@([System.IO.File]::ReadAllLines($deadlinePath)) -join ';') } else { '' }
        $folder = if ($Stage) { Join-Path $Artifacts 'stage-modules' 'scan' } else { Join-Path $Artifacts 'scan-engines' }
        $files = if (Test-Path -LiteralPath $folder) { (@(Get-ChildItem -LiteralPath $folder -File | ForEach-Object { $_.Name } | Sort-Object { $_ } -CaseSensitive) -join ',') } else { '' }
        [pscustomobject]@{
            Order       = $order
            Deadlines   = $deadlines
            Results     = (@($short) -join ',')
            ResultsFull = (@($full) -join ';')
            Recommended = (@($Run.coverage.recommended) -join ',')
            Incomplete  = (@($Run.coverage.incomplete) -join ',')
            Required    = (@($Run.coverage.requiredIncomplete) -join ',')
            Gate        = ($Run.gate.outcome + '|' + (@($Run.gate.reasons) -join ','))
            GateJson    = (ConvertTo-Json -InputObject $Run.gate -Compress)
            Diagnostics = ((@($Run.diagnostics | ForEach-Object { "$($_.id)|$($_.reason)" })) -join ';')
            Messages    = ((@($Run.diagnostics | ForEach-Object { "$($_.id)|$($_.message)" })) -join ';')
            Files       = $files
        }
    }

    function Invoke-ParityRun {
        # Runs the modules of a spec through Invoke-ScanEngines and through Invoke-StageModules -Stage scan, each with a context and an artifacts folder of
        # its own, over one folder of scripts, and returns what each one did as a view.
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Spec,
            [string]$CellType = 'recovery-twin-ephemeral',
            [object[]]$Entry,
            [object[]]$Row,
            [AllowNull()][object]$DeadlineUtc = $null
        )
        $work = New-ParityFolder
        $modules = Join-Path $work 'modules'
        $null = New-Item -ItemType Directory -Path $modules -Force
        foreach ($item in $Spec) { if (-not (Get-ParitySpec -Spec $item).NoScript) { Write-ParityModule -Root $modules -Id $item.Id } }
        $entries = @(if ($PSBoundParameters.ContainsKey('Entry')) { $Entry } else { $Spec | ForEach-Object { ConvertTo-ParityEntry -Spec $_ -CellType $CellType } })
        $rows = @(if ($PSBoundParameters.ContainsKey('Row')) { $Row } else { $Spec | ForEach-Object { ConvertTo-ParityRow -Spec $_ } })
        $scanDir = Join-Path $work 'scan-artifacts'
        $stageDir = Join-Path $work 'stage-artifacts'
        $scan = Invoke-ScanEngines -Entry $entries -Context (New-ParityScanContext -CellType $CellType -ArtifactsDir $scanDir -DeadlineUtc $DeadlineUtc) -EngineRoot $modules
        $stageArguments = @{ Stage = 'scan'; RunId = 'parity-1'; SubscriptionId = $script:SubscriptionId; Region = 'westeurope'; SourceCellRg = 'rg-source'; TwinRg = 'rg-twin'; CellType = $CellType; ArtifactsDir = $stageDir }
        if ($null -ne $DeadlineUtc) { $stageArguments['DeadlineUtc'] = $DeadlineUtc }
        $context = New-StageContext @stageArguments
        $stage = Invoke-StageModules -Stage scan -ModuleRoot $modules -Profile $rows -Context $context
        [pscustomobject]@{ Scan = (Get-ParityView -Run $scan -Artifacts $scanDir); Stage = (Get-ParityView -Run $stage -Artifacts $stageDir -Stage); ScanRun = $scan; StageRun = $stage; Modules = $modules; Work = $work }
    }

    function Assert-ParityEqual {
        # The two views say the same, member by member (the messages only when the case says that the two orchestrators word them alike).
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Run, [switch]$Messages)
        foreach ($name in @('Order', 'Results', 'ResultsFull', 'Recommended', 'Incomplete', 'Required', 'Gate', 'GateJson', 'Diagnostics', 'Files')) {
            $Run.Stage.$name | Should -BeExactly $Run.Scan.$name -Because "the stage orchestrator and Invoke-ScanEngines must agree on $name"
        }
        if ($Messages) { $Run.Stage.Messages | Should -BeExactly $Run.Scan.Messages -Because 'the two orchestrators word this diagnostic alike' }
    }

    function New-GateParityResult {
        # One result for Get-ScanGateOutcome (a the scan foundation result) and one for Get-StageGateOutcome (a stage-module result) from the same decision.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Mode, [Parameter(Mandatory)][bool]$Required, [Parameter(Mandatory)][string]$State, [string]$Severity = '')
        $scan = @{ EngineId = 'm-x'; Mode = $Mode; Required = $Required; CoverageState = $State }
        $native = @{ Stage = 'scan'; ModuleId = 'm-x'; Mode = $Mode; Required = $Required; CoverageState = $State }
        switch ($State) {
            'complete' { $scope = @{ unit = 'files'; total = 10; inspected = 10; skipped = 0; timedOut = 0; failed = 0 }; $scan['Scope'] = $scope; $native['Scope'] = $scope }
            'partial' { $scope = @{ unit = 'files'; total = 10; inspected = 4; skipped = 0; timedOut = 6; failed = 0 }; $scan['Scope'] = $scope; $native['Scope'] = $scope; $scan['Reason'] = 'timeout'; $native['Reason'] = 'timeout' }
            'not-applicable' { $scan['Reason'] = 'no-matching-workload'; $native['Reason'] = 'no-matching-workload' }
            default { $scan['Reason'] = 'customer-config'; $native['Reason'] = 'customer-config' }
        }
        if ($Severity.Length -gt 0) {
            $scan['Finding'] = @(New-ScanFinding -Id 'f-1' -Severity $Severity -Category posture -Title 'A finding')
            # the stage-result contract says that a not-applicable result carries no finding, so the builder refuses one: the gate functions read what a result holds and do not
            # judge it, and the scan foundation's truth table has this combination, so the finding is put on the result by hand.
            if ($State -cne 'not-applicable') { $native['Finding'] = @(@{ id = 'f-1'; severity = $Severity; category = 'posture'; title = 'A finding' }) }
        }
        $nativeResult = New-StageModuleResult @native
        if ($Severity.Length -gt 0 -and $State -ceq 'not-applicable') { $nativeResult.findings = @([pscustomobject]@{ id = 'f-1'; severity = $Severity; category = 'posture'; title = 'A finding' }) }
        [pscustomobject]@{ Scan = (New-ScanEngineResult @scan); Native = $nativeResult }
    }

    # One planted catalog of scan descriptors for the resolvers, from a copy of a real descriptor of the fixture catalog: the id, the class, the weight, the
    # default of every CELL type, the script and open options. The behaviour of each module is in the defaults of its options.
    function New-ParityCatalog {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][hashtable[]]$Spec)
        $root = Join-Path (New-ParityFolder) 'catalog'
        $folder = Join-Path $root 'scan-engines'
        $null = New-Item -ItemType Directory -Path $folder -Force
        foreach ($item in $Spec) {
            $s = Get-ParitySpec -Spec $item
            $descriptor = [System.IO.File]::ReadAllText($script:TemplateDescriptor) | ConvertFrom-Json -Depth 50
            $descriptor.id = $s.Id
            $descriptor.displayName = "Parity module $($s.Id)"
            $descriptor.class = $s.Class
            $descriptor.weight = $s.Weight
            $descriptor.prerequisites = @()
            foreach ($cellType in @($descriptor.defaults.byCellType.PSObject.Properties.Name)) {
                $descriptor.defaults.byCellType.$cellType = [pscustomobject]@{ enabled = $s.Recommended; mode = $s.Mode; required = $s.Required }
            }
            $defaults = [ordered]@{ state = $s.State; finding = $s.Finding; fault = $s.Fault }
            $descriptor.options = [pscustomobject]@{ defaults = [pscustomobject]$defaults; schema = [pscustomobject]@{ type = 'object' } }
            $descriptor | Add-Member -NotePropertyName implementation -NotePropertyValue ([pscustomobject]@{ script = "$($s.Id).ps1" })
            [System.IO.File]::WriteAllText((Join-Path $folder "$($s.Id).json"), (ConvertTo-ScanJson -InputObject $descriptor -Depth 50), $script:Utf8)
        }
        $root
    }
}

AfterAll {
    # A shared library that another file loaded stays, with the instance that its dependents hold: the one-process run of tests/unit must see the module table as it was.
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported unless they are in the top-level table.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'Get-StageGateOutcome against Get-ScanGateOutcome' {

    It 'gives the same whole object for <Mode>, required <Required>, <State>, finding <Severity>, for a stage-module result and for a scan result' -ForEach $script:GateCombination {
        $pair = New-GateParityResult -Mode $Mode -Required $Required -State $State -Severity $Severity
        $scanGate = Get-ScanGateOutcome -Result @($pair.Scan)
        $stageGate = Get-StageGateOutcome -Result @($pair.Native)
        (ConvertTo-Json -InputObject $stageGate -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $scanGate -Compress)
        (ConvertTo-Json -InputObject (Get-StageGateOutcome -Result @($pair.Scan)) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $scanGate -Compress) -Because 'a scan result names its module as an engine and is read too'
    }

    It 'gives the verdict of the gate row: <Label>' -ForEach $script:GateRowVerdict {
        $pair = New-GateParityResult -Mode $Mode -Required $Required -State $State -Severity $Severity
        foreach ($gate in @((Get-ScanGateOutcome -Result @($pair.Scan)), (Get-StageGateOutcome -Result @($pair.Native)))) {
            $gate.outcome | Should -BeExactly $Outcome
            (@($gate.reasons) -join ',') | Should -BeExactly $Reasons
        }
    }

    It 'lists the reasons of several modules in id order, whatever the order of the input, and a module that fails both ways gives both reasons, gate-finding first' {
        $results = foreach ($member in @(
                @{ Id = 'z-mod'; Mode = 'gate'; Required = $true; State = 'partial'; Severity = '' }
                @{ Id = 'a-z'; Mode = 'gate'; Required = $false; State = 'complete'; Severity = 'high' }
                @{ Id = 'ab'; Mode = 'gate'; Required = $true; State = 'unavailable'; Severity = 'critical' }
                @{ Id = 'a1'; Mode = 'advisory'; Required = $true; State = 'unavailable'; Severity = 'high' }
            )) {
            $scan = @{ EngineId = $member.Id; Mode = $member.Mode; Required = $member.Required; CoverageState = $member.State; Reason = 'customer-config' }
            $native = @{ Stage = 'scan'; ModuleId = $member.Id; Mode = $member.Mode; Required = $member.Required; CoverageState = $member.State; Reason = 'customer-config' }
            if ($member.State -ceq 'partial') {
                $scope = @{ unit = 'files'; total = 4; inspected = 2; skipped = 0; timedOut = 2; failed = 0 }
                $scan['Scope'] = $scope; $native['Scope'] = $scope; $scan['Reason'] = 'timeout'; $native['Reason'] = 'timeout'
            }
            if ($member.State -ceq 'complete') {
                $scope = @{ unit = 'files'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
                $scan['Scope'] = $scope; $native['Scope'] = $scope; $scan.Remove('Reason'); $native.Remove('Reason')
            }
            if ($member.Severity) {
                $scan['Finding'] = @(New-ScanFinding -Id 'f-1' -Severity $member.Severity -Category posture -Title 'A finding')
                $native['Finding'] = @(@{ id = 'f-1'; severity = $member.Severity; category = 'posture'; title = 'A finding' })
            }
            [pscustomobject]@{ Scan = (New-ScanEngineResult @scan); Native = (New-StageModuleResult @native) }
        }
        $expected = 'gate-finding:a-z,gate-finding:ab,required-incomplete:ab,required-incomplete:z-mod'
        $scanGate = Get-ScanGateOutcome -Result @($results | ForEach-Object { $_.Scan })
        $stageGate = Get-StageGateOutcome -Result @($results | ForEach-Object { $_.Native })
        $reversed = Get-StageGateOutcome -Result @(@($results | ForEach-Object { $_.Native })[3..0])
        (@($scanGate.reasons) -join ',') | Should -BeExactly $expected
        (ConvertTo-Json -InputObject $stageGate -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $scanGate -Compress)
        (ConvertTo-Json -InputObject $reversed -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $scanGate -Compress)
    }

    It 'passes an empty list as Get-ScanGateOutcome does' {
        (ConvertTo-Json -InputObject (Get-StageGateOutcome -Result @()) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject (Get-ScanGateOutcome -Result @()) -Compress)
    }
}

Describe 'Invoke-StageModules -Stage scan against Invoke-ScanEngines: the matrix' {
    BeforeEach {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
    }

    # SameMessages is a key of some cases only, and so is NoWeight below: a variable that a case does not name is not set, and strict mode (which tests/stage-framework/_common.ps1
    # sets for whoever dot-sources it) throws on a variable that is not set.
    It 'agrees, and says what the matrix says: <Name>' -ForEach $script:ParityCase {
        $run = Invoke-ParityRun -Spec $Modules
        Assert-ParityEqual -Run $run -Messages:([bool](Get-Variable -Name 'SameMessages' -ValueOnly -ErrorAction SilentlyContinue))
        foreach ($key in $Expect.Keys) { $run.Scan.$key | Should -BeExactly $Expect[$key] -Because "the case says $key" }
    }

    It 'redacts the text of an exception the same way, and keeps it out of the diagnostics: the credentials of the case' {
        $run = Invoke-ParityRun -Spec @(@{ Id = 'a-leaks'; Fault = 'secret' })
        foreach ($view in @($run.Scan, $run.Stage)) {
            $view.Messages | Should -Match '<redacted>'
            $view.Messages | Should -Not -Match 'hunter'
            $view.Messages | Should -Not -Match 'abcdef\.ghijkl'
        }
        $run.Stage.Messages | Should -BeExactly $run.Scan.Messages
    }

    It 'agrees about the module of <Label> that is partial and required in gate mode: it blocks, and the weight decides only whether it is in coverage.incomplete' -ForEach $script:WeightParityCase {
        $spec = @{ Id = 'm-x'; State = 'partial'; Mode = 'gate'; Required = $true; Weight = $Weight }
        if ([bool](Get-Variable -Name 'NoWeight' -ValueOnly -ErrorAction SilentlyContinue)) { $spec['NoWeight'] = $true }
        $run = Invoke-ParityRun -Spec @($spec)
        Assert-ParityEqual -Run $run
        $run.Scan.Gate | Should -BeExactly 'failed|required-incomplete:m-x'
        $run.Scan.Required | Should -BeExactly 'm-x'
        $run.Scan.Incomplete | Should -BeExactly $(if ($Listed) { 'm-x' } else { '' })
        $run.Scan.Recommended | Should -BeExactly 'm-x'
    }

    It 'agrees when the same modules are run in every order of the profile (the run order and the order of the results do not depend on it)' {
        $spec = @(
            @{ Id = 'a-triage'; Class = 'ai-triage'; State = 'partial' }
            @{ Id = 'b-plain'; State = 'unavailable'; Mode = 'gate'; Required = $true; Weight = 0 }
            @{ Id = 'c-off'; Enabled = $false; Mode = 'gate'; Required = $true }
            @{ Id = 'd-plain'; Recommended = $false; State = 'partial'; Weight = 3 }
            @{ Id = 'e-throws'; Fault = 'throw' }
        )
        $reference = Invoke-ParityRun -Spec $spec
        Assert-ParityEqual -Run $reference
        $reference.Scan.Order | Should -BeExactly 'b-plain|;d-plain|;e-throws|;a-triage|b-plain,d-plain,e-throws'
        foreach ($permutation in @(@(4, 3, 2, 1, 0), @(2, 0, 4, 1, 3), @(1, 3, 0, 4, 2))) {
            $shuffled = @($permutation | ForEach-Object { $spec[$_] })
            $run = Invoke-ParityRun -Spec $shuffled
            Assert-ParityEqual -Run $run
            foreach ($name in @('Order', 'Results', 'Recommended', 'Incomplete', 'Required', 'Gate', 'Files')) { $run.Scan.$name | Should -BeExactly $reference.Scan.$name }
        }
    }

    It 'hands every module the earlier deadline of the context, the same instant in both orchestrators' {
        $deadline = [datetime]::UtcNow.AddMinutes(3)
        $run = Invoke-ParityRun -Spec @(@{ Id = 'a-one' }, @{ Id = 'b-two' }, @{ Id = 'c-triage'; Class = 'ai-triage' }) -DeadlineUtc $deadline
        $expected = (@('a-one', 'b-two', 'c-triage') | ForEach-Object { $_ + '|' + $deadline.ToString('o') }) -join ';'
        $run.Scan.Deadlines | Should -BeExactly $expected
        $run.Stage.Deadlines | Should -BeExactly $expected
    }

    It 'refuses a profile that names one module twice, in both orchestrators, before any module runs' {
        $work = New-ParityFolder
        $modules = Join-Path $work 'modules'
        $null = New-Item -ItemType Directory -Path $modules -Force
        Write-ParityModule -Root $modules -Id 'a-twice'
        $spec = @{ Id = 'a-twice' }
        $cellType = 'recovery-twin-ephemeral'
        $scanContext = New-ParityScanContext -CellType $cellType -ArtifactsDir (Join-Path $work 'scan')
        $stageContext = New-StageContext -Stage scan -RunId 'parity-1' -SubscriptionId $script:SubscriptionId -Region 'westeurope' -SourceCellRg 'rg-source' -TwinRg 'rg-twin' -CellType $cellType -ArtifactsDir (Join-Path $work 'stage')
        $scanFailure = try { $null = Invoke-ScanEngines -Entry @((ConvertTo-ParityEntry -Spec $spec -CellType $cellType), (ConvertTo-ParityEntry -Spec $spec -CellType $cellType)) -Context $scanContext -EngineRoot $modules; $null } catch { $_ }
        $stageFailure = try { $null = Invoke-StageModules -Stage scan -ModuleRoot $modules -Profile @((ConvertTo-ParityRow -Spec $spec), (ConvertTo-ParityRow -Spec $spec)) -Context $stageContext; $null } catch { $_ }
        $scanFailure.FullyQualifiedErrorId | Should -BeExactly 'ScanOrchestratorInvalid'
        $stageFailure.FullyQualifiedErrorId | Should -BeExactly 'StageOrchestratorInvalid'
        $scanFailure.Exception.Message | Should -Match "'a-twice'"
        $stageFailure.Exception.Message | Should -Match "'a-twice'"
        Test-Path -LiteralPath (Join-Path $work 'scan') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $work 'stage') | Should -BeFalse
    }

    It 'documents the one difference: a module that reads restored data only, with no restored refs, is unavailable(no-restored-refs) before it runs in Invoke-ScanEngines, and runs in the stage orchestrator, which assigns no such reason' {
        $spec = @(@{ Id = 'm-data'; DataOnly = $true; Mode = 'gate'; Required = $true })
        $run = Invoke-ParityRun -Spec $spec
        $run.Scan.Results | Should -BeExactly 'm-data:unavailable:no-restored-refs'
        $run.Scan.Order | Should -BeExactly ''
        $run.Stage.Results | Should -BeExactly 'm-data:complete'
        $run.Stage.Order | Should -BeExactly 'm-data|'
    }
}

Describe 'Resolve-ScanProfile and Resolve-StageProfile -Stage scan feed the two orchestrators the same decisions (end to end)' {
    BeforeEach {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
    }

    It 'agrees, and says what the case says: <Name>' -ForEach $script:ResolverCase {
        $cellType = 'recovery-twin-ephemeral'
        $catalog = New-ParityCatalog -Spec $Modules
        $profilePath = Join-Path (New-ParityFolder) 'profile.json'
        [System.IO.File]::WriteAllText($profilePath, $Profile, $script:Utf8)
        $resolved = Resolve-ScanProfile -CellType $cellType -CatalogPath (Join-Path $catalog 'scan-engines') -ProfilePath $profilePath
        $rows = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType $cellType -Stage scan -ProfilePath $profilePath -CatalogRoot $catalog)
        # The two resolvers decide the same for every module: enabled, recommended (the default of the descriptor) and weight.
        foreach ($entry in @($resolved.entries)) {
            $row = $rows | Where-Object { $_.id -ceq $entry.id }
            $row.enabled | Should -Be $entry.enabled
            $row.recommended | Should -Be ($entry.descriptor.defaults.byCellType.$cellType.enabled -eq $true)
            $row.weight | Should -Be ([double]$entry.descriptor.weight)
        }
        $run = Invoke-ParityRun -Spec $Modules -CellType $cellType -Entry @($resolved.entries) -Row $rows
        Assert-ParityEqual -Run $run
        foreach ($key in $Expect.Keys) { $run.Scan.$key | Should -BeExactly $Expect[$key] -Because "the case says $key" }
    }
}
