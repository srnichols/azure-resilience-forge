#Requires -Version 7.4
#Requires -Modules Pester

# ScanOrchestrator.psm1 (the scan-result contract, the scan-scoring contract gate part).
# What it guards: Invoke-ScanEngines runs the enabled modules one after the other in this process (ai-triage last,
# and only that module sees the earlier results); a module that throws, answers wrongly or runs out of time becomes an
# unavailable result with a token reason while its neighbours still run; nothing is complete unless a module said so; the
# results, the coverage lists and the gate reasons are in ordinal id order whatever the run order was; each result is
# written under <ArtifactsDir>/scan-engines and nowhere else; exception text is redacted; and Get-ScanGateOutcome
# blocks on gate-mode high or critical findings and on required modules that are not complete, whatever their weight,
# and on nothing else. All files are written under $TestDrive, and az is unreachable: no test calls Azure.

BeforeDiscovery {
    # The full cross product of the gate truth table. The expectation is written out here, apart from the module.
    $script:GateCases = foreach ($caseMode in @('gate', 'advisory')) {
        foreach ($caseRequired in @($true, $false)) {
            foreach ($caseState in @('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')) {
                foreach ($caseSeverity in @('', 'info', 'low', 'medium', 'high', 'critical')) {
                    $caseIsGate = $caseMode -ceq 'gate'
                    $caseReasons = @()
                    if ($caseIsGate -and ($caseSeverity -ceq 'high' -or $caseSeverity -ceq 'critical')) { $caseReasons += 'gate-finding:m-x' }
                    if ($caseIsGate -and $caseRequired -and ($caseState -ceq 'partial' -or $caseState -ceq 'skipped' -or $caseState -ceq 'unavailable')) { $caseReasons += 'required-incomplete:m-x' }
                    @{
                        Mode     = $caseMode
                        Required = $caseRequired
                        State    = $caseState
                        Severity = $caseSeverity
                        Outcome  = $(if ($caseReasons.Count -gt 0) { 'failed' } else { 'passed' })
                        Reasons  = $caseReasons
                    }
                }
            }
        }
    }

    $script:MalformedResultCases = @(
        @{ Title = 'a result with no engine'; Result = [pscustomobject]@{ mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() } }
        @{ Title = 'an empty engine id'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = '' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() } }
        @{ Title = 'a mode that is neither gate nor advisory'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'blocking'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() } }
        @{ Title = 'a mode that differs in case'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'Gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() } }
        @{ Title = 'a required flag that is text'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = 'true'; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() } }
        @{ Title = 'no required flag'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; coverage = [pscustomobject]@{ state = 'complete' }; findings = @() } }
        @{ Title = 'a coverage state that the scan-result contract does not name'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'done' }; findings = @() } }
        @{ Title = 'a coverage state that differs in case'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'Complete' }; findings = @() } }
        @{ Title = 'no coverage'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; findings = @() } }
        @{ Title = 'a finding with no severity'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f' }) } }
        @{ Title = 'a finding with an upper-case severity'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f'; severity = 'HIGH' }) } }
        @{ Title = 'a finding with an unknown severity'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f'; severity = 'severe' }) } }
        @{ Title = 'a finding whose severity has a soft hyphen'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f'; severity = ('high' + [char]0xAD) }) } }
        @{ Title = 'a finding whose severity is a number'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f'; severity = 5 }) } }
        @{ Title = 'an advisory result that carries an unknown severity (never skipped over)'; Result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'advisory'; required = $false; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ id = 'f'; severity = 'severe' }) } }
    )

    # What a scripted engine does and what the orchestrator must make of it.
    $script:ReplacedCases = @(
        @{ Behavior = 'throws'; Reason = 'engine-error'; Fragment = 'threw'; Detail = 'scripted engine failure' }
        @{ Behavior = 'two-objects'; Reason = 'engine-error'; Fragment = 'returned 2 objects'; Detail = '' }
        @{ Behavior = 'nothing'; Reason = 'engine-error'; Fragment = 'returned 0 objects'; Detail = '' }
        @{ Behavior = 'string'; Reason = 'engine-error'; Fragment = 'did not return a result object'; Detail = '' }
        @{ Behavior = 'number'; Reason = 'engine-error'; Fragment = 'did not return a result object'; Detail = '' }
        @{ Behavior = 'bad-schema'; Reason = 'engine-error'; Fragment = 'scan-result schema'; Detail = '' }
        @{ Behavior = 'extra-member'; Reason = 'engine-error'; Fragment = 'scan-result schema'; Detail = '' }
        @{ Behavior = 'bad-state-case'; Reason = 'engine-error'; Fragment = 'scan-result schema'; Detail = '' }
        @{ Behavior = 'wrong-id'; Reason = 'engine-error'; Fragment = 'engine id is not the descriptor id'; Detail = '' }
        @{ Behavior = 'time-order'; Reason = 'engine-error'; Fragment = 'startedAt is after completedAt'; Detail = '' }
        # A date that has the shape the schema asks for and is no date: the 30th of February, a month 13 with a 25th hour, a month 00.
        @{ Behavior = 'bad-date-start-feb30'; Reason = 'engine-error'; Fragment = 'startedAt is not a real date'; Detail = '' }
        @{ Behavior = 'bad-date-end-feb30'; Reason = 'engine-error'; Fragment = 'completedAt is not a real date'; Detail = '' }
        @{ Behavior = 'bad-date-start-parts'; Reason = 'engine-error'; Fragment = 'startedAt is not a real date'; Detail = '' }
        @{ Behavior = 'bad-date-end-parts'; Reason = 'engine-error'; Fragment = 'completedAt is not a real date'; Detail = '' }
        @{ Behavior = 'bad-date-start-month0'; Reason = 'engine-error'; Fragment = 'startedAt is not a real date'; Detail = '' }
        @{ Behavior = 'bad-date-end-month0'; Reason = 'engine-error'; Fragment = 'completedAt is not a real date'; Detail = '' }
        @{ Behavior = 'complete-short'; Reason = 'engine-error'; Fragment = 'did not inspect everything'; Detail = '' }
        @{ Behavior = 'advisory-category'; Reason = 'engine-error'; Fragment = 'reserved for ai-triage'; Detail = '' }
        @{ Behavior = 'preflight-throws'; Reason = 'engine-error'; Fragment = 'preflight threw'; Detail = 'preflight failure' }
        @{ Behavior = 'preflight-bad-id'; Reason = 'engine-error'; Fragment = 'preflight returned a row'; Detail = '' }
        @{ Behavior = 'preflight-bad-ok'; Reason = 'engine-error'; Fragment = 'preflight returned a row'; Detail = '' }
    )

    # An options.timeoutMinutes that cannot be used as a number of minutes (a profile file never carries one, because its option schema
    # asks for an integer, but an entry built by hand can): the module keeps the 15 minutes it would have had without the option.
    $script:UnusableTimeoutCases = @(
        @{ Label = 'a date, which is what ConvertFrom-Json makes of an ISO text'; Option = [datetime]::new(2026, 10, 26, 0, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Label = 'a time span'; Option = [timespan]::FromMinutes(5) }
        @{ Label = 'a character'; Option = [char]'a' }
        @{ Label = 'not a number'; Option = [double]::NaN }
        @{ Label = 'positive infinity'; Option = [double]::PositiveInfinity }
        @{ Label = 'negative infinity'; Option = [double]::NegativeInfinity }
        @{ Label = 'a big integer that no double holds'; Option = [System.Numerics.BigInteger]::Pow(10, 400) }
        @{ Label = 'zero'; Option = 0 }
        @{ Label = 'a negative number'; Option = -3 }
        @{ Label = 'a boolean'; Option = $true }
        @{ Label = 'text'; Option = 'ten' }
    )

    # the numbers of a module result, in every number type and at the extremes. the scan-result contract gives the counts "integer, minimum 0" with no
    # maximum, the durations and the costs "number, minimum 0", and the coverage fraction, the score and the confidence "number, 0 to 1", so
    # a module may report a number that no [long] holds, in any number type, and the schema check lets it through up to the largest decimal
    # (Test-Json cannot parse more). TypeName and Text say what a kind is and what it prints as, written out here apart from the script that
    # makes it. The three flags say where the schema accepts the kind: as a count (a whole number from 0), as a duration or a cost (any
    # number from 0) and as a fraction, a score or a confidence (a number from 0 to 1). What it does not accept is replaced by
    # unavailable(engine-error), and every other module keeps its result.
    $script:NumberKinds = @(
        @{ Kind = 'uint64-max'; Title = '[uint64]::MaxValue'; TypeName = 'System.UInt64'; Text = '18446744073709551615'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'long-max'; Title = '[long]::MaxValue'; TypeName = 'System.Int64'; Text = '9223372036854775807'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'bigint-2-70'; Title = '[bigint] 2 to the power 70'; TypeName = 'System.Numerics.BigInteger'; Text = '1180591620717411303424'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'double-1e19'; Title = '[double] 1e19'; TypeName = 'System.Double'; Text = '1E+19'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'decimal-max'; Title = '[decimal]::MaxValue'; TypeName = 'System.Decimal'; Text = '79228162514264337593543950335'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'byte-9'; Title = '[byte] 9'; TypeName = 'System.Byte'; Text = '9'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'uint64-7'; Title = '[uint64] 7'; TypeName = 'System.UInt64'; Text = '7'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'bigint-7'; Title = '[bigint] 7'; TypeName = 'System.Numerics.BigInteger'; Text = '7'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'decimal-7'; Title = '[decimal] 7'; TypeName = 'System.Decimal'; Text = '7'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'double-7'; Title = '[double] 7'; TypeName = 'System.Double'; Text = '7'; AsCount = $true; AsNumber = $true; AsUnit = $false }
        @{ Kind = 'byte-0'; Title = '[byte] 0'; TypeName = 'System.Byte'; Text = '0'; AsCount = $true; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'byte-1'; Title = '[byte] 1'; TypeName = 'System.Byte'; Text = '1'; AsCount = $true; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'uint64-1'; Title = '[uint64] 1'; TypeName = 'System.UInt64'; Text = '1'; AsCount = $true; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'bigint-1'; Title = '[bigint] 1'; TypeName = 'System.Numerics.BigInteger'; Text = '1'; AsCount = $true; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'int16-0'; Title = '[int16] 0'; TypeName = 'System.Int16'; Text = '0'; AsCount = $true; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'single-half'; Title = '[single] 0.5'; TypeName = 'System.Single'; Text = '0.5'; AsCount = $false; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'decimal-half'; Title = '[decimal] 0.5'; TypeName = 'System.Decimal'; Text = '0.5'; AsCount = $false; AsNumber = $true; AsUnit = $true }
        @{ Kind = 'double-max'; Title = '[double]::MaxValue'; TypeName = 'System.Double'; Text = '1.79769313486232E+308'; AsCount = $false; AsNumber = $false; AsUnit = $false }
        @{ Kind = 'nan'; Title = '[double]::NaN'; TypeName = 'System.Double'; Text = 'NaN'; AsCount = $false; AsNumber = $false; AsUnit = $false }
        @{ Kind = 'infinity'; Title = '[double]::PositiveInfinity'; TypeName = 'System.Double'; Text = 'Infinity'; AsCount = $false; AsNumber = $false; AsUnit = $false }
        @{ Kind = 'negative'; Title = 'a negative number'; TypeName = 'System.Int32'; Text = '-1'; AsCount = $false; AsNumber = $false; AsUnit = $false }
        @{ Kind = 'numeric-string'; Title = 'a numeric string'; TypeName = 'System.String'; Text = '7'; AsCount = $false; AsNumber = $false; AsUnit = $false }
    )
    # The numeric members that a result carries, with the state of the module that carries them (a complete module must inspect all it
    # counts, so the member of a count that differs from total sits in a partial one), and what class of number the schema gives each.
    $script:NumberMembers = @(
        @{ Member = 'inspected-and-total'; Class = 'count'; State = 'complete'; Title = 'coverage.scope.inspected and total of a complete module' }
        @{ Member = 'inspected'; Class = 'count'; State = 'partial'; Title = 'coverage.scope.inspected of a partial module' }
        @{ Member = 'total'; Class = 'count'; State = 'partial'; Title = 'coverage.scope.total of a partial module' }
        @{ Member = 'skipped'; Class = 'count'; State = 'complete'; Title = 'coverage.scope.skipped' }
        @{ Member = 'timed-out'; Class = 'count'; State = 'complete'; Title = 'coverage.scope.timedOut' }
        @{ Member = 'failed'; Class = 'count'; State = 'complete'; Title = 'coverage.scope.failed' }
        @{ Member = 'duration'; Class = 'number'; State = 'complete'; Title = 'durationMs' }
        @{ Member = 'estimated-usd'; Class = 'number'; State = 'complete'; Title = 'cost.estimatedUsd' }
        @{ Member = 'metered-units'; Class = 'number'; State = 'complete'; Title = 'cost.meteredUnits' }
        @{ Member = 'fraction'; Class = 'unit'; State = 'partial'; Title = 'coverage.fraction' }
        @{ Member = 'score'; Class = 'unit'; State = 'complete'; Title = 'scores.securityScore' }
        @{ Member = 'confidence'; Class = 'unit'; State = 'complete'; Title = 'findings[].confidence' }
    )
    $script:NumberSweep = foreach ($sweepMember in $script:NumberMembers) {
        $sweepRows = foreach ($sweepKind in $script:NumberKinds) {
            $sweepAccepted = switch ($sweepMember.Class) { 'count' { $sweepKind.AsCount } 'number' { $sweepKind.AsNumber } default { $sweepKind.AsUnit } }
            @{
                Id       = "k-$($sweepKind.Kind)"
                Kind     = $sweepKind.Kind
                Title    = $sweepKind.Title
                TypeName = $sweepKind.TypeName
                Text     = $sweepKind.Text
                Accepted = [bool]$sweepAccepted
                Verdict  = $(if ($sweepAccepted) { 'kept as the module wrote it' } else { 'replaced by unavailable(engine-error)' })
            }
        }
        @{ Member = $sweepMember.Member; State = $sweepMember.State; Title = $sweepMember.Title; Rows = @($sweepRows) }
    }

    # What a module may put in an exception, and what the orchestrator and the plan keep of it. The secrets are made-up words, and they are put
    # together here from parts (the word that {canary} stands for in a text, and the three parts of the JWT), so that no line of this file
    # holds a value that a secret scanner could take for a credential, whatever the merge strategy.
    $canaryWord = 'CAN' + 'ARY'
    $jwt = @('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.'
    # what a scanner could take for a token or a key is put together here from parts as well. The values are plain made-up words.
    $basicText = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes('user:' + 'hunter2'))
    $pemHead = '-----BEGIN ' + 'PRIVATE KEY-----'
    $pemFoot = '-----END ' + 'PRIVATE KEY-----'
    $pemBody = 'hunter2' * 6
    $githubToken = 'gh' + 'p_' + $pemBody.Substring(0, 36)
    $awsKeyId = 'AK' + 'IA' + ('HUNTER2' * 3).Substring(0, 16)
    $script:RedactionCases = @(
        @{ Label = 'an Authorization header with Basic credentials'; Text = 'the call failed with Authorization: Basic {canary}-bas-1, retry later'; Expected = 'the call failed with Authorization: <redacted>, retry later' }
        @{ Label = 'an Authorization header at the end of the text'; Text = 'sent Authorization: Basic {canary}-bas-2'; Expected = 'sent Authorization: <redacted>' }
        @{ Label = 'a Proxy-Authorization header'; Text = 'Proxy-Authorization: Negotiate {canary}-neg-1'; Expected = 'Proxy-Authorization: <redacted>' }
        @{ Label = 'an Authorization written with an equals sign'; Text = 'Authorization=Basic {canary}-bas-3 was refused'; Expected = 'Authorization=<redacted>' }
        @{ Label = 'an Authorization header with a bearer token (kept as it always was)'; Text = 'Authorization: Bearer {canary}-bearer-1'; Expected = 'Authorization: bearer <redacted>' }
        @{ Label = 'a bearer token'; Text = 'rejected bearer {canary}-bearer-2'; Expected = 'rejected bearer <redacted>' }
        @{ Label = 'access_token'; Text = 'GET /x?access_token={canary}-access-1&expires=3600 failed'; Expected = 'GET /x?access_token=<redacted>&expires=3600 failed' }
        @{ Label = 'refresh_token'; Text = 'refresh_token={canary}-rf-1'; Expected = 'refresh_token=<redacted>' }
        @{ Label = 'id_token'; Text = 'id_token={canary}-id-1'; Expected = 'id_token=<redacted>' }
        @{ Label = 'token'; Text = 'token={canary}-tok-1'; Expected = 'token=<redacted>' }
        @{ Label = 'client_secret'; Text = 'client_secret={canary}-sec-1'; Expected = 'client_secret=<redacted>' }
        @{ Label = 'secret'; Text = 'secret={canary}-sec-2'; Expected = 'secret=<redacted>' }
        @{ Label = 'api_key'; Text = 'api_key={canary}-key-1'; Expected = 'api_key=<redacted>' }
        @{ Label = 'apikey'; Text = 'apikey={canary}-key-2'; Expected = 'apikey=<redacted>' }
        @{ Label = 'key'; Text = 'key={canary}-key-3&b=1'; Expected = 'key=<redacted>&b=1' }
        @{ Label = 'AccountKey in a connection string'; Text = 'DefaultEndpointsProtocol=https;AccountName=acct;AccountKey={canary}-acc-1;EndpointSuffix=core.windows.net'; Expected = 'DefaultEndpointsProtocol=https;AccountName=acct;AccountKey=<redacted>;EndpointSuffix=core.windows.net' }
        @{ Label = 'SharedAccessKey'; Text = 'Endpoint=sb://x.example/;SharedAccessKey={canary}-shr-1'; Expected = 'Endpoint=sb://x.example/;SharedAccessKey=<redacted>' }
        @{ Label = 'SharedAccessSignature'; Text = 'SharedAccessSignature={canary}-sas-1'; Expected = 'SharedAccessSignature=<redacted>' }
        @{ Label = 'sig'; Text = 'sig={canary}-sig-1&se=2026-10-27'; Expected = 'sig=<redacted>&se=2026-10-27' }
        @{ Label = 'password with an equals sign'; Text = 'password={canary}-pass-1'; Expected = 'password=<redacted>' }
        @{ Label = 'password with a colon'; Text = 'the password: {canary}-pass-2 was refused'; Expected = 'the password: <redacted> was refused' }
        @{ Label = 'password in front of a closing round bracket'; Text = 'password={canary}-pass-9) tail'; Expected = 'password=<redacted>) tail' }
        @{ Label = 'pwd'; Text = 'pwd={canary}-pwd-1'; Expected = 'pwd=<redacted>' }
        @{ Label = 'passwd'; Text = 'passwd={canary}-pw-2'; Expected = 'passwd=<redacted>' }
        @{ Label = 'a name in capitals'; Text = 'PASSWORD={canary}-upper-1'; Expected = 'PASSWORD=<redacted>' }
        @{ Label = 'a name with dots'; Text = 'spring.datasource.password={canary}-dot-1'; Expected = 'spring.datasource.password=<redacted>' }
        @{ Label = 'credentials in the host part of a URL'; Text = 'cannot reach https://{canary}-user:{canary}-pass-3@host.example/path'; Expected = 'cannot reach https://<redacted>@host.example/path' }
        @{ Label = 'credentials in the host part of a URL with a query'; Text = 'GET https://{canary}-user:{canary}-pass-4@host.example/p?x=1 failed'; Expected = 'GET https://<redacted>@host.example/p?<redacted> failed' }
        @{ Label = 'a URL query string'; Text = 'GET https://example.invalid/p?sig={canary}-q-1&se=2026-10-26 failed'; Expected = 'GET https://example.invalid/p?<redacted> failed' }
        @{ Label = 'a Cookie header'; Text = 'Cookie: sid={canary}-ck-1; theme=dark'; Expected = 'Cookie: <redacted>' }
        @{ Label = 'a Set-Cookie header'; Text = 'Set-Cookie: sid={canary}-ck-2; Path=/; HttpOnly'; Expected = 'Set-Cookie: <redacted>' }
        @{ Label = 'an x-api-key header'; Text = 'x-api-key: {canary}-xkey-1'; Expected = 'x-api-key: <redacted>' }
        @{ Label = 'an Ocp-Apim-Subscription-Key header'; Text = 'Ocp-Apim-Subscription-Key: {canary}-apim-1'; Expected = 'Ocp-Apim-Subscription-Key: <redacted>' }
        @{ Label = 'a JSON member'; Text = '{"client_secret":"{canary}-json-1","user":"bob"}'; Expected = '{"client_secret":<redacted>,"user":"bob"}' }
        @{ Label = 'a JSON Authorization member'; Text = '{"Authorization":"Basic {canary}-json-2"}'; Expected = '{"Authorization":<redacted>}' }
        @{ Label = 'a value in single quotes'; Text = "password='{canary}-q-2' was used"; Expected = 'password=<redacted> was used' }
        @{ Label = 'a value whose closing quote is missing'; Text = 'password="{canary}-open-1'; Expected = 'password=<redacted>' }
        @{ Label = 'a value with an escaped quote inside it'; Text = '{"password":"{canary}-e-\"t-1","user":"bob"}'; Expected = '{"password":<redacted>,"user":"bob"}' }
        @{ Label = 'credential'; Text = 'credential={canary}-cred-1'; Expected = 'credential=<redacted>' }
        @{ Label = 'credentials with a colon'; Text = 'client credentials: {canary}-cred-2 rejected'; Expected = 'client credentials: <redacted> rejected' }
        @{ Label = 'cookie written as an assignment'; Text = 'cookie={canary}-ck-3'; Expected = 'cookie=<redacted>' }
        @{ Label = 'two credentials in one message'; Text = 'key={canary}-two-1&token={canary}-two-2'; Expected = 'key=<redacted>&token=<redacted>' }
        @{ Label = 'a JWT'; Text = "token $jwt"; Expected = 'token <token-redacted>' }
        @{ Label = 'a JWT after an Authorization header'; Text = "Authorization: $jwt"; Expected = 'Authorization: <redacted>' }
        @{ Label = 'an Authorization header, then a credential after a comma (what the help calls covered)'; Text = 'Authorization: Basic {canary}-j1-1, api_key="{canary}-j1-2"'; Expected = 'Authorization: <redacted>, api_key=<redacted>' }
        @{ Label = 'an Authorization header, then a credential after a semicolon (what the help calls covered)'; Text = 'Authorization: Basic {canary}-j1-3; api_key="{canary}-j1-4"'; Expected = 'Authorization: <redacted>; api_key=<redacted>' }
        @{ Label = 'an Authorization header, then a credential with a value that is not in quotes (what the help calls covered)'; Text = 'Authorization: Basic {canary}-j1-5 api_key={canary}-j1-6'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'an Authorization header, then a credential with its name in quotes (what the help calls covered)'; Text = 'Authorization: Basic {canary}-j1-7 "api_key":"{canary}-j1-8"'; Expected = 'Authorization: <redacted>"api_key":<redacted>' }
        @{ Label = 'an Authorization header, then a credential with a value in double quotes'; Text = 'Authorization: Basic {canary}-j1-9 api_key="{canary}-j1-10"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a Proxy-Authorization header, then token with a value in double quotes'; Text = 'Proxy-Authorization: Basic {canary}-j1-11 token="{canary}-j1-12"'; Expected = 'Proxy-Authorization: <redacted>' }
        @{ Label = 'an Authorization header, then client_secret with a value in single quotes'; Text = "Authorization: Basic {canary}-j1-13 client_secret='{canary}-j1-14'"; Expected = 'Authorization: <redacted>' }
        @{ Label = 'the logfmt form: a header with a value in quotes, then a credential'; Text = 'Authorization="Basic {canary}-j1-15" api_key="{canary}-j1-16"'; Expected = 'Authorization=<redacted>' }
        @{ Label = 'a header with a value in double quotes, then a credential'; Text = 'Authorization: "Basic {canary}-j1-17" api_key="{canary}-j1-18"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'an ampersand in place of the space between the header and the credential'; Text = 'Authorization: Basic {canary}-j1-19&api_key="{canary}-j1-20"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'spaces around the equals sign of the credential'; Text = 'Authorization: Basic {canary}-j1-21 api_key = "{canary}-j1-22"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a colon in place of the equals sign of the credential'; Text = 'Authorization: Basic {canary}-j1-23 api_key: "{canary}-j1-24"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'two credentials with values in quotes after the header'; Text = 'Authorization: Basic {canary}-j1-25 api_key="{canary}-j1-26" token="{canary}-j1-27"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a credential after the header whose closing quote is missing'; Text = 'Authorization: Basic {canary}-j1-28 api_key="{canary}-j1-29'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'sig as the name of the credential after the header'; Text = 'Authorization: Basic {canary}-j1-30 sig="{canary}-j1-31"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a name with dashes (x-api-key) after the header'; Text = 'Authorization: Basic {canary}-j1-32 x-api-key="{canary}-j1-33"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a name that holds a secret word (monkey) after the header'; Text = 'Authorization: Basic {canary}-j1-34 monkey="{canary}-j1-35"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a name with a dot that holds sig as a whole segment (sig.v2) after the header'; Text = 'Authorization: Basic {canary}-j1-36 sig.v2="{canary}-j1-37"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'text after the credential that follows the header goes with it'; Text = 'Authorization: Basic {canary}-j1-38 api_key="{canary}-j1-39" status=200 tail'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'an XML attribute that is named like a credential (what the help calls read)'; Text = '<conn password="{canary}-j2-1"/>'; Expected = '<conn password=<redacted>' }
        @{ Label = 'a GitHub token after a name that the last rule knows (what the help calls the way out)'; Text = "token=$githubToken"; Expected = 'token=<redacted>' }
        @{ Label = 'an AWS access key id after a name that the last rule knows (what the help calls the way out)'; Text = "key=$awsKeyId"; Expected = 'key=<redacted>' }
        @{ Label = 'a JWT whose signature is empty (what the help calls recognised)'; Text = "token $($jwt.Substring(0, $jwt.LastIndexOf('.') + 1))"; Expected = 'token <token-redacted>' }
    )
    foreach ($case in $script:RedactionCases) {
        $case['HasWord'] = $case['Text'].Contains('{canary}')
        $case['Text'] = $case['Text'].Replace('{canary}', $canaryWord)
        $case['Word'] = $canaryWord
    }

    # Messages with no credential in them: they are returned as they were.
    $script:RedactionUnchanged = @(
        @{ Label = 'plain text'; Text = 'The module needs the Reader role on rg-twin.' }
        @{ Label = 'words that hold a secret word and no assignment'; Text = 'the monkey sat on the keyboard and the turkey was a design of the assignment' }
        @{ Label = 'a name that holds sig inside a word'; Text = 'design=1 assignment=2 signal=3' }
        @{ Label = 'a status and a time'; Text = 'status: 404 at 10:15:00' }
        @{ Label = 'Key Vault words'; Text = 'Key Vault kv-example was not found; the secret is missing' }
        @{ Label = 'a URL with no query and no credentials'; Text = 'GET https://example.invalid/path/to/thing returned 404' }
        @{ Label = 'an e-mail address'; Text = 'ask someone@example.invalid for access' }
        @{ Label = 'an Authorization header with no value'; Text = 'the Authorization:' }
        @{ Label = 'a Proxy-Authorization header followed by a comma, with no value'; Text = 'Proxy-Authorization: , next' }
    )

    # a header takes the rest of the message once the line breaks are spaces, whatever kind of break follows it. The same message is built with
    # each of six kinds of line break after each of the four headers; the expected text is what a reader would write by hand.
    $script:HeaderBreakCases = foreach ($headerName in @('Authorization', 'Proxy-Authorization', 'Cookie', 'Set-Cookie')) {
        foreach ($lineBreak in @(
                @{ Name = 'a line feed'; Text = "`n" }
                @{ Name = 'a carriage return and a line feed'; Text = "`r`n" }
                @{ Name = 'a carriage return'; Text = "`r" }
                @{ Name = 'a next line character'; Text = [string][char]0x0085 }
                @{ Name = 'a line separator'; Text = [string][char]0x2028 }
                @{ Name = 'a paragraph separator'; Text = [string][char]0x2029 }
            )) {
            @{
                Label    = "$headerName followed by $($lineBreak.Name)"
                Text     = "${headerName}: a=b$($lineBreak.Text)Host: x$($lineBreak.Text)Accept: y"
                Expected = "${headerName}: <redacted>"
            }
        }
    }

    # a format character (Unicode category Cf) inside a name hides the name from the patterns, so it is removed before they run.
    $script:FormatCharacterCases = @(
        @{ Label = 'a soft hyphen inside token'; Text = "to$([char]0x00AD)ken=hunter2"; Expected = 'token=<redacted>' }
        @{ Label = 'a zero-width space inside password'; Text = "pass$([char]0x200B)word=hunter2"; Expected = 'password=<redacted>' }
        @{ Label = 'a zero-width non-joiner inside secret'; Text = "sec$([char]0x200C)ret=hunter2"; Expected = 'secret=<redacted>' }
        @{ Label = 'a zero-width joiner inside key'; Text = "k$([char]0x200D)ey=hunter2"; Expected = 'key=<redacted>' }
        @{ Label = 'a byte order mark inside client_secret'; Text = "client_$([char]0xFEFF)secret=hunter2"; Expected = 'client_secret=<redacted>' }
        @{ Label = 'a word joiner inside Authorization'; Text = "Author$([char]0x2060)ization: Basic hunter2"; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a soft hyphen inside bearer'; Text = "bea$([char]0x00AD)rer hunter2"; Expected = 'bearer <redacted>' }
        @{ Label = 'a left-to-right mark inside cookie'; Text = "coo$([char]0x200E)kie=hunter2"; Expected = 'cookie=<redacted>' }
        @{ Label = 'format characters in a message with no credential'; Text = "a$([char]0x200B)b$([char]0x00AD)c"; Expected = 'abc' }
    )

    # a value in quotes runs on to the next delimiter, as one without quotes does. If the text that is glued to the closing quote stayed, a
    # second pass would read it as the value of the name and take it.
    $script:QuotedValueCases = @(
        @{ Label = 'a password in double quotes, with text glued to the closing quote'; Text = 'password="hunter2"tail more'; Expected = 'password=<redacted> more' }
        @{ Label = 'a token in single quotes, with text glued to the closing quote'; Text = "token='hunter2'tail&b=1"; Expected = 'token=<redacted>&b=1' }
        @{ Label = 'a JSON member, with text glued to the closing quote'; Text = '{"password":"hunter2"tail,"user":"bob"}'; Expected = '{"password":<redacted>,"user":"bob"}' }
        @{ Label = 'a quoted value that a delimiter follows'; Text = 'password="hunter2"&next=1'; Expected = 'password=<redacted>&next=1' }
        @{ Label = 'an x-api-key header, with text glued to the closing quote'; Text = 'x-api-key: "hunter2"abc status: 404'; Expected = 'x-api-key: <redacted> status: 404' }
        @{ Label = 'an Authorization header with a quoted value and text after it'; Text = 'Authorization: "Basic hunter2" and more, next'; Expected = 'Authorization: <redacted>, next' }
        @{ Label = 'a Proxy-Authorization header with a value in single quotes and text after it'; Text = "Proxy-Authorization: 'Negotiate hunter2' tail"; Expected = 'Proxy-Authorization: <redacted>' }
    )

    # what the help lists as known and not covered, as the function gives it today. A change that closes one of these fails its row, and the
    # sentence of the help goes with it. The JWT is made from the parts of the one above, so that no line of this file holds one whole.
    $jwtPart = $jwt.Split('.')
    $jwtSplitBySpace = "token $($jwtPart[0]).$($jwtPart[1].Substring(0, 12)) $($jwtPart[1].Substring(12)).$($jwtPart[2])"
    $script:RedactionResidualCases = @(
        @{ Label = 'a Digest Authorization value is cleaned only up to its first quote'; Text = 'Authorization: Digest username="bob", realm="r", response="hunter2"'; Expected = 'Authorization: <redacted>"bob", realm="r", response="hunter2"' }
        @{ Label = 'the flag -p with its value after a space'; Text = 'run tool -p hunter2 now'; Expected = 'run tool -p hunter2 now' }
        @{ Label = 'the flag --password with its value after a space'; Text = 'run tool --password hunter2 now'; Expected = 'run tool --password hunter2 now' }
        @{ Label = 'the flag -Password with its value after a space'; Text = 'Connect -Password hunter2 now'; Expected = 'Connect -Password hunter2 now' }
        @{ Label = 'a value with a space is cut at the space'; Text = 'password=correct horse battery'; Expected = 'password=<redacted> horse battery' }
        @{ Label = 'a value with a comma is cut at the comma'; Text = 'password=ab,cd rest'; Expected = 'password=<redacted>,cd rest' }
        @{ Label = 'a value with a line break is cut at the line break'; Text = "password=ab`ncd"; Expected = 'password=<redacted> cd' }
        @{ Label = 'a fullwidth equals sign is not read as a separator'; Text = "password$([char]0xFF1D)hunter2"; Expected = "password$([char]0xFF1D)hunter2" }
        @{ Label = 'a fullwidth colon is not read as a separator'; Text = "password$([char]0xFF1A) hunter2"; Expected = "password$([char]0xFF1A) hunter2" }
        @{ Label = 'a Cyrillic a in a name hides the name'; Text = "p$([char]0x0430)ssword=hunter2"; Expected = "p$([char]0x0430)ssword=hunter2" }
        @{ Label = 'a JWT that a space splits is not recognised'; Text = $jwtSplitBySpace; Expected = $jwtSplitBySpace }
        @{ Label = 'a JWT that a line break splits keeps its last part'; Text = "token $($jwtPart[0]).$($jwtPart[1]).`n$($jwtPart[2])"; Expected = "token <token-redacted> $($jwtPart[2])" }
        @{ Label = 'a message that names AuthorizationPermissionMismatch loses its first word'; Text = 'AuthorizationPermissionMismatch: This request is not authorized to perform this operation.'; Expected = 'AuthorizationPermissionMismatch: <redacted> request is not authorized to perform this operation.' }
        @{ Label = 'a secret that was not found loses the reason'; Text = 'Failed to get secret: SecretNotFound'; Expected = 'Failed to get secret: <redacted>' }
        @{ Label = 'tokenCount loses its value'; Text = 'tokenCount=5'; Expected = 'tokenCount=<redacted>' }
        @{ Label = 'keyVaultName loses its value'; Text = 'keyVaultName=kv'; Expected = 'keyVaultName=<redacted>' }
    )

    # the quote kinds that the pattern of the header is built for. Every list below runs for both of them, so that
    # the two halves of the pattern cannot come to differ. A quote after a credential name closes the string that holds the header when white space,
    # a comma, a semicolon, a closing bracket or a greater-than sign follows it, and a quoted text that a colon or an equals sign follows is a name:
    # a value that starts with one of those characters, or that one of those signs follows, stays after the header.
    $quoteKinds = @(
        @{ Name = 'double'; Quote = '"' }
        @{ Name = 'single'; Quote = "'" }
    )
    $afterOpenStopCases = foreach ($kind in $quoteKinds) {
        $quote = $kind.Quote
        foreach ($first in @(' ', ',', ';', ')', ']', '}', '>')) {
            @{ Label = "a $($kind.Name) quote followed by '$first' is read as the quote that closes the string that holds the header, so the value after the header stays"; Text = "Authorization: Basic abc api_key=${quote}${first}hunter2${quote}"; Expected = "Authorization: <redacted>${quote}${first}hunter2${quote}" }
        }
        foreach ($space in @(@{ Name = 'a no-break space (U+00A0)'; Char = [string][char]0x00A0 }, @{ Name = 'an ideographic space (U+3000)'; Char = [string][char]0x3000 })) {
            @{ Label = "a $($kind.Name) quote followed by $($space.Name) is read as the quote that closes the string that holds the header, as it is for a space"; Text = "Authorization: Basic abc api_key=${quote}$($space.Char)hunter2${quote}"; Expected = "Authorization: <redacted>${quote}$($space.Char)hunter2${quote}" }
        }
    }
    $keyLikeCases = foreach ($kind in $quoteKinds) {
        $quote = $kind.Quote
        foreach ($sign in @(':', '=', ' :', ' =')) {
            @{ Label = "a value in $($kind.Name) quotes that '$sign' follows is read as a name, so it stays after the header"; Text = "Authorization: Basic abc api_key=${quote}hunter2${quote}${sign}tail"; Expected = "Authorization: <redacted>${quote}hunter2${quote}${sign}tail" }
        }
    }

    # what else the help lists as known and not covered. The values are plain made-up words, and the token, the key
    # and the PEM lines are made where the cases of the first table are made, from parts.
    $nameSplitCases = foreach ($split in @(
            @{ Name = 'a bell'; Code = 0x0007 }
            @{ Name = 'a null character'; Code = 0x0000 }
            @{ Name = 'an escape'; Code = 0x001B }
            @{ Name = 'a delete'; Code = 0x007F }
            @{ Name = 'a next line character'; Code = 0x0085 }
            @{ Name = 'a tab'; Code = 0x0009 }
            @{ Name = 'a line feed'; Code = 0x000A }
            @{ Name = 'a line separator'; Code = 0x2028 }
            @{ Name = 'a paragraph separator'; Code = 0x2029 }
            @{ Name = 'a private-use code point'; Code = 0xE000 }
            @{ Name = 'an unassigned code point'; Code = 0xFDD0 }
        )) {
        @{ Label = "$($split.Name) inside password becomes a space and splits the word, so the value stays"; Text = 'pass' + [string][char]$split.Code + 'word=hunter2'; Expected = 'pass word=hunter2' }
    }
    $nameHiddenCases = foreach ($mark in @(
            @{ Name = 'a combining grapheme joiner (U+034F)'; Code = 0x034F }
            @{ Name = 'a variation selector (U+FE0F)'; Code = 0xFE0F }
            @{ Name = 'a combining acute accent (U+0301)'; Code = 0x0301 }
            @{ Name = 'a Hangul filler (U+3164)'; Code = 0x3164 }
            @{ Name = 'a Hangul choseong filler (U+115F)'; Code = 0x115F }
            @{ Name = 'an object replacement character (U+FFFC)'; Code = 0xFFFC }
        )) {
        $hiddenText = 'pass' + [string][char]$mark.Code + 'word=hunter2'
        @{ Label = "$($mark.Name) inside password stays in the name, so the name is not found"; Text = $hiddenText; Expected = $hiddenText }
    }
    $script:RedactionResidualCases = @($script:RedactionResidualCases) + @($nameSplitCases) + @($nameHiddenCases) + @($afterOpenStopCases) + @($keyLikeCases) + @(
        @{ Label = 'an emoji inside password is two halves, and each becomes a space'; Text = 'pass' + [char]::ConvertFromUtf32(0x1F600) + 'word=hunter2'; Expected = 'pass  word=hunter2' }
        @{ Label = 'a format character beyond the Basic Multilingual Plane (U+E0001) is two halves, and each becomes a space'; Text = 'pass' + [char]::ConvertFromUtf32(0xE0001) + 'word=hunter2'; Expected = 'pass  word=hunter2' }
        @{ Label = 'a quote that a backslash escapes is not a quote: the value of api_key is the backslash, and the rest stays'; Text = 'api_key=\"hunter2\"'; Expected = 'api_key=<redacted>"hunter2\"' }
        @{ Label = 'a JSON text inside a JSON string: a name between escaped quotes is not found'; Text = '{\"password\":\"hunter2\"}'; Expected = '{\"password\":\"hunter2\"}' }
        @{ Label = 'an escaped JSON text inside a JSON message'; Text = '{"error":"bad request: {\"password\":\"hunter2\"}"}'; Expected = '{"error":"bad request: {\"password\":\"hunter2\"}"}' }
        @{ Label = 'an escaped quote after the header and the credential'; Text = 'Authorization: Basic abc api_key=\"hunter2\"'; Expected = 'Authorization: <redacted>"hunter2\"' }
        @{ Label = 'a quoted name directly after the separator of the header, in double quotes'; Text = 'Authorization: "api_key":"hunter2"'; Expected = 'Authorization: <redacted>"hunter2"' }
        @{ Label = 'a quoted name directly after the separator of the header, in single quotes'; Text = "Authorization: 'api_key':'hunter2'"; Expected = "Authorization: <redacted>'hunter2'" }
        @{ Label = 'a quoted name directly after the separator of the header, with an equals sign'; Text = 'Authorization: "api_key"="hunter2"'; Expected = 'Authorization: <redacted>"hunter2"' }
        @{ Label = 'a quoted name directly after the separator of the header, with a space after the colon'; Text = 'Authorization: "api_key": "hunter2"'; Expected = 'Authorization: <redacted>"hunter2"' }
        @{ Label = 'a JSON escape (\u0022) around a name and a value is not read'; Text = '{\u0022password\u0022:\u0022hunter2\u0022}'; Expected = '{\u0022password\u0022:\u0022hunter2\u0022}' }
        @{ Label = 'an HTML entity (&quot;) around a name and a value is not read'; Text = '{&quot;password&quot;:&quot;hunter2&quot;}'; Expected = '{&quot;password&quot;:&quot;hunter2&quot;}' }
        @{ Label = 'an HTML entity as the quotes of a value stops the value at the ampersand'; Text = 'password=&quot;hunter2&quot;'; Expected = 'password=&quot;hunter2&quot;' }
        @{ Label = 'a percent escape (%22) around a name and a value is not read'; Text = '{%22password%22:%22hunter2%22}'; Expected = '{%22password%22:%22hunter2%22}' }
        @{ Label = 'a doubled single quote inside a value ends it'; Text = "password='a''hunter2'"; Expected = "password=<redacted>'hunter2'" }
        @{ Label = 'a doubled double quote inside a value ends it'; Text = 'password="a""hunter2"'; Expected = 'password=<redacted>"hunter2"' }
        @{ Label = 'a backtick around a name is not read'; Text = '`password`="hunter2"'; Expected = '`password`="hunter2"' }
        @{ Label = 'typographic quotes around a name and a value are not read'; Text = ([string][char]0x201C) + 'password' + ([string][char]0x201D) + ': ' + ([string][char]0x201C) + 'hunter2' + ([string][char]0x201D); Expected = ([string][char]0x201C) + 'password' + ([string][char]0x201D) + ': ' + ([string][char]0x201C) + 'hunter2' + ([string][char]0x201D) }
        @{ Label = 'three backslashes before a quote are not read'; Text = '{\\\"password\\\":\\\"hunter2\\\"}'; Expected = '{\\\"password\\\":\\\"hunter2\\\"}' }
        @{ Label = 'a name in square brackets is not read'; Text = '[api_key]="hunter2"'; Expected = '[api_key]="hunter2"' }
        @{ Label = 'a name in round brackets is not read'; Text = '(api_key)="hunter2"'; Expected = '(api_key)="hunter2"' }
        @{ Label = 'a name with an index is not read'; Text = 'api_key[0]="hunter2"'; Expected = 'api_key[0]="hunter2"' }
        @{ Label = 'a name in square brackets after the header ends the text at the bracket'; Text = 'Authorization: Basic abc [api_key]="hunter2"'; Expected = 'Authorization: <redacted>]="hunter2"' }
        @{ Label = 'an @ inside the password of a URL: what follows the second @ stays'; Text = 'https://user:pa@hunter2@host/db'; Expected = 'https://<redacted>@hunter2@host/db' }
        @{ Label = 'an @ inside the user name of a URL: what follows the second @ stays'; Text = 'https://us@er:hunter2@host/db'; Expected = 'https://<redacted>@er:hunter2@host/db' }
        @{ Label = 'the separator => takes the > as the value'; Text = 'password => hunter2'; Expected = 'password =<redacted> hunter2' }
        @{ Label = 'the separator := takes the = as the value'; Text = 'password := hunter2'; Expected = 'password :<redacted> hunter2' }
        @{ Label = 'the separator -> is not read'; Text = 'password -> hunter2'; Expected = 'password -> hunter2' }
        @{ Label = 'a value in brackets after the name is not read'; Text = 'password(hunter2)'; Expected = 'password(hunter2)' }
        @{ Label = 'an XML element is not read'; Text = '<password>hunter2</password>'; Expected = '<password>hunter2</password>' }
        @{ Label = 'a pair of XML attributes: only the word password is taken'; Text = '<add key="password" value="hunter2"/>'; Expected = '<add key=<redacted> value="hunter2"/>' }
        @{ Label = 'a bare Basic credential that no Authorization header holds is not recognised'; Text = "upstream said Basic $basicText"; Expected = "upstream said Basic $basicText" }
        @{ Label = 'a PEM block is not recognised, and its line breaks become spaces'; Text = "$pemHead`n$pemBody`n$pemFoot"; Expected = "$pemHead $pemBody $pemFoot" }
        @{ Label = 'a GitHub token with its prefix is not recognised when no name stands before it'; Text = "pushed with $githubToken"; Expected = "pushed with $githubToken" }
        @{ Label = 'an AWS access key id is not recognised when no name stands before it'; Text = "used $awsKeyId"; Expected = "used $awsKeyId" }
        @{ Label = 'a JWT with one dot only is not recognised'; Text = "got $($jwtPart[0]).$($jwtPart[1])"; Expected = "got $($jwtPart[0]).$($jwtPart[1])" }
    )

    # the first of the two exceptions to "redacting again changes nothing". A result that was cut at 300 characters can end inside a
    # replacement or right after one, and a second pass reads that end as a value. The second pass never shows more than the first one did.
    $script:RedactionCutCases = @(
        @{ Label = 'a cut that ends inside bearer <redacted>'; Text = ('x' * 280) + ' apikey = bearer hunter2'; ExpectedOnce = ('x' * 280) + ' apikey = bearer <re...'; ExpectedTwice = ('x' * 280) + ' apikey = <redacted>...' }
        @{ Label = 'a cut that ends right after a replacement'; Text = ('x' * 285) + ' key=hunter2 tail'; ExpectedOnce = ('x' * 285) + ' key=<redacted>...'; ExpectedTwice = ('x' * 285) + ' key=<redacted>' }
    )

    # the second of the two exceptions. The URL rules run before the header and name rules, and they do not match while a
    # space, a slash, a question mark, a number sign or a quote stands between the :// and the @ or ?. When a later rule takes the value that held
    # such a character, a second pass lets a URL rule take more. The second pass only adds redaction, and a third pass changes nothing.
    $script:RedactionSecondPassCases = @(
        @{ Label = 'a slash in the value of Key, between the :// and the @'; Text = 's://Key:/;@'; ExpectedOnce = 's://Key:<redacted>;@'; ExpectedTwice = 's://<redacted>@' }
        @{ Label = 'a space in the value of Authorization, between the :// and the ?'; Text = 'http://Authorization:c }?'; ExpectedOnce = 'http://Authorization:<redacted>}?'; ExpectedTwice = 'http://Authorization:<redacted>}?<redacted>' }
        @{ Label = 'a number sign in the value of token, between the :// and the @'; Text = 'c://token:a#b}@'; ExpectedOnce = 'c://token:<redacted>}@'; ExpectedTwice = 'c://<redacted>@' }
        @{ Label = 'a question mark in the value of token, between the :// and the @'; Text = 'c://token:a?b}@'; ExpectedOnce = 'c://token:<redacted>}@'; ExpectedTwice = 'c://<redacted>@' }
        @{ Label = 'a space in the value of Proxy-Authorization, with a host after the @'; Text = 'ftp://Proxy-Authorization:c d}@host'; ExpectedOnce = 'ftp://Proxy-Authorization:<redacted>}@host'; ExpectedTwice = 'ftp://<redacted>@host' }
        @{ Label = 'a quote in the value of token, between the :// and the ?'; Text = 'http://token="q"}?'; ExpectedOnce = 'http://token=<redacted>}?'; ExpectedTwice = 'http://token=<redacted>}?<redacted>' }
    )

    # where the text of an Authorization header ends. A quote that opens the value of a credential name is part of it, so the credential that
    # follows the header goes with it; a quote after any other name, and the quote that closes a string that holds the header, still end it.
    # Each word that the last rule knows is tried once after the header, so that the header and that rule cannot come to know different words.
    $headerNameCases = foreach ($credentialName in @('token', 'key', 'secret', 'password', 'passwd', 'pwd', 'signature', 'credential', 'authorization', 'cookie', 'sig', 'x-sig', 'AccountKey', 'client_secret', 'refresh_token', 'SharedAccessKey')) {
        @{ Label = "the name $credentialName after the header, with a value in double quotes"; Text = "Authorization: Basic abc $credentialName=`"hunter2`""; Expected = 'Authorization: <redacted>' }
    }
    $paddedBasic = 'bGdiNr' + 'PWd' + 'Yp='
    $closingFollowerCases = foreach ($kind in $quoteKinds) {
        $quote = $kind.Quote
        foreach ($follower in @('.', '!', '?', '>', '/', '&', '<', '|', '#', '$', '%', '(', '[', '{', '*', '+', '-', '_', '~', '@', '^', '`', '\', ' ', 'a', 'Z', '7')) {
            @{ Label = "a closing $($kind.Name) quote followed by '$follower' does not matter: the credential after the header goes with the header"; Text = "Authorization: Basic abc api_key=${quote}hunter2${quote}${follower}tail"; Expected = 'Authorization: <redacted>' }
        }
    }
    $closingDelimiterCases = foreach ($kind in $quoteKinds) {
        $quote = $kind.Quote
        foreach ($delimiter in @(',', ';', ')', ']', '}', '"', "'")) {
            @{ Label = "a closing $($kind.Name) quote followed by '$delimiter' ends the text of the header after the value"; Text = "Authorization: Basic abc api_key=${quote}hunter2${quote}${delimiter}tail"; Expected = "Authorization: <redacted>${delimiter}tail" }
        }
    }
    $afterOpenCases = foreach ($kind in $quoteKinds) {
        $quote = $kind.Quote
        $other = $(if ($quote -eq '"') { "'" } else { '"' })
        foreach ($first in @('a', '7', '-', '_', '+', '/', '.', '~', '$', '!', '?', '&', '|', '<', '@', '#', '%', '(', '[', '{', '*', '^', '=', ':', '`', '\', $other)) {
            @{ Label = "a $($kind.Name) quote followed by '$first' opens a value: the credential after the header goes with the header"; Text = "Authorization: Basic abc api_key=${quote}${first}hunter2${quote}"; Expected = 'Authorization: <redacted>' }
        }
        @{ Label = "an empty value in $($kind.Name) quotes ends the text of the header at its quote"; Text = "Authorization: Basic abc api_key=${quote}${quote}"; Expected = "Authorization: <redacted>${quote}${quote}" }
        @{ Label = "a $($kind.Name) quote at the very end of the text closes the string that holds the header, and nothing is taken"; Text = "Authorization: Basic abc api_key=${quote}"; Expected = "Authorization: <redacted>${quote}" }
        @{ Label = "a header that ends in the padding of a base64 credential, then the closing $($kind.Name) quote at the end of the text"; Text = "x ${quote}Authorization: Basic ${paddedBasic}${quote}"; Expected = "x ${quote}Authorization: <redacted>${quote}" }
        @{ Label = "an empty value in $($kind.Name) quotes, then a credential with a value: that credential is still read"; Text = "Authorization: Basic abc key=${quote}${quote} token=${quote}hunter2${quote}${quote}"; Expected = "Authorization: <redacted>${quote}${quote} token=<redacted>${quote}" }
        @{ Label = "two header labels, an empty value in $($kind.Name) quotes and a credential that a quote of the other kind follows"; Text = "Authorization: Authorization: ${quote}${quote} key=${quote}hunter2${quote}${other}"; Expected = "Authorization: <redacted>${quote}${quote} key=<redacted>${other}" }
        @{ Label = "a value in $($kind.Name) quotes whose closing quote is missing goes with the header"; Text = "Authorization: Basic abc api_key=${quote}hunter2"; Expected = 'Authorization: <redacted>' }
        @{ Label = "an escaped quote inside a value in $($kind.Name) quotes does not end the value"; Text = "Authorization: Basic abc api_key=${quote}a\${quote}hunter2${quote}"; Expected = 'Authorization: <redacted>' }
    }
    # the next key of a JSON text or a Python dictionary after a header that ends in a credential word and a separator, so that its
    # quote is the quote that closes the string. The first character of that key is every printable character that is not a quote or a backslash.
    $nextKeyCases = foreach ($first in (32..126 | ForEach-Object { [string][char]$_ } | Where-Object { $_ -notin @('"', "'", '\') })) {
        @{ Label = "the next key of the JSON text starts with '$first' after a header that ends in the quote of its string"; Text = '{"h":"Authorization: Basic ' + $paddedBasic + '","' + $first + 'password":"hunter2"}'; Expected = '{"h":"Authorization: <redacted>","' + $first + 'password":<redacted>}' }
        @{ Label = "the next key of the Python dictionary starts with '$first' after a header that ends in the quote of its string"; Text = "{'h': 'Authorization: SharedKey acct:key=', '${first}password': 'hunter2'}"; Expected = "{'h': 'Authorization: <redacted>', '${first}password': <redacted>}" }
    }
    $script:HeaderCredentialCases = @($headerNameCases) + @($closingFollowerCases) + @($closingDelimiterCases) + @($afterOpenCases) + @($nextKeyCases) + @(
        @{ Label = 'the Authorization label of a CGI environment (HTTP_AUTHORIZATION) is taken whole, with the credential after its first word'; Text = 'HTTP_AUTHORIZATION=Basic hunter1 hunter2'; Expected = 'HTTP_AUTHORIZATION=<redacted>' }
        @{ Label = 'the same with a colon'; Text = 'HTTP_AUTHORIZATION: Basic hunter1 hunter2'; Expected = 'HTTP_AUTHORIZATION: <redacted>' }
        @{ Label = 'an Authorization label with an underscore before it'; Text = '_Authorization: Negotiate hunter1 hunter2'; Expected = '_Authorization: <redacted>' }
        @{ Label = 'an Authorization label with a letter before it'; Text = 'xauthorization: Basic hunter1 hunter2'; Expected = 'xauthorization: <redacted>' }
        @{ Label = 'a Proxy-Authorization label with an underscore before it'; Text = '_Proxy-Authorization: Basic hunter1 hunter2'; Expected = '_Proxy-Authorization: <redacted>' }
        @{ Label = 'a word that ends in authorization, with a colon, is taken whole as well'; Text = 'reauthorization: please sign in again'; Expected = 'reauthorization: <redacted>' }
        @{ Label = 'a name character glued to the closing quote of the credential after the header goes with the header'; Text = 'Authorization: Basic abc api_key="hunter2"tail'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a value in single quotes inside a JSON string goes with the header'; Text = '{"msg":"Authorization: Basic abc api_key=''hunter2''"}'; Expected = '{"msg":"Authorization: <redacted>"}' }
        @{ Label = 'a value in double quotes inside a string in single quotes goes with the header'; Text = '''Authorization: Basic abc api_key="hunter2"'''; Expected = '''Authorization: <redacted>''' }
        @{ Label = 'a value in double quotes in the text of an XML element goes with the header, and so does the closing tag'; Text = '<m>Authorization: Basic abc api_key="hunter2"</m>'; Expected = '<m>Authorization: <redacted>' }
        @{ Label = 'a vertical bar after the closing quote of the value does not matter'; Text = 'Authorization: Basic abc api_key="hunter2"|next=1'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a value in single quotes inside a JSON string, then the next member of the JSON text'; Text = '{"msg":"Authorization: Basic abc api_key=''hunter2''","password":"hunter3"}'; Expected = '{"msg":"Authorization: <redacted>","password":<redacted>}' }
        @{ Label = 'a value in double quotes inside a Python dictionary, then the next entry'; Text = '{''msg'': ''Authorization: Basic abc api_key="hunter2"'', ''password'': ''hunter3''}'; Expected = '{''msg'': ''Authorization: <redacted>'', ''password'': <redacted>}' }
        @{ Label = 'a value in double quotes inside a Python list'; Text = '[''Authorization: Basic abc token="hunter2"'', ''x'']'; Expected = '[''Authorization: <redacted>'', ''x'']' }
        @{ Label = 'a value in single quotes inside an XML attribute'; Text = '<a h="Authorization: Basic abc api_key=''hunter2''"/>'; Expected = '<a h="Authorization: <redacted>"/>' }
        @{ Label = 'a base64 credential that holds the word pwd and ends in one equals sign: the closing quote of the string that holds the header does not open a value'; Text = '{"h":"Authorization: Basic ' + $paddedBasic + '","password":"hunter2"}'; Expected = '{"h":"Authorization: <redacted>","password":<redacted>}' }
        @{ Label = 'the same, with spaces after the colon and the comma of the JSON text'; Text = '{"h": "Authorization: Basic ' + $paddedBasic + '", "password": "hunter2"}'; Expected = '{"h": "Authorization: <redacted>", "password": <redacted>}' }
        @{ Label = 'the same, as the attributes of an XML element'; Text = '<a h="Authorization: Basic ' + $paddedBasic + '" password="hunter2"/>'; Expected = '<a h="Authorization: <redacted>" password=<redacted>' }
        @{ Label = 'the same, as a Python dictionary with an empty parameter that ends in the word key'; Text = "{'h': 'Authorization: SharedKey acct:key=', 'password': 'hunter2'}"; Expected = "{'h': 'Authorization: <redacted>', 'password': <redacted>}" }
        @{ Label = 'a header text that ends in an empty parameter (pwd:) before the next key of the JSON text'; Text = '{"h":"Authorization: Negotiate abc pwd:","api_key":"hunter2"}'; Expected = '{"h":"Authorization: <redacted>","api_key":<redacted>}' }
        @{ Label = 'two header labels after one another, then a quoted name: the quoted name is a name and not a value'; Text = 'Authorization: Authorization: "pwd": "hunter2"'; Expected = 'Authorization: <redacted>"pwd": <redacted>' }
        @{ Label = 'a label that ends in a credential word and a separator, then a quoted name'; Text = 'Authorization: Basic abc token: "api_key":"hunter2"'; Expected = 'Authorization: <redacted>"api_key":<redacted>' }
        @{ Label = 'the same with a space between the quoted name and its colon: still a name and not a value'; Text = 'Authorization: Basic abc token: "api_key" : "hunter2"'; Expected = 'Authorization: <redacted>"api_key" : <redacted>' }
        @{ Label = 'a full stop after the closing quote of the credential, as in a sentence'; Text = 'failed with Authorization: Basic abc api_key="hunter2".'; Expected = 'failed with Authorization: <redacted>' }
        @{ Label = 'the header and the credential as the attributes of an XML element'; Text = '<c Authorization="Basic abc" api_key="hunter2"/>'; Expected = '<c Authorization=<redacted>' }
        @{ Label = 'the header inside square brackets'; Text = '[Authorization: Basic abc api_key="hunter2"]'; Expected = '[Authorization: <redacted>]' }
        @{ Label = 'the text of the header ends at a closing round bracket'; Text = 'Authorization: Basic abc) tail'; Expected = 'Authorization: <redacted>) tail' }
        @{ Label = 'the text of the header ends at a closing square bracket'; Text = 'Authorization: Basic abc] tail'; Expected = 'Authorization: <redacted>] tail' }
        @{ Label = 'a name that is not a credential name (user) still ends the text of the header at its quote'; Text = 'Authorization: Basic abc user="bob"'; Expected = 'Authorization: <redacted>"bob"' }
        @{ Label = 'design is not a credential name, because sig must be a whole segment of a name'; Text = 'Authorization: Basic abc design="bob"'; Expected = 'Authorization: <redacted>"bob"' }
        @{ Label = 'a name that ends in sig with no separator before it (xsig) is not a credential name either'; Text = 'Authorization: Basic abc xsig="bob"'; Expected = 'Authorization: <redacted>"bob"' }
        @{ Label = 'a credential name in capitals is read as the last rule reads it'; Text = 'Authorization: Basic abc API_KEY="hunter2"'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'the second pair of quotes ends the text when its name is not a credential name'; Text = 'Authorization: Basic abc api_key="hunter2" user="bob" tail'; Expected = 'Authorization: <redacted>"bob" tail' }
        @{ Label = 'a field of a logfmt line with a quoted value ends the text when its name is not a credential name'; Text = 'level=info Authorization="Basic abc" method=GET path="/x" status=200'; Expected = 'level=info Authorization=<redacted>"/x" status=200' }
        @{ Label = 'the closing quote of a JSON string that holds the header still ends the text after base64 padding of two equals signs'; Text = '{"h":"Authorization: Basic YWJjZA==","other":"keep"}'; Expected = '{"h":"Authorization: <redacted>","other":"keep"}' }
        @{ Label = 'the closing quote of a JSON string that holds the header still ends the text after base64 padding of one equals sign'; Text = '{"h":"Authorization: Basic YWJjZAA=","other":"keep"}'; Expected = '{"h":"Authorization: <redacted>","other":"keep"}' }
        @{ Label = 'the closing quote of a JSON string that holds a Proxy-Authorization header still ends the text after a colon'; Text = '{"h":"Proxy-Authorization: Basic abc:","other":"keep"}'; Expected = '{"h":"Proxy-Authorization: <redacted>","other":"keep"}' }
    )

    # what the quote of a string that holds the header does when a character outside the list follows it. The quote is read as
    # the start of a value, the key that the text up to the next quote holds goes with the header, and its value stays. The help lists this.
    $script:RedactionResidualCases = @($script:RedactionResidualCases) + @(
        @{ Label = 'a quote that closes the JSON string that holds the header but is followed by a vertical bar is read as the start of a value'; Text = '{"h":"Authorization: Basic ' + $paddedBasic + '"|"password":"hunter2"}'; Expected = '{"h":"Authorization: <redacted>":"hunter2"}' }
        @{ Label = 'the same in a Python dictionary'; Text = "{'h': 'Authorization: SharedKey acct:key='|'password': 'hunter2'}"; Expected = "{'h': 'Authorization: <redacted>': 'hunter2'}" }
    )

    # a Cookie header that follows an Authorization header is taken whole. The Cookie rule runs first: an Authorization rule
    # that ran first would take the Cookie label as a part of its text and stop at the first semicolon, and the cookies after the first would stay.
    $script:HeaderCookieCases = @(
        @{ Label = 'a Cookie header after an Authorization header, with two cookies and a header after them'; Text = "GET /x HTTP/1.1`nAuthorization: Basic abc`nCookie: sid=hunter1; other=hunter2`nAccept: */*"; Expected = 'GET /x HTTP/1.1 Authorization: <redacted>' }
        @{ Label = 'a Proxy-Authorization header, an Authorization header and then a Cookie header'; Text = "Proxy-Authorization: Basic abc`nAuthorization: Basic def`nCookie: a=hunter1; b=hunter2"; Expected = 'Proxy-Authorization: <redacted>' }
        @{ Label = 'a Set-Cookie header after an Authorization header'; Text = "Authorization: Basic abc`nSet-Cookie: sid=hunter1; Path=/"; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a Cookie header on the same line as an Authorization header'; Text = 'Authorization: Basic abc Cookie: sid=hunter1; other=hunter2'; Expected = 'Authorization: <redacted>' }
        @{ Label = 'a Cookie header before an Authorization header'; Text = "Cookie: a=hunter1; b=hunter2`nAuthorization: Basic def"; Expected = 'Cookie: <redacted>' }
        @{ Label = 'a comma between an Authorization header and a Cookie header: both are taken'; Text = 'Authorization: Basic abc, Cookie: a=hunter1; b=hunter2'; Expected = 'Authorization: <redacted>, Cookie: <redacted>' }
        @{ Label = 'a Cookie label with a letter before it'; Text = 'xcookie: sid=hunter1; other=hunter2'; Expected = 'xcookie: <redacted>' }
        @{ Label = 'a Cookie label with a letter and a digit before it'; Text = 'a1cookie: sid=hunter1; other=hunter2'; Expected = 'a1cookie: <redacted>' }
        @{ Label = 'the Cookie label of a CGI environment (HTTP_COOKIE)'; Text = 'HTTP_COOKIE: sid=hunter1; other=hunter2'; Expected = 'HTTP_COOKIE: <redacted>' }
        @{ Label = 'a Set-Cookie label with letters before it'; Text = 'myset-cookie: sid=hunter1; Path=/'; Expected = 'myset-cookie: <redacted>' }
    )

    # redacting twice gives what redacting once gives. The messages are built from the shapes of the rules: the cases above, and a few that
    # put several shapes in one message over several lines.
    $script:IdempotenceCases = @($script:RedactionCases) + @($script:HeaderBreakCases) + @($script:FormatCharacterCases) + @($script:QuotedValueCases) + @($script:HeaderCredentialCases) + @($script:HeaderCookieCases) + @($script:RedactionResidualCases) + @(
        @{ Label = 'a Cookie header between two lines'; Text = "first line`nCookie: a=b`nlast line" }
        @{ Label = 'a bearer token and a JWT on two lines'; Text = "Authorization: Bearer abc.def`nretry with token $jwt" }
        @{ Label = 'a URL with credentials and a query, then a Set-Cookie header'; Text = "GET https://user:pw@host.example/p?sig=abc&se=1 failed`nSet-Cookie: sid=1" }
        @{ Label = 'two headers after one another'; Text = "Authorization: Basic abc`r`nCookie: sid=1`r`nplain" }
        @{ Label = 'key and token on separate lines'; Text = "key=abcdef`ntoken=ghijkl`nstatus: 404" }
        @{ Label = 'a message with no credential and a line break'; Text = "The module needs the Reader role`non rg-twin." }
        @{ Label = 'a message of 400 plain characters, which is cut'; Text = ('y' * 400) }
    )
}

BeforeAll {
    # The made-up secret word is put together here and where the cases are made, so that no line of this file holds it whole.
    $script:CanaryWord = 'CAN' + 'ARY'
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:CommonPath = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:OrchestratorPath = Join-Path $script:LibDir 'ScanOrchestrator.psm1'
    $script:ProfilePath = Join-Path $script:LibDir 'ScanProfile.psm1'
    $script:MockEngineDir = Join-Path $script:RepoRoot 'tests' 'scan' 'mock-engines'
    $script:MockCatalogDir = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures' 'profiles' 'mock-catalog'
    $script:FaultCatalogDir = Join-Path $script:RepoRoot 'tests' 'scan' 'fixtures' 'profiles' 'mock-faults'
    $script:SchemaText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json') -Raw
    $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $script:EngineDir = Join-Path $TestDrive 'engines'
    $script:LogDir = Join-Path $TestDrive 'logs'
    $null = New-Item -ItemType Directory -Path $script:EngineDir -Force
    $null = New-Item -ItemType Directory -Path $script:LogDir -Force
    # The four well-behaved mock descriptors and the two fault descriptors together. Items made in a Describe are removed
    # when it ends, so the shared catalog is made here.
    $script:MockCatalogAll = Join-Path $TestDrive 'catalog-mock-all'
    $null = New-Item -ItemType Directory -Path $script:MockCatalogAll -Force
    foreach ($folder in @($script:MockCatalogDir, $script:FaultCatalogDir)) { Copy-Item -Path (Join-Path $folder '*.json') -Destination $script:MockCatalogAll }

    # A real az must never run here: take it off the path, give a stray one an empty configuration folder, and put a
    # stand-in that stops the test at global scope, where a module that calls az would find it.
    $script:SavedPath = $env:PATH
    $script:SavedAzureConfigDir = $env:AZURE_CONFIG_DIR
    $separator = [System.IO.Path]::PathSeparator
    $kept = @($env:PATH -split [regex]::Escape($separator) | Where-Object {
            $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'az.cmd') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $_ 'az.exe') -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $_ 'az') -PathType Leaf)
        })
    $env:PATH = $kept -join $separator
    $env:AZURE_CONFIG_DIR = Join-Path $TestDrive 'azure-config-empty'
    function global:az { $global:LASTEXITCODE = 99; throw 'az was called: no scan test may reach Azure' }

    if (Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue) { throw 'The result schema accepted an empty object, so Test-Json cannot be trusted here.' }

    # No -Force on Common: it is shared with the other suites of this run.
    Import-Module $script:CommonPath
    Import-Module $script:ProfilePath -Force
    Import-Module $script:OrchestratorPath -Force
    # pwsh 7.4 writes a BigInteger with ConvertTo-Json as an object, so a result or a descriptor that this file serialises goes through the helper. No -Force: the orchestrator loaded it.
    Import-Module (Join-Path $script:LibDir 'ScanJson.psm1')

    # The scripted engine follows the scan-module-context entrypoint and does what Options.behavior says. It writes a JSON line to
    # Options.logPath for each step, so a test can see the order, the context and the options it received.
    $script:ScriptedEngineText = @'
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-Option {
    param([string]$Name, $Default)
    if ($Options.ContainsKey($Name)) { return $Options[$Name] }
    $Default
}
$behavior = [string](Get-Option 'behavior' 'result')
$engineId = [string](Get-Option 'engineId' 'scripted')
$logPath = [string](Get-Option 'logPath' '')

function Write-EngineLog {
    param([string]$Kind, [System.Collections.IDictionary]$Extra)
    if ($logPath.Length -eq 0) { return }
    $entry = [ordered]@{ kind = $Kind; id = $engineId; pid = $PID; ticks = [datetime]::UtcNow.Ticks }
    if ($null -ne $Extra) { foreach ($name in $Extra.Keys) { $entry[$name] = $Extra[$name] } }
    [System.IO.File]::AppendAllText($logPath, (ConvertTo-Json -InputObject $entry -Compress -Depth 6) + "`n")
}

function Get-DeadlineTicks {
    $property = $Context.PSObject.Properties['DeadlineUtc']
    if ($null -eq $property -or $null -eq $property.Value) { return -1L }
    ([datetime]$property.Value).ToUniversalTime().Ticks
}

function Wait-ForDeadline {
    $ticks = Get-DeadlineTicks
    # Give up after 20 seconds, so a deadline that was set wrongly fails a test instead of hanging the suite.
    $giveUp = [datetime]::UtcNow.AddSeconds(20).Ticks
    while ($ticks -ge 0 -and [datetime]::UtcNow.Ticks -lt $ticks -and [datetime]::UtcNow.Ticks -lt $giveUp) { Start-Sleep -Milliseconds 50 }
}

if ($Preflight) {
    Write-EngineLog -Kind 'preflight' -Extra @{ deadlineTicks = (Get-DeadlineTicks) }
    switch ($behavior) {
        'preflight-fail' {
            return @(
                [pscustomobject]@{ id = 'first-check'; ok = $true; kind = 'customer-config'; message = 'ready' }
                [pscustomobject]@{ id = [string](Get-Option 'failId' 'license'); ok = $false; kind = 'license'; message = 'not licensed' }
            )
        }
        'preflight-throws' { throw 'preflight failure' }
        'preflight-bad-id' { return @([pscustomobject]@{ id = 'Not A Token'; ok = $false; kind = 'x'; message = 'y' }) }
        'preflight-bad-ok' { return @([pscustomobject]@{ id = 'a-check'; ok = 'yes'; kind = 'x'; message = 'y' }) }
        'preflight-slow' {
            Wait-ForDeadline
            $null = Invoke-ScanAzRest -Context $Context -Uri '/x?api-version=1'
            throw 'the deadline did not stop the wrapper'
        }
        default { return @([pscustomobject]@{ id = 'a-check'; ok = $true; kind = 'customer-config'; message = 'ready' }) }
    }
}

function New-Result {
    param([string]$State)
    $now = [datetime]::UtcNow.ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    $full = [pscustomobject]@{ unit = 'items'; total = 10; inspected = 10; skipped = 0; timedOut = 0; failed = 0 }
    $part = [pscustomobject]@{ unit = 'items'; total = 10; inspected = 4; skipped = 0; timedOut = 6; failed = 0 }
    $coverage = switch ($State) {
        'complete' { [pscustomobject]@{ state = 'complete'; scope = $full; fraction = 1 } }
        'partial' { [pscustomobject]@{ state = 'partial'; reason = 'timeout'; scope = $part; fraction = 0.4 } }
        'skipped' { [pscustomobject]@{ state = 'skipped'; reason = 'max-scan-gb-exceeded'; fraction = 0 } }
        'unavailable' { [pscustomobject]@{ state = 'unavailable'; reason = 'license'; fraction = 0 } }
        'not-applicable' { [pscustomobject]@{ state = 'not-applicable'; reason = 'no-matching-workload'; fraction = 0 } }
        default { throw "Unknown state $State" }
    }
    $result = [pscustomobject]@{
        schemaVersion = '1.0'
        engine        = [pscustomobject]@{ id = $engineId; version = '1.0.0'; sources = @() }
        mode          = 'advisory'
        required      = $false
        startedAt     = $now
        completedAt   = $now
        durationMs    = 0
        coverage      = $coverage
        findings      = @()
    }
    $severity = [string](Get-Option 'severity' '')
    if ($severity.Length -gt 0) {
        $result.findings = @([pscustomobject]@{ id = 'f-1'; severity = $severity; category = [string](Get-Option 'category' 'posture'); title = 'A finding' })
    }
    $result
}

$refsProperty = $Context.PSObject.Properties['RestoredRefs']
$priorProperty = $Context.PSObject.Properties['PriorResults']
Write-EngineLog -Kind 'run-start' -Extra @{
    deadlineTicks = (Get-DeadlineTicks)
    prior         = @($(if ($null -ne $priorProperty) { @($priorProperty.Value) | Where-Object { $null -ne $_ } | ForEach-Object { $_.engine.id } }))
    refs          = $(if ($null -ne $refsProperty) { @($refsProperty.Value).Count } else { -1 })
    cellType      = [string]$Context.CellType
    optionNames   = @($Options.Keys | Sort-Object)
}
$sleep = [int](Get-Option 'sleepMs' 0)
if ($sleep -gt 0) { Start-Sleep -Milliseconds $sleep }
$result = New-Result -State ([string](Get-Option 'state' 'complete'))
Write-EngineLog -Kind 'run-end'

switch ($behavior) {
    'result' { return $result }
    'throws' { throw 'scripted engine failure' }
    'throw-canary' {
        # The pieces are put together here, so that no line of this file holds a value that a secret scanner could take for a credential.
        $word = 'CAN' + 'ARY'
        $token = @('eyJhbGciOiJSUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', ($word + 'JWTSIGNATURE')) -join '.'
        throw ("call failed for https://acct.blob.core.windows.net/c/b?sv=2022-11-02&sig=${word}SIG123&se=2026-10-27 with Authorization: Bearer ${word}BEARER.abc-def_123 and password=hunter2$($word.ToLowerInvariant()) and token=${word}TOKEN9 and $token`nsecond line")
    }
    'throw-long' { throw ('long-message-' * 100) }
    'two-objects' { $result; $result; return }
    'nothing' { return }
    'string' { return 'a string' }
    'number' { return 42 }
    'one-in-array' { return @($result) }
    'datetime-values' {
        $result.startedAt = [datetime]::new(2026, 10, 26, 10, 0, 0, [System.DateTimeKind]::Utc)
        $result.completedAt = [datetime]::new(2026, 10, 26, 10, 0, 2, 500, [System.DateTimeKind]::Utc)
        return $result
    }
    'hashtable-result' {
        return [ordered]@{
            schemaVersion = '1.0'
            engine        = [ordered]@{ id = $engineId; version = '1.0.0'; sources = @() }
            mode          = 'gate'
            required      = $true
            startedAt     = '2026-10-26T10:00:00.000Z'
            completedAt   = '2026-10-26T10:00:01.000Z'
            durationMs    = 1000
            coverage      = [ordered]@{ state = 'complete'; scope = [ordered]@{ unit = 'items'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }; fraction = 1 }
            findings      = @()
        }
    }
    'bad-schema' { $result.PSObject.Properties.Remove('coverage'); return $result }
    'extra-member' { Add-Member -InputObject $result -NotePropertyName 'unexpected' -NotePropertyValue 1; return $result }
    'bad-state-case' { $result.coverage.state = 'Complete'; return $result }
    'wrong-id' { $result.engine.id = 'someone-else'; return $result }
    'time-order' { $result.startedAt = '2026-10-26T12:00:00.000Z'; $result.completedAt = '2026-10-26T11:00:00.000Z'; return $result }
    'bad-date-start-feb30' { $result.startedAt = '2026-02-30T00:00:00.000Z'; return $result }
    'bad-date-end-feb30' { $result.completedAt = '2026-02-30T00:00:00.000Z'; return $result }
    'bad-date-start-parts' { $result.startedAt = '2026-13-45T25:61:61Z'; return $result }
    'bad-date-end-parts' { $result.completedAt = '2026-13-45T25:61:61Z'; return $result }
    'bad-date-start-month0' { $result.startedAt = '2026-00-10T00:00:00.000Z'; return $result }
    'bad-date-end-month0' { $result.completedAt = '2026-00-10T00:00:00.000Z'; return $result }
    'complete-short' { $result.coverage.scope.inspected = 9; return $result }
    'advisory-category' { $result.findings = @([pscustomobject]@{ id = 'f-1'; severity = 'info'; category = 'advisory'; title = 'A summary' }); return $result }
    'triage-summary' { $result.findings = @([pscustomobject]@{ id = 'f-1'; severity = 'info'; category = 'advisory'; title = 'A summary' }); return $result }
    'catch-deadline' {
        Wait-ForDeadline
        try { $null = Invoke-ScanAzRest -Context $Context -Uri '/x?api-version=1' }
        catch {
            if ($_.Exception.GetType().Name -ceq 'ScanDeadlineExceeded') { return (New-Result -State 'partial') }
            throw
        }
        throw 'the deadline did not stop the wrapper'
    }
    'slow-az' {
        Wait-ForDeadline
        $null = Invoke-ScanAzRest -Context $Context -Uri '/x?api-version=1'
        throw 'the deadline did not stop the wrapper'
    }
    'process-state' {
        Set-Location -LiteralPath ([string](Get-Option 'location' ''))
        Set-Item -LiteralPath 'Env:\SCAN_LIMITS_STATE' -Value 'set-by-module'
        Set-Variable -Name 'ScanLimitsState' -Scope Global -Value 'set-by-module'
        return $result
    }
    'see-process-state' {
        $seenGlobal = Get-Variable -Name 'ScanLimitsState' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        Write-EngineLog -Kind 'process-state-seen' -Extra @{ location = (Get-Location).Path; env = [string]$env:SCAN_LIMITS_STATE; global = [string]$seenGlobal }
        return $result
    }
    'change-ref' { $Context.RestoredRefs[0].kind = 'changed-by-module'; return $result }
    'see-ref' { Write-EngineLog -Kind 'ref-seen' -Extra @{ seenKind = [string]$Context.RestoredRefs[0].kind }; return $result }
    'hostile-number' {
        # A number of a type that an option cannot carry: hostile names it and member says where it goes, so that the options stay plain JSON.
        $hostile = switch ([string](Get-Option 'hostile' '')) {
            'uint64-max' { [uint64]::MaxValue }
            'long-max' { [long]::MaxValue }
            'bigint-2-70' { [System.Numerics.BigInteger]::Pow(2, 70) }
            'double-1e19' { [double]1e19 }
            'decimal-max' { [decimal]::MaxValue }
            'byte-9' { [byte]9 }
            'uint64-7' { [uint64]7 }
            'bigint-7' { [System.Numerics.BigInteger]7 }
            'decimal-7' { [decimal]7 }
            'double-7' { [double]7 }
            'byte-0' { [byte]0 }
            'byte-1' { [byte]1 }
            'uint64-1' { [uint64]1 }
            'bigint-1' { [System.Numerics.BigInteger]1 }
            'int16-0' { [int16]0 }
            'single-half' { [single]0.5 }
            'decimal-half' { [decimal]0.5 }
            'double-max' { [double]::MaxValue }
            'nan' { [double]::NaN }
            'infinity' { [double]::PositiveInfinity }
            'negative' { -1 }
            'numeric-string' { '7' }
            default { throw 'Unknown hostile number' }
        }
        switch ([string](Get-Option 'member' '')) {
            'inspected-and-total' { $result.coverage.scope.inspected = $hostile; $result.coverage.scope.total = $hostile }
            'inspected' { $result.coverage.scope.inspected = $hostile }
            'total' { $result.coverage.scope.total = $hostile }
            'skipped' { $result.coverage.scope.skipped = $hostile }
            'timed-out' { $result.coverage.scope.timedOut = $hostile }
            'failed' { $result.coverage.scope.failed = $hostile }
            'duration' { $result.durationMs = $hostile }
            'fraction' { $result.coverage.fraction = $hostile }
            'score' { $result | Add-Member -NotePropertyName 'scores' -NotePropertyValue ([pscustomobject]@{ securityScore = $hostile }) }
            'confidence' { $result.findings = @([pscustomobject]@{ id = 'f-1'; severity = 'low'; category = 'posture'; title = 'A finding'; confidence = $hostile }) }
            'estimated-usd' { $result | Add-Member -NotePropertyName 'cost' -NotePropertyValue ([pscustomobject]@{ estimatedUsd = $hostile }) }
            'metered-units' { $result | Add-Member -NotePropertyName 'cost' -NotePropertyValue ([pscustomobject]@{ meteredUnits = $hostile }) }
            default { throw 'Unknown member' }
        }
        return $result
    }
    'talk-throw' {
        $text = [string](Get-Option 'text' '')
        Write-Warning $text
        Write-Host $text
        throw $text
    }
    default { throw "Unknown behavior $behavior" }
}
'@
    [System.IO.File]::WriteAllText((Join-Path $script:EngineDir 'Invoke-ScriptedEngine.ps1'), $script:ScriptedEngineText, $script:Utf8NoBom)

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try {
            $null = & $Script
            $null
        }
        catch {
            $_
        }
    }

    function Test-ResultSchema {
        param([Parameter(Mandatory)]$Result)
        [bool](ConvertTo-ScanJson -InputObject $Result -Depth 20 -Compress | Test-Json -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }

    function Get-Result {
        param(
            [Parameter(Mandatory)]$Run,
            [Parameter(Mandatory)][string]$Id
        )
        $found = @($Run.results | Where-Object { [string]::Equals([string]$_.engine.id, $Id, [System.StringComparison]::Ordinal) })
        if ($found.Count -ne 1) { throw "Expected one result for '$Id' but found $($found.Count)." }
        $found[0]
    }

    function Get-ReasonOf {
        param([Parameter(Mandatory)]$Result)
        $property = $Result.coverage.PSObject.Properties['reason']
        if ($null -eq $property) { return $null }
        $property.Value
    }

    # The number that the hostile-number sweep put in one member of a result: the reading side of the 'hostile-number' behaviour of the scripted module.
    function Get-NumberAt {
        param(
            [Parameter(Mandatory)]$Result,
            [Parameter(Mandatory)][string]$Member
        )
        switch ($Member) {
            'inspected-and-total' { $Result.coverage.scope.inspected }
            'inspected' { $Result.coverage.scope.inspected }
            'total' { $Result.coverage.scope.total }
            'skipped' { $Result.coverage.scope.skipped }
            'timed-out' { $Result.coverage.scope.timedOut }
            'failed' { $Result.coverage.scope.failed }
            'duration' { $Result.durationMs }
            'fraction' { $Result.coverage.fraction }
            'score' { $Result.scores.securityScore }
            'confidence' { $Result.findings[0].confidence }
            'estimated-usd' { $Result.cost.estimatedUsd }
            'metered-units' { $Result.cost.meteredUnits }
            default { throw "Unknown member $Member" }
        }
    }

    function Sort-Ordinal {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '')]
        param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Value)
        $copy = [string[]]@($Value)
        [Array]::Sort($copy, [System.StringComparer]::Ordinal)
        $copy
    }

    function New-GateResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][string]$Mode,
            [Parameter(Mandatory)][bool]$Required,
            [Parameter(Mandatory)][string]$State,
            [string]$Severity = ''
        )
        $arguments = @{ EngineId = $Id; Mode = $Mode; Required = $Required; CoverageState = $State }
        switch ($State) {
            'complete' { $arguments['Scope'] = @{ unit = 'files'; total = 10; inspected = 10; skipped = 0; timedOut = 0; failed = 0 } }
            'partial' { $arguments['Scope'] = @{ unit = 'files'; total = 10; inspected = 4; skipped = 0; timedOut = 6; failed = 0 }; $arguments['Reason'] = 'timeout' }
            default { $arguments['Reason'] = 'a-reason' }
        }
        if ($Severity.Length -gt 0) { $arguments['Finding'] = @(New-ScanFinding -Id 'f-1' -Severity $Severity -Category posture -Title 'A finding') }
        New-ScanEngineResult @arguments
    }

    # One descriptor for each module spec, written to a folder under $TestDrive. Every module defaults to enabled,
    # advisory, not required in every CELL type, and runs the scripted engine unless the spec says otherwise.
    function New-TestCatalog {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [Parameter(Mandatory)][string]$Name,
            [Parameter(Mandatory)][hashtable[]]$Module
        )
        $folder = Join-Path $TestDrive "catalog-$Name"
        $null = New-Item -ItemType Directory -Path $folder -Force
        foreach ($spec in $Module) {
            $descriptor = Get-Content -LiteralPath (Join-Path $script:MockCatalogDir 'mock-complete.json') -Raw | ConvertFrom-Json -Depth 50
            $descriptor.id = $spec.Id
            $descriptor.displayName = "Test module $($spec.Id)"
            $descriptor.class = if ($spec.ContainsKey('Class')) { $spec.Class } else { 'posture' }
            $descriptor.appliesTo = @(if ($spec.ContainsKey('AppliesTo')) { $spec.AppliesTo } else { 'environment' })
            $descriptor.weight = if ($spec.ContainsKey('Weight')) { $spec.Weight } else { 1 }
            $enabled = if ($spec.ContainsKey('Enabled')) { $spec.Enabled } else { $true }
            $mode = if ($spec.ContainsKey('Mode')) { $spec.Mode } else { 'advisory' }
            $required = if ($spec.ContainsKey('Required')) { $spec.Required } else { $false }
            foreach ($cellType in @($descriptor.defaults.byCellType.PSObject.Properties.Name)) {
                $descriptor.defaults.byCellType.$cellType = [pscustomobject]@{ enabled = $enabled; mode = $mode; required = $required }
            }
            $defaults = [ordered]@{ behavior = 'result'; engineId = $spec.Id; logPath = (Join-Path $script:LogDir "$Name.jsonl") }
            if ($spec.ContainsKey('Option')) { foreach ($optionName in $spec.Option.Keys) { $defaults[$optionName] = $spec.Option[$optionName] } }
            $descriptor.options = [pscustomobject]@{ defaults = [pscustomobject]$defaults; schema = [pscustomobject]@{ type = 'object' } }
            if ($spec.ContainsKey('NoScript') -and $spec.NoScript) { $descriptor.PSObject.Properties.Remove('implementation') }
            else { $descriptor.implementation = [pscustomobject]@{ script = $(if ($spec.ContainsKey('Script')) { $spec.Script } else { 'Invoke-ScriptedEngine.ps1' }) } }
            [System.IO.File]::WriteAllText((Join-Path $folder "$($spec.Id).json"), (ConvertTo-ScanJson -InputObject $descriptor -Depth 50), $script:Utf8NoBom)
        }
        $folder
    }

    function New-ScanTestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [string]$CellType = 'recovery-twin-ephemeral',
            [string]$ArtifactsDir,
            [object[]]$RestoredRefs,
            [AllowNull()][object]$DeadlineUtc = $null
        )
        if (-not $PSBoundParameters.ContainsKey('RestoredRefs')) {
            $RestoredRefs = @([pscustomobject]@{ kind = 'blob-container'; shape = 'files'; resourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/c' })
        }
        $context = [pscustomobject]@{
            RunId               = 'run-test'
            SubscriptionId      = '00000000-0000-0000-0000-000000000000'
            Region              = 'westus3'
            SourceCellRg        = 'rg-source'
            TwinRg              = 'rg-twin'
            CellType            = $CellType
            WorkspaceResourceId = ''
            DrillWindow         = [pscustomobject]@{ Start = $null; End = $null }
            RestoredRefs        = @($RestoredRefs)
            WorkloadShapes      = @('files')
            ArtifactsDir        = $ArtifactsDir
        }
        if ($null -ne $DeadlineUtc) { Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue $DeadlineUtc }
        $context
    }

    function Read-EngineLog {
        param([Parameter(Mandatory)][string]$Name)
        $path = Join-Path $script:LogDir "$Name.jsonl"
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
        @(Get-Content -LiteralPath $path | Where-Object { $_.Trim().Length -gt 0 } | ForEach-Object { $_ | ConvertFrom-Json })
    }

    # Builds a catalog from the specs, resolves it (with the profile text when given) and runs the orchestrator.
    function Invoke-TestScan {
        param(
            [Parameter(Mandatory)][string]$Name,
            [Parameter(Mandatory)][hashtable[]]$Module,
            [string]$ProfileJson,
            [AllowNull()][object]$DeadlineUtc = $null,
            [object[]]$RestoredRefs,
            [switch]$NoArtifacts
        )
        $catalog = New-TestCatalog -Name $Name -Module $Module
        $resolveArguments = @{ CellType = 'recovery-twin-ephemeral'; CatalogPath = $catalog }
        if ($PSBoundParameters.ContainsKey('ProfileJson')) {
            $profileFile = Join-Path $TestDrive "profile-$Name.json"
            [System.IO.File]::WriteAllText($profileFile, $ProfileJson, $script:Utf8NoBom)
            $resolveArguments['ProfilePath'] = $profileFile
        }
        $resolution = Resolve-ScanProfile @resolveArguments
        $artifacts = Join-Path $TestDrive "artifacts-$Name"
        $contextArguments = @{ DeadlineUtc = $DeadlineUtc }
        if (-not $NoArtifacts) { $contextArguments['ArtifactsDir'] = $artifacts }
        if ($PSBoundParameters.ContainsKey('RestoredRefs')) { $contextArguments['RestoredRefs'] = $RestoredRefs }
        $context = New-ScanTestContext @contextArguments
        $run = Invoke-ScanEngines -Entry $resolution.entries -Context $context -EngineRoot $script:EngineDir
        [pscustomobject]@{ Run = $run; Resolution = $resolution; Context = $context; Artifacts = $artifacts; Log = @(Read-EngineLog -Name $Name) }
    }

    function Get-FileSnapshot {
        param([Parameter(Mandatory)][string]$Folder)
        @(Get-ChildItem -LiteralPath $Folder -Recurse -File -Force | ForEach-Object { $_.FullName } | Sort-Object)
    }
}

AfterAll {
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    $env:PATH = $script:SavedPath
    if ($null -eq $script:SavedAzureConfigDir) { Remove-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR' -Value $script:SavedAzureConfigDir }
    Remove-Module ScanOrchestrator, ScanProfile -Force -ErrorAction SilentlyContinue
}

Describe 'the module surface' {

    It 'exports exactly Invoke-ScanEngines, Get-ScanGateOutcome and ConvertTo-ScanEngineResultsPayload' {
        $exported = @((Get-Module ScanOrchestrator).ExportedFunctions.Keys | Sort-Object)
        ($exported -join ',') | Should -BeExactly 'ConvertTo-ScanEngineResultsPayload,Get-ScanGateOutcome,Invoke-ScanEngines'
    }

    It 'has comment-based help with a synopsis and an example on each exported function' {
        foreach ($name in @('Invoke-ScanEngines', 'Get-ScanGateOutcome', 'ConvertTo-ScanEngineResultsPayload')) {
            $help = Get-Help $name
            $help.Synopsis | Should -Not -BeNullOrEmpty
            @($help.Examples.Example) | Should -Not -HaveCount 0
        }
    }

    It 'takes the entries of Resolve-ScanProfile and a context, and has no switch that skips a check' {
        $parameters = @((Get-Command Invoke-ScanEngines).Parameters.Keys)
        $parameters | Should -Contain 'Entry'
        $parameters | Should -Contain 'Context'
        $parameters | Should -Contain 'EngineRoot'
    }
}

Describe 'Get-ScanGateOutcome' {

    Context 'the truth table (gate or advisory, required or not, coverage state, worst severity)' {

        It '<Mode> required=<Required> <State> finding=<Severity> gives <Outcome>' -ForEach $script:GateCases {
            $result = New-GateResult -Id 'm-x' -Mode $Mode -Required $Required -State $State -Severity $Severity
            $gate = Get-ScanGateOutcome -Result @($result)
            $gate.outcome | Should -BeExactly $Outcome
            (@($gate.reasons) -join '|') | Should -BeExactly ($Reasons -join '|')
        }

        It 'covers all 120 combinations' -ForEach @(@{ Count = @($script:GateCases).Count }) {
            $Count | Should -Be 120
        }
    }

    Context 'named rows of the rule' {

        It 'a required gate module that is partial fails, whatever its weight (the weight is not an input)' {
            $gate = Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $true -State partial)
            $gate.outcome | Should -BeExactly 'failed'
            @($gate.reasons) | Should -Be @('required-incomplete:m-x')
        }

        It 'a required gate module that is unavailable or skipped fails' {
            foreach ($state in @('unavailable', 'skipped')) {
                $gate = Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $true -State $state)
                $gate.outcome | Should -BeExactly 'failed'
                @($gate.reasons) | Should -Be @('required-incomplete:m-x')
            }
        }

        It 'a required gate module that is complete passes with no reason' {
            $gate = Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $true -State complete)
            $gate.outcome | Should -BeExactly 'passed'
            @($gate.reasons) | Should -HaveCount 0
        }

        It 'a required module that is not-applicable never blocks and leaves no reason' {
            $gate = Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $true -State not-applicable)
            $gate.outcome | Should -BeExactly 'passed'
            @($gate.reasons) | Should -HaveCount 0
        }

        It 'an advisory module never blocks in any state, even required and critical' {
            foreach ($state in @('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')) {
                $gate = Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode advisory -Required $true -State $state -Severity critical)
                $gate.outcome | Should -BeExactly 'passed'
                @($gate.reasons) | Should -HaveCount 0
            }
        }

        It 'a gate module that is not required does not block on its state' {
            foreach ($state in @('partial', 'skipped', 'unavailable')) {
                (Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $false -State $state)).outcome | Should -BeExactly 'passed'
            }
        }

        It 'a high or critical finding in gate mode blocks, a medium one does not' {
            (Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $false -State complete -Severity high)).outcome | Should -BeExactly 'failed'
            (Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $false -State complete -Severity critical)).outcome | Should -BeExactly 'failed'
            (Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $false -State complete -Severity medium)).outcome | Should -BeExactly 'passed'
        }

        It 'an empty list passes with no reason, and so does $null' {
            foreach ($value in @(@(), $null)) {
                $gate = Get-ScanGateOutcome -Result $value
                $gate.outcome | Should -BeExactly 'passed'
                @($gate.reasons) | Should -HaveCount 0
            }
        }

        It 'lists gate-finding before required-incomplete for a module that fails both ways' {
            $gate = Get-ScanGateOutcome -Result @(New-GateResult -Id 'm-x' -Mode gate -Required $true -State partial -Severity high)
            @($gate.reasons) | Should -Be @('gate-finding:m-x', 'required-incomplete:m-x')
        }

        It 'lists the reasons in ordinal id order whatever the order of the results' {
            $results = @(
                New-GateResult -Id 'c-last' -Mode gate -Required $true -State unavailable
                New-GateResult -Id 'a1' -Mode gate -Required $false -State complete -Severity high
                New-GateResult -Id 'a-b' -Mode gate -Required $true -State partial
                New-GateResult -Id 'ab' -Mode gate -Required $true -State skipped -Severity critical
            )
            $gate = Get-ScanGateOutcome -Result $results
            # Ordinal order: "-" (45) before "1" (49) before "b" (98), so a-b, a1, ab, c-last.
            @($gate.reasons) | Should -Be @('required-incomplete:a-b', 'gate-finding:a1', 'gate-finding:ab', 'required-incomplete:ab', 'required-incomplete:c-last')
            $reversed = Get-ScanGateOutcome -Result @($results[3], $results[2], $results[1], $results[0])
            @($reversed.reasons) | Should -Be @($gate.reasons)
        }

        It 'is not changed by the order of the results when nothing fails' {
            $results = @((New-GateResult -Id 'b' -Mode advisory -Required $false -State complete), (New-GateResult -Id 'a' -Mode gate -Required $true -State complete))
            (Get-ScanGateOutcome -Result $results).outcome | Should -BeExactly 'passed'
        }
    }

    Context 'input it does not trust (ScanGateInputInvalid)' {

        It 'throws for <Title>' -ForEach $script:MalformedResultCases {
            $failure = Get-Failure { Get-ScanGateOutcome -Result @($Result) }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanGateInputInvalid'
        }

        It 'does not name the offending value in the message' {
            $word = $script:CanaryWord
            $result = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-x' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'done' }; findings = @([pscustomobject]@{ id = 'f'; severity = "$word-SEVERITY" }) }
            $failure = Get-Failure { Get-ScanGateOutcome -Result @($result) }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanGateInputInvalid'
            $failure.Exception.Message | Should -Not -Match $word
        }

        It 'does not pass a list because its first result is sound (the bad one is found anywhere)' {
            $good = New-GateResult -Id 'm-a' -Mode gate -Required $true -State complete
            $bad = [pscustomobject]@{ engine = [pscustomobject]@{ id = 'm-b' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'done' }; findings = @() }
            (Get-Failure { Get-ScanGateOutcome -Result @($good, $bad) }).FullyQualifiedErrorId | Should -BeExactly 'ScanGateInputInvalid'
            (Get-Failure { Get-ScanGateOutcome -Result @($bad, $good) }).FullyQualifiedErrorId | Should -BeExactly 'ScanGateInputInvalid'
        }
    }

    It 'takes no weight: the weight of a module only decides its place in the score' {
        $parameters = @((Get-Command Get-ScanGateOutcome).Parameters.Keys | Where-Object { $_ -notin [System.Management.Automation.PSCmdlet]::CommonParameters -and $_ -notin [System.Management.Automation.PSCmdlet]::OptionalCommonParameters })
        ($parameters -join ',') | Should -BeExactly 'Result'
    }
}

Describe 'Invoke-ScanEngines with the mock scan modules' {

    It 'runs all six mock modules, returns their results in ordinal id order and lets the throwing and the slow module fail alone' {
        $artifacts = Join-Path $TestDrive 'mock-all-artifacts'
        $resolution = Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $script:MockCatalogAll
        # A module that ignored the context deadline would wait for its own 15 minutes; one minute bounds such a failure.
        foreach ($entry in $resolution.entries) { if ($entry.id -ceq 'mock-slow') { $entry.options['timeoutMinutes'] = 1 } }
        $context = New-ScanTestContext -ArtifactsDir $artifacts -DeadlineUtc ([datetime]::UtcNow.AddSeconds(2))
        $run = Invoke-ScanEngines -Entry $resolution.entries -Context $context -EngineRoot $script:MockEngineDir

        (@($run.results | ForEach-Object { $_.engine.id }) -join ',') | Should -BeExactly 'mock-complete,mock-high-finding,mock-partial,mock-slow,mock-throws,mock-unavailable'
        foreach ($result in $run.results) { Test-ResultSchema -Result $result | Should -BeTrue -Because "$($result.engine.id) must be a scan result" }
        (Get-Result -Run $run -Id 'mock-complete').coverage.state | Should -BeExactly 'complete'
        (Get-Result -Run $run -Id 'mock-high-finding').coverage.state | Should -BeExactly 'complete'
        @((Get-Result -Run $run -Id 'mock-high-finding').findings) | Should -HaveCount 1
        (Get-Result -Run $run -Id 'mock-partial').coverage.state | Should -BeExactly 'partial'
        $slow = Get-Result -Run $run -Id 'mock-slow'
        $slow.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $slow) | Should -BeExactly 'timeout'
        $throws = Get-Result -Run $run -Id 'mock-throws'
        $throws.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $throws) | Should -BeExactly 'engine-error'
        # mock-unavailable runs after mock-throws and still answers: a throwing module does not stop its neighbour.
        $unavailable = Get-Result -Run $run -Id 'mock-unavailable'
        $unavailable.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $unavailable) | Should -BeExactly 'defender-plan'
        @($run.diagnostics | ForEach-Object { $_.id }) | Should -Be @('mock-slow', 'mock-throws')
        $run.diagnostics[0].reason | Should -BeExactly 'timeout'
        $run.diagnostics[1].reason | Should -BeExactly 'engine-error'
        $run.diagnostics[1].message | Should -Match 'mock engine failure'
    }

    It 'turns the slow mock into unavailable(timeout) once the context deadline one second away has passed' {
        $resolution = Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $script:MockCatalogAll
        $slowOnly = @($resolution.entries | Where-Object { $_.id -ceq 'mock-slow' })
        $slowOnly[0].options['timeoutMinutes'] = 1
        $context = New-ScanTestContext -ArtifactsDir (Join-Path $TestDrive 'mock-slow-artifacts') -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1))
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-ScanEngines -Entry $slowOnly -Context $context -EngineRoot $script:MockEngineDir
        $watch.Stop()
        $result = Get-Result -Run $run -Id 'mock-slow'
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'timeout'
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 0.5 -Because 'the mock waits for the deadline'
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
    }

    It 'stamps mode and required of the profile on the result, not the ones the module reports' {
        $json = '{"mock-high-finding":{"enabled":true,"mode":"gate","required":true},"mock-complete":{"enabled":true,"mode":"advisory","required":false}}'
        $profileFile = Join-Path $TestDrive 'profile-stamp.json'
        [System.IO.File]::WriteAllText($profileFile, $json, $script:Utf8NoBom)
        $resolution = Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $script:MockCatalogAll -ProfilePath $profileFile
        $entries = @($resolution.entries | Where-Object { $_.id -cin @('mock-complete', 'mock-high-finding') })
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:MockEngineDir
        $high = Get-Result -Run $run -Id 'mock-high-finding'
        $high.mode | Should -BeExactly 'gate'
        $high.required | Should -BeTrue
        $complete = Get-Result -Run $run -Id 'mock-complete'
        $complete.mode | Should -BeExactly 'advisory'
        $complete.required | Should -BeFalse
        $run.gate.outcome | Should -BeExactly 'failed'
        @($run.gate.reasons) | Should -Be @('gate-finding:mock-high-finding')
    }

    It 'lets the default advisory profile pass whatever the mock modules report' {
        $resolution = Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $script:MockCatalogAll
        foreach ($entry in $resolution.entries) { if ($entry.id -ceq 'mock-slow') { $entry.options['timeoutMinutes'] = 1 } }
        $run = Invoke-ScanEngines -Entry $resolution.entries -Context (New-ScanTestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1))) -EngineRoot $script:MockEngineDir
        $run.gate.outcome | Should -BeExactly 'passed'
    }
}

Describe 'Invoke-ScanEngines: order, isolation and the ai-triage rule' {

    It 'runs ai-triage last and gives only it the earlier results; every other module gets an empty list' {
        $modules = @(
            @{ Id = 'a-triage'; Class = 'ai-triage'; Weight = 0 }
            @{ Id = 'b-first' }
            @{ Id = 'c-second' }
            @{ Id = 'd-off'; Enabled = $true }
            @{ Id = 'e-nope'; Enabled = $false }
        )
        $json = '{"d-off":{"enabled":false}}'
        $scan = Invoke-TestScan -Name 'order-triage' -Module $modules -ProfileJson $json
        $starts = @($scan.Log | Where-Object { $_.kind -ceq 'run-start' })
        (@($starts | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'b-first,c-second,a-triage'
        foreach ($entry in $starts | Where-Object { $_.id -cne 'a-triage' }) { @($entry.prior) | Should -HaveCount 0 }
        (@($starts | Where-Object { $_.id -ceq 'a-triage' }).prior -join ',') | Should -BeExactly 'b-first,c-second' -Because 'the synthesized skipped result of d-off is not a result that ran'

        (@($scan.Run.results | ForEach-Object { $_.engine.id }) -join ',') | Should -BeExactly 'a-triage,b-first,c-second,d-off' -Because 'results sit at their own ids, ordinal'
        (Get-Result -Run $scan.Run -Id 'a-triage').coverage.state | Should -BeExactly 'complete'
        $scan.Run.coverage.recommended | Should -Be @('a-triage', 'b-first', 'c-second', 'd-off')
    }

    It 'keeps the ordinal id order of results, coverage lists and gate reasons whatever the entry order and the run order' {
        $modules = @(
            @{ Id = 'aa-triage'; Class = 'ai-triage'; Weight = 0; Option = @{ state = 'partial' } }
            @{ Id = 'm-2'; Weight = 1; Option = @{ state = 'unavailable' }; Mode = 'gate'; Required = $true }
            @{ Id = 'm-10'; Weight = 0; Option = @{ state = 'skipped' }; Mode = 'gate'; Required = $true }
            @{ Id = 'z-last'; Weight = 2; Option = @{ state = 'complete'; severity = 'high' }; Mode = 'gate'; Required = $false }
        )
        # The lowest id is an ai-triage module, so it runs last, and the entry makes it a required gate module, so its reason is listed too.
        # A profile can no longer say that (the resolver refuses mode gate and required:true for an advisory-only class), but the
        # orchestrator is judged on the entries it is given, so the entry is changed by hand after the profile is resolved.
        $catalog = New-TestCatalog -Name 'order-lists' -Module $modules
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $triage = @($entries | Where-Object { $_.id -ceq 'aa-triage' })
        $triage | Should -HaveCount 1
        $triage[0].mode = 'gate'
        $triage[0].required = $true
        [array]::Reverse($entries)
        $context = New-ScanTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts-order-lists')
        $run = Invoke-ScanEngines -Entry $entries -Context $context -EngineRoot $script:EngineDir

        $expected = Sort-Ordinal -Value @('aa-triage', 'm-2', 'm-10', 'z-last')
        (@($run.results | ForEach-Object { $_.engine.id }) -join ',') | Should -BeExactly ($expected -join ',')
        @($run.coverage.recommended) | Should -Be $expected
        @($run.coverage.incomplete) | Should -Be @('m-2') -Because 'aa-triage and m-10 have weight 0 and z-last is complete'
        @($run.coverage.requiredIncomplete) | Should -Be @('aa-triage', 'm-10', 'm-2')
        @($run.gate.reasons) | Should -Be @('required-incomplete:aa-triage', 'required-incomplete:m-10', 'required-incomplete:m-2', 'gate-finding:z-last')
        $viaFunction = Get-ScanGateOutcome -Result $run.results
        @($viaFunction.reasons) | Should -Be @($run.gate.reasons)
        @($run.coverage.requiredIncomplete | Where-Object { $_ -ceq 'm-10' }) | Should -HaveCount 1 -Because 'requiredIncomplete can name a module outside D'
    }

    It 'a throwing module does not stop the module before it or the module after it' {
        $modules = @(
            @{ Id = 'm-1'; Option = @{ state = 'complete' } }
            @{ Id = 'm-2'; Option = @{ behavior = 'throws' } }
            @{ Id = 'm-3'; Option = @{ state = 'partial' } }
        )
        $scan = Invoke-TestScan -Name 'isolation' -Module $modules
        (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'complete'
        $thrown = Get-Result -Run $scan.Run -Id 'm-2'
        $thrown.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $thrown) | Should -BeExactly 'engine-error'
        (Get-Result -Run $scan.Run -Id 'm-3').coverage.state | Should -BeExactly 'partial'
        @($scan.Log | Where-Object { $_.kind -ceq 'run-start' } | ForEach-Object { $_.id }) | Should -Be @('m-1', 'm-2', 'm-3')
    }

    It 'runs the modules one after the other in this process' {
        $modules = @(
            @{ Id = 'm-1'; Option = @{ sleepMs = 120 } }
            @{ Id = 'm-2'; Option = @{ sleepMs = 120 } }
            @{ Id = 'm-3'; Option = @{ sleepMs = 120 } }
        )
        $scan = Invoke-TestScan -Name 'sequential' -Module $modules
        $starts = @($scan.Log | Where-Object { $_.kind -ceq 'run-start' } | Sort-Object { [long]$_.ticks })
        $ends = @($scan.Log | Where-Object { $_.kind -ceq 'run-end' } | Sort-Object { [long]$_.ticks })
        $starts | Should -HaveCount 3
        $ends | Should -HaveCount 3
        foreach ($entry in $scan.Log) { $entry.pid | Should -Be $PID -Because 'a module runs in this process' }
        for ($index = 0; $index -lt 2; $index++) {
            [long]$ends[$index].ticks | Should -BeLessOrEqual ([long]$starts[$index + 1].ticks) -Because 'a module ends before the next one starts'
        }
    }

    It 'calls the preflight of a module before its run, on the same engine' {
        $scan = Invoke-TestScan -Name 'preflight-order' -Module @(@{ Id = 'm-1' })
        (@($scan.Log | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'preflight,run-start,run-end'
    }

    It 'passes the options of the entry to the module as a hashtable, and the context it was given' {
        $scan = Invoke-TestScan -Name 'options-context' -Module @(@{ Id = 'm-1'; Option = @{ extra = 'value' } })
        $start = @($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0]
        (@($start.optionNames) -join ',') | Should -BeExactly 'behavior,engineId,extra,logPath'
        $start.cellType | Should -BeExactly 'recovery-twin-ephemeral'
        $start.refs | Should -Be 1
    }

    It 'keeps a result that the module returns inside a one-item array' {
        $scan = Invoke-TestScan -Name 'one-in-array' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'one-in-array' } })
        (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'complete'
    }

    It 'keeps the result of a module that returns datetime values for its timestamps, as UTC ISO text' {
        $scan = Invoke-TestScan -Name 'datetime-values' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'datetime-values' } })
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.startedAt | Should -BeOfType [string]
        $result.startedAt | Should -BeExactly '2026-10-26T10:00:00.000Z'
        $result.completedAt | Should -BeExactly '2026-10-26T10:00:02.500Z'
        Test-ResultSchema -Result $result | Should -BeTrue
        @($scan.Run.diagnostics) | Should -HaveCount 0
    }

    It 'keeps the result of a module that returns a dictionary, and stamps the mode and required of the profile on it' {
        $scan = Invoke-TestScan -Name 'hashtable-result' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'hashtable-result' } })
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $written = Get-Content -LiteralPath (Join-Path $scan.Artifacts 'scan-engines' 'm-1.json') -Raw | ConvertFrom-Json
        $written.mode | Should -BeExactly 'advisory'
        $written.required | Should -BeFalse
        $written.coverage.state | Should -BeExactly 'complete'
        Test-ResultSchema -Result $result | Should -BeTrue
    }
}

Describe 'Invoke-ScanEngines: what the orchestrator replaces (fail closed)' {

    It 'a module that behaves as <Behavior> becomes unavailable(<Reason>) with a diagnostic naming the problem, and its neighbours still run' -ForEach $script:ReplacedCases {
        $modules = @(
            @{ Id = 'm-1' }
            @{ Id = 'm-2'; Option = @{ behavior = $Behavior } }
            @{ Id = 'm-3' }
        )
        $scan = Invoke-TestScan -Name "replaced-$Behavior" -Module $modules
        $result = Get-Result -Run $scan.Run -Id 'm-2'
        Test-ResultSchema -Result $result | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly $Reason
        $diagnostic = @($scan.Run.diagnostics | Where-Object { $_.id -ceq 'm-2' })
        $diagnostic | Should -HaveCount 1
        $diagnostic[0].reason | Should -BeExactly $Reason
        $diagnostic[0].message | Should -Match ([regex]::Escape($Fragment))
        if ($Detail.Length -gt 0) { $diagnostic[0].message | Should -Match ([regex]::Escape($Detail)) -Because 'the redacted text of the exception is kept' }
        (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'complete'
        (Get-Result -Run $scan.Run -Id 'm-3').coverage.state | Should -BeExactly 'complete'
    }

    It 'an ai-triage module that reports a finding above info is replaced by unavailable(engine-error)' {
        $modules = @(@{ Id = 'm-triage'; Class = 'ai-triage'; Weight = 0; Option = @{ severity = 'high' } })
        $scan = Invoke-TestScan -Name 'triage-high' -Module $modules
        $result = Get-Result -Run $scan.Run -Id 'm-triage'
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'engine-error'
        $scan.Run.diagnostics[0].message | Should -Match 'never reports a finding above info'
    }

    It 'an ai-triage module may report an advisory info finding, and keeps it' {
        $modules = @(@{ Id = 'm-triage'; Class = 'ai-triage'; Weight = 0; Option = @{ behavior = 'triage-summary' } })
        $scan = Invoke-TestScan -Name 'triage-summary' -Module $modules
        $result = Get-Result -Run $scan.Run -Id 'm-triage'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.findings[0].category | Should -BeExactly 'advisory'
    }

    It 'a module that is not ai-triage may not report the category advisory, even at info' {
        $scan = Invoke-TestScan -Name 'advisory-from-posture' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'advisory-category' } })
        (Get-ReasonOf -Result (Get-Result -Run $scan.Run -Id 'm-1')) | Should -BeExactly 'engine-error'
    }

    It 'a failed preflight becomes unavailable with the prerequisite id as its reason and the module does not run' {
        $modules = @(@{ Id = 'm-1'; Option = @{ behavior = 'preflight-fail'; failId = 'defender-plan' } }, @{ Id = 'm-2' })
        $scan = Invoke-TestScan -Name 'preflight-fail' -Module $modules
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'defender-plan'
        Test-ResultSchema -Result $result | Should -BeTrue
        @($scan.Log | Where-Object { $_.id -ceq 'm-1' -and $_.kind -ceq 'run-start' }) | Should -HaveCount 0 -Because 'the module body never ran'
        @($scan.Run.diagnostics | Where-Object { $_.id -ceq 'm-1' }) | Should -HaveCount 0 -Because 'a failed prerequisite is expected, not an error'
        (Get-Result -Run $scan.Run -Id 'm-2').coverage.state | Should -BeExactly 'complete'
    }

    It 'a required gate module with a failed preflight blocks the gate' {
        $json = '{"m-1":{"enabled":true,"mode":"gate","required":true}}'
        $scan = Invoke-TestScan -Name 'preflight-gate' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'preflight-fail' } }) -ProfileJson $json
        $scan.Run.gate.outcome | Should -BeExactly 'failed'
        @($scan.Run.gate.reasons) | Should -Be @('required-incomplete:m-1')
    }

    It 'a module that runs out of time inside its preflight is unavailable(timeout)' {
        $scan = Invoke-TestScan -Name 'preflight-slow' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'preflight-slow' } }) -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1))
        (Get-ReasonOf -Result (Get-Result -Run $scan.Run -Id 'm-1')) | Should -BeExactly 'timeout'
    }

    It 'a module that catches ScanDeadlineExceeded and returns partial keeps its result (not unavailable(timeout))' {
        $scan = Invoke-TestScan -Name 'catch-deadline' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'catch-deadline' } }) -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1))
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'partial'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'timeout'
        @($scan.Run.diagnostics) | Should -HaveCount 0
    }

    It 'an uncaught ScanDeadlineExceeded becomes unavailable(timeout), with a diagnostic' {
        $scan = Invoke-TestScan -Name 'uncaught-deadline' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'slow-az' } }) -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1))
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'timeout'
        $scan.Run.diagnostics[0].reason | Should -BeExactly 'timeout'
    }

    It 'an enabled module whose descriptor names no implementation is unavailable(not-implemented), never complete' {
        $scan = Invoke-TestScan -Name 'no-script' -Module @(@{ Id = 'm-1'; NoScript = $true })
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'not-implemented'
    }

    It 'an enabled module whose script file is missing is unavailable(not-implemented)' {
        $scan = Invoke-TestScan -Name 'missing-script' -Module @(@{ Id = 'm-1'; Script = 'Invoke-DoesNotExist.ps1' })
        (Get-ReasonOf -Result (Get-Result -Run $scan.Run -Id 'm-1')) | Should -BeExactly 'not-implemented'
    }

    It 'every module is not-implemented when the engine root does not exist' {
        $catalog = New-TestCatalog -Name 'no-root' -Module @(@{ Id = 'm-1' }, @{ Id = 'm-2' })
        $entries = (Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot (Join-Path $TestDrive 'there-is-no-such-folder')
        foreach ($result in $run.results) { (Get-ReasonOf -Result $result) | Should -BeExactly 'not-implemented' }
    }

    It 'refuses a descriptor script that is not a plain file name' -ForEach @(
        @{ Script = '..\Invoke-ScriptedEngine.ps1' }
        @{ Script = '../Invoke-ScriptedEngine.ps1' }
        @{ Script = 'sub\Invoke-ScriptedEngine.ps1' }
        @{ Script = 'Invoke-ScriptedEngine.psm1' }
        @{ Script = 'Invoke-ScriptedEngine.ps1 ' }
        @{ Script = 'C:\Windows\System32\x.ps1' }
    ) {
        $catalog = New-TestCatalog -Name 'plain-name' -Module @(@{ Id = 'm-1' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $entries[0].descriptor.implementation.script = $Script
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:EngineDir
        $result = Get-Result -Run $run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'engine-error'
        $run.diagnostics[0].message | Should -Match 'plain file name'
    }

    It 'a module that reads restored data is unavailable(no-restored-refs) when the restore returned none, and does not run' {
        $modules = @(
            @{ Id = 'm-data'; AppliesTo = @('files') }
            @{ Id = 'm-both'; AppliesTo = @('files', 'environment') }
            @{ Id = 'm-env'; AppliesTo = @('environment') }
        )
        $scan = Invoke-TestScan -Name 'no-refs' -Module $modules -RestoredRefs @()
        $data = Get-Result -Run $scan.Run -Id 'm-data'
        $data.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $data) | Should -BeExactly 'no-restored-refs'
        @($scan.Log | Where-Object { $_.id -ceq 'm-data' -and $_.kind -ceq 'run-start' }) | Should -HaveCount 0
        (Get-Result -Run $scan.Run -Id 'm-both').coverage.state | Should -BeExactly 'complete' -Because 'a module that also reads the environment can run without restored data'
        (Get-Result -Run $scan.Run -Id 'm-env').coverage.state | Should -BeExactly 'complete'
    }

    It 'a module that reads restored data runs when the restore returned references' {
        $scan = Invoke-TestScan -Name 'with-refs' -Module @(@{ Id = 'm-data'; AppliesTo = @('files') })
        (Get-Result -Run $scan.Run -Id 'm-data').coverage.state | Should -BeExactly 'complete'
    }

    It 'a context with no RestoredRefs member counts as no references' {
        $catalog = New-TestCatalog -Name 'no-member' -Module @(@{ Id = 'm-data'; AppliesTo = @('files') })
        $entries = (Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries
        $context = [pscustomobject]@{ CellType = 'recovery-twin-ephemeral'; ArtifactsDir = (Join-Path $TestDrive 'artifacts-no-member') }
        $run = Invoke-ScanEngines -Entry $entries -Context $context -EngineRoot $script:EngineDir
        (Get-ReasonOf -Result (Get-Result -Run $run -Id 'm-data')) | Should -BeExactly 'no-restored-refs'
    }

    It 'a gate module that is required and not implemented blocks the gate (fail closed)' {
        $json = '{"m-1":{"enabled":true,"mode":"gate","required":true}}'
        $scan = Invoke-TestScan -Name 'gate-not-implemented' -Module @(@{ Id = 'm-1'; NoScript = $true }) -ProfileJson $json
        $scan.Run.gate.outcome | Should -BeExactly 'failed'
        @($scan.Run.gate.reasons) | Should -Be @('required-incomplete:m-1')
    }
}

Describe 'Invoke-ScanEngines: a number of a result that no [long] holds, in every member and every number type' {

    Context 'the member <Title>' -ForEach $script:NumberSweep {

        BeforeAll {
            # One scan for the member, with one module for each kind and two plain neighbours: a module that cost another its result, or the run
            # its table, would fail every row of the member.
            $modules = @(@{ Id = 'm-a' }, @{ Id = 'm-z' })
            foreach ($row in $Rows) { $modules += @{ Id = $row.Id; Option = @{ behavior = 'hostile-number'; member = $Member; hostile = $row.Kind; state = $State } } }
            $script:SweepScan = Invoke-TestScan -Name "sweep-$Member" -Module $modules
        }

        It 'runs every module, gives one result for each in ordinal id order, and lets the two plain neighbours finish complete' {
            $ids = @($script:SweepScan.Run.results | ForEach-Object { $_.engine.id })
            $ids | Should -HaveCount ($Rows.Count + 2)
            ($ids -join ',') | Should -BeExactly ((Sort-Ordinal -Value $ids) -join ',')
            (Get-Result -Run $script:SweepScan.Run -Id 'm-a').coverage.state | Should -BeExactly 'complete'
            (Get-Result -Run $script:SweepScan.Run -Id 'm-z').coverage.state | Should -BeExactly 'complete'
            $script:SweepScan.Run.gate.outcome | Should -BeExactly 'passed'
        }

        It 'lists as incomplete exactly the modules that are not complete' {
            $expected = @($Rows | Where-Object { -not $_.Accepted -or $State -ceq 'partial' } | ForEach-Object { $_.Id })
            (@($script:SweepScan.Run.coverage.incomplete) -join ',') | Should -BeExactly ((Sort-Ordinal -Value $expected) -join ',')
        }

        It '<Title> is <Verdict>' -ForEach $Rows {
            $result = Get-Result -Run $script:SweepScan.Run -Id $Id
            Test-ResultSchema -Result $result | Should -BeTrue
            $diagnostic = @($script:SweepScan.Run.diagnostics | Where-Object { $_.id -ceq $Id })
            if ($Accepted) {
                $result.coverage.state | Should -BeExactly $State
                $value = Get-NumberAt -Result $result -Member $Member
                $value.GetType().FullName | Should -BeExactly $TypeName
                [string]$value | Should -BeExactly $Text
                $diagnostic | Should -HaveCount 0
            }
            else {
                $result.coverage.state | Should -BeExactly 'unavailable'
                (Get-ReasonOf -Result $result) | Should -BeExactly 'engine-error'
                $diagnostic | Should -HaveCount 1
                $diagnostic[0].reason | Should -BeExactly 'engine-error'
            }
        }

        It 'gives the table of the run (ConvertTo-ScanEngineResultsPayload) one module for each result' {
            $stage4 = [pscustomobject]@{ schemaVersion = '2.0'; profile = [pscustomobject]@{ cellType = 'recovery-twin-ephemeral' }; engines = @($script:SweepScan.Run.results) }
            $payload = ConvertTo-ScanEngineResultsPayload -Stage4Result $stage4 -CellType 'recovery-twin-ephemeral'
            @($payload.modules) | Should -HaveCount ($Rows.Count + 2)
            (@($payload.modules | ForEach-Object { $_.id }) -join ',') | Should -BeExactly ((Sort-Ordinal -Value @($payload.modules | ForEach-Object { $_.id })) -join ',')
        }
    }
}

Describe 'Invoke-ScanEngines: a weight that no [long] holds' {

    It 'runs a module of weight <Label> and counts it as incomplete when it is partial, whatever the number type' -ForEach @(
        @{ Label = '[uint64]::MaxValue'; Weight = [uint64]::MaxValue }
        @{ Label = '[bigint] 2 to the power 70'; Weight = [System.Numerics.BigInteger]::Pow(2, 70) }
        @{ Label = '[double] 1e28'; Weight = [double]1e28 }
        @{ Label = '[decimal]::MaxValue'; Weight = [decimal]::MaxValue }
        @{ Label = '[double] 7.9e28, the largest the catalog accepts'; Weight = [double]7.9e28 }
        @{ Label = '[byte] 255'; Weight = [byte]255 }
    ) {
        $modules = @(
            @{ Id = 'm-1'; Weight = $Weight; Option = @{ state = 'partial' } }
            @{ Id = 'm-2'; Weight = 1 }
            @{ Id = 'm-3'; Weight = $Weight }
        )
        $scan = Invoke-TestScan -Name 'weight-sweep' -Module $modules
        (@($scan.Run.results | ForEach-Object { $_.engine.id }) -join ',') | Should -BeExactly 'm-1,m-2,m-3'
        (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'partial'
        (Get-Result -Run $scan.Run -Id 'm-2').coverage.state | Should -BeExactly 'complete'
        (Get-Result -Run $scan.Run -Id 'm-3').coverage.state | Should -BeExactly 'complete'
        @($scan.Run.coverage.incomplete) | Should -Be @('m-1')
        $scan.Run.gate.outcome | Should -BeExactly 'passed'
    }

    # An entry that was built by hand can hold any weight (the resolver gives a number from 0 up, and no more than the largest decimal).
    # What is no finite number counts as 1, as a missing weight does; a number counts by its value, so only the module with a weight of
    # 0 or less is left out of the list of incomplete modules.
    It 'runs every module whatever the weight <Label> on the entry, and lists the partial module as incomplete: <Counted>' -ForEach @(
        @{ Label = '[uint64]::MaxValue'; Weight = [uint64]::MaxValue; Counted = 'counted' }
        @{ Label = 'a big integer above [long]::MaxValue'; Weight = [System.Numerics.BigInteger]::Pow(2, 70); Counted = 'counted' }
        @{ Label = 'a big integer that no double holds'; Weight = [System.Numerics.BigInteger]::Pow(10, 400); Counted = 'counted' }
        @{ Label = '[double]::MaxValue'; Weight = [double]::MaxValue; Counted = 'counted' }
        @{ Label = '[decimal]::MaxValue'; Weight = [decimal]::MaxValue; Counted = 'counted' }
        @{ Label = 'not a number'; Weight = [double]::NaN; Counted = 'counted' }
        @{ Label = 'positive infinity'; Weight = [double]::PositiveInfinity; Counted = 'counted' }
        @{ Label = 'text that looks like a number'; Weight = '7'; Counted = 'counted' }
        @{ Label = 'a boolean'; Weight = $true; Counted = 'counted' }
        @{ Label = 'a character'; Weight = [char]1; Counted = 'counted' }
        @{ Label = 'a date'; Weight = [datetime]::new(2026, 10, 26, 0, 0, 0, [System.DateTimeKind]::Utc); Counted = 'counted' }
        @{ Label = 'a time span'; Weight = [timespan]::FromMinutes(5); Counted = 'counted' }
        @{ Label = 'a guid'; Weight = [guid]::new('00000000-0000-0000-0000-000000000001'); Counted = 'counted' }
        @{ Label = 'zero'; Weight = 0; Counted = 'left out' }
        @{ Label = 'a negative number'; Weight = -1; Counted = 'left out' }
        @{ Label = 'negative infinity'; Weight = [double]::NegativeInfinity; Counted = 'counted' }
    ) {
        $catalog = New-TestCatalog -Name 'weight-by-hand' -Module @(@{ Id = 'm-1'; Option = @{ state = 'partial' } }, @{ Id = 'm-2' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $entries[0].descriptor.weight = $Weight
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:EngineDir
        (@($run.results | ForEach-Object { '{0}:{1}' -f $_.engine.id, $_.coverage.state }) -join ',') | Should -BeExactly 'm-1:partial,m-2:complete'
        $expected = if ($Counted -ceq 'counted') { 'm-1' } else { '' }
        (@($run.coverage.incomplete) -join ',') | Should -BeExactly $expected
    }
}

Describe 'Invoke-ScanEngines: the gate over weights (the truth table)' {

    BeforeAll {
        $script:WeightModules = @(
            @{ Id = 'req-w3-partial'; Weight = 3; Mode = 'gate'; Required = $true; Option = @{ state = 'partial' } }
            @{ Id = 'req-w0-unavailable'; Weight = 0; Mode = 'gate'; Required = $true; Option = @{ state = 'unavailable' } }
            @{ Id = 'req-w0-complete'; Weight = 0; Mode = 'gate'; Required = $true; Option = @{ state = 'complete' } }
            @{ Id = 'req-w2-notapplicable'; Weight = 2; Mode = 'gate'; Required = $true; Option = @{ state = 'not-applicable' } }
            @{ Id = 'adv-w1-unavailable'; Weight = 1; Mode = 'advisory'; Required = $false; Option = @{ state = 'unavailable' } }
            @{ Id = 'adv-w5-partial'; Weight = 5; Mode = 'advisory'; Required = $false; Option = @{ state = 'partial'; severity = 'critical' } }
        )
    }

    It 'fails with exactly the required-incomplete reasons, whatever the weight, and lists them in id order' {
        $scan = Invoke-TestScan -Name 'weights' -Module $script:WeightModules
        $scan.Run.gate.outcome | Should -BeExactly 'failed'
        @($scan.Run.gate.reasons) | Should -Be @('required-incomplete:req-w0-unavailable', 'required-incomplete:req-w3-partial')
        @($scan.Run.coverage.requiredIncomplete) | Should -Be @('req-w0-unavailable', 'req-w3-partial') -Because 'requiredIncomplete lists the reasons, so it can name a module outside D'
    }

    It 'keeps a weight-0 module and a not-applicable module out of coverage.incomplete, and an advisory module that is incomplete in it' {
        $scan = Invoke-TestScan -Name 'weights-incomplete' -Module $script:WeightModules
        @($scan.Run.coverage.incomplete) | Should -Be @('adv-w1-unavailable', 'adv-w5-partial', 'req-w3-partial')
        @($scan.Run.coverage.recommended) | Should -HaveCount 6
    }

    It 'passes when only the passing rows are present' {
        $passing = @($script:WeightModules | Where-Object { $_.Id -cin @('req-w0-complete', 'req-w2-notapplicable', 'adv-w1-unavailable', 'adv-w5-partial') })
        $scan = Invoke-TestScan -Name 'weights-pass' -Module $passing
        $scan.Run.gate.outcome | Should -BeExactly 'passed'
        @($scan.Run.gate.reasons) | Should -HaveCount 0
        @($scan.Run.coverage.requiredIncomplete) | Should -HaveCount 0
    }

    It 'blocks on a high finding of a gate module and not on the same finding in an advisory module' {
        $modules = @(
            @{ Id = 'g-high'; Mode = 'gate'; Option = @{ severity = 'high' } }
            @{ Id = 'a-critical'; Mode = 'advisory'; Option = @{ severity = 'critical' } }
        )
        $scan = Invoke-TestScan -Name 'findings' -Module $modules
        @($scan.Run.gate.reasons) | Should -Be @('gate-finding:g-high')
    }
}

Describe 'Invoke-ScanEngines: disabled and recommended modules' {

    It 'a recommended module that the profile switches off is a skipped result with the reason disabled and the mode and required of its entry' {
        $json = '{"m-1":{"enabled":false}}'
        $scan = Invoke-TestScan -Name 'disabled' -Module @(@{ Id = 'm-1'; Mode = 'gate'; Required = $true }, @{ Id = 'm-2' }) -ProfileJson $json
        $result = Get-Result -Run $scan.Run -Id 'm-1'
        $result.coverage.state | Should -BeExactly 'skipped'
        (Get-ReasonOf -Result $result) | Should -BeExactly 'disabled'
        $result.mode | Should -BeExactly 'gate'
        $result.required | Should -BeTrue
        Test-ResultSchema -Result $result | Should -BeTrue
        @($scan.Log | Where-Object { $_.id -ceq 'm-1' }) | Should -HaveCount 0 -Because 'a disabled module never runs, not even its preflight'
    }

    It 'a required gate module that the profile switches off blocks the gate, so a switch cannot hide it' {
        $json = '{"m-1":{"enabled":false}}'
        $scan = Invoke-TestScan -Name 'disabled-required' -Module @(@{ Id = 'm-1'; Mode = 'gate'; Required = $true }) -ProfileJson $json
        $scan.Run.gate.outcome | Should -BeExactly 'failed'
        @($scan.Run.gate.reasons) | Should -Be @('required-incomplete:m-1')
    }

    It 'a module that is off by default and stays off leaves no result and no file' {
        $scan = Invoke-TestScan -Name 'off-by-default' -Module @(@{ Id = 'm-1'; Enabled = $false }, @{ Id = 'm-2' })
        @($scan.Run.results | ForEach-Object { $_.engine.id }) | Should -Be @('m-2')
        @($scan.Run.coverage.recommended) | Should -Be @('m-2')
        Test-Path -LiteralPath (Join-Path $scan.Artifacts 'scan-engines' 'm-1.json') | Should -BeFalse
    }

    It 'a module that is off by default and that the profile switches on runs, and counts as incomplete when it is, though it is not recommended' {
        $json = '{"m-1":{"enabled":true}}'
        $scan = Invoke-TestScan -Name 'on-by-profile' -Module @(@{ Id = 'm-1'; Enabled = $false; Option = @{ state = 'partial' } }, @{ Id = 'm-2' }) -ProfileJson $json
        (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'partial'
        @($scan.Run.coverage.recommended) | Should -Be @('m-2')
        @($scan.Run.coverage.incomplete) | Should -Be @('m-1')
    }

    It 'an empty entry list gives no results, empty lists and a passed gate' {
        $run = Invoke-ScanEngines -Entry @() -Context (New-ScanTestContext) -EngineRoot $script:EngineDir
        @($run.results) | Should -HaveCount 0
        @($run.coverage.recommended) | Should -HaveCount 0
        @($run.coverage.incomplete) | Should -HaveCount 0
        @($run.coverage.requiredIncomplete) | Should -HaveCount 0
        @($run.diagnostics) | Should -HaveCount 0
        $run.gate.outcome | Should -BeExactly 'passed'
    }
}

Describe 'Invoke-ScanEngines: deadlines' {

    It 'gives each module the deadline of its start plus 15 minutes when nothing else is set' {
        $before = [datetime]::UtcNow
        $scan = Invoke-TestScan -Name 'deadline-default' -Module @(@{ Id = 'm-1' })
        $after = [datetime]::UtcNow
        $ticks = [long](@($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks)
        $ticks | Should -BeGreaterOrEqual ($before.AddMinutes(15).Ticks)
        $ticks | Should -BeLessOrEqual ($after.AddMinutes(15).Ticks)
    }

    It 'gives each module the deadline of its start plus options.timeoutMinutes' {
        $before = [datetime]::UtcNow
        $scan = Invoke-TestScan -Name 'deadline-option' -Module @(@{ Id = 'm-1'; Option = @{ timeoutMinutes = 2 } })
        $after = [datetime]::UtcNow
        $ticks = [long](@($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks)
        $ticks | Should -BeGreaterOrEqual ($before.AddMinutes(2).Ticks)
        $ticks | Should -BeLessOrEqual ($after.AddMinutes(2).Ticks)
    }

    It 'keeps the deadline of the context when it is earlier' {
        $deadline = [datetime]::UtcNow.AddSeconds(90)
        $scan = Invoke-TestScan -Name 'deadline-context' -Module @(@{ Id = 'm-1'; Option = @{ timeoutMinutes = 10 } }) -DeadlineUtc $deadline
        [long](@($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks) | Should -Be $deadline.Ticks
    }

    It 'keeps the deadline of the module when the context deadline is later' {
        $before = [datetime]::UtcNow
        $scan = Invoke-TestScan -Name 'deadline-later' -Module @(@{ Id = 'm-1'; Option = @{ timeoutMinutes = 1 } }) -DeadlineUtc ([datetime]::UtcNow.AddHours(2))
        $after = [datetime]::UtcNow
        $ticks = [long](@($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks)
        $ticks | Should -BeGreaterOrEqual ($before.AddMinutes(1).Ticks)
        $ticks | Should -BeLessOrEqual ($after.AddMinutes(1).Ticks)
    }

    It 'reads a context deadline given as a local time as the same instant' {
        $deadline = [datetime]::UtcNow.AddSeconds(90)
        $scan = Invoke-TestScan -Name 'deadline-local' -Module @(@{ Id = 'm-1' }) -DeadlineUtc $deadline.ToLocalTime()
        [long](@($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks) | Should -Be $deadline.Ticks
    }

    It 'gives the preflight the same deadline as the run' {
        $deadline = [datetime]::UtcNow.AddSeconds(90)
        $scan = Invoke-TestScan -Name 'deadline-preflight' -Module @(@{ Id = 'm-1' }) -DeadlineUtc $deadline
        [long](@($scan.Log | Where-Object { $_.kind -ceq 'preflight' })[0].deadlineTicks) | Should -Be $deadline.Ticks
    }

    It 'does not change the context it was given' {
        $deadline = [datetime]::UtcNow.AddSeconds(90)
        $catalog = New-TestCatalog -Name 'deadline-immutable' -Module @(@{ Id = 'm-1' })
        $entries = (Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries
        $context = New-ScanTestContext -DeadlineUtc $deadline
        $null = Invoke-ScanEngines -Entry $entries -Context $context -EngineRoot $script:EngineDir
        $context.DeadlineUtc | Should -Be $deadline
        $context.PSObject.Properties.Name | Should -Not -Contain 'PriorResults'
    }

    It 'keeps the 15 minutes, and runs the module, when options.timeoutMinutes is <Label>' -ForEach $script:UnusableTimeoutCases {
        $name = 'deadline-unusable-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $catalog = New-TestCatalog -Name $name -Module @(@{ Id = 'm-1' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $entries[0].options['timeoutMinutes'] = $Option
        $before = [datetime]::UtcNow
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:EngineDir
        $after = [datetime]::UtcNow
        $ticks = [long](@(Read-EngineLog -Name $name | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks)
        $ticks | Should -BeGreaterOrEqual ($before.AddMinutes(15).Ticks)
        $ticks | Should -BeLessOrEqual ($after.AddMinutes(15).Ticks)
        (Get-Result -Run $run -Id 'm-1').coverage.state | Should -BeExactly 'complete' -Because 'a timeout that cannot be read is not a reason to fail the module'
    }

    It 'reads options.timeoutMinutes as minutes when it is a decimal, a long or a fraction' -ForEach @(
        @{ Minutes = 2.5; Option = [decimal]2.5 }
        @{ Minutes = 4.0; Option = [long]4 }
        @{ Minutes = 0.5; Option = [single]0.5 }
    ) {
        $name = 'deadline-number-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $catalog = New-TestCatalog -Name $name -Module @(@{ Id = 'm-1' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $entries[0].options['timeoutMinutes'] = $Option
        $before = [datetime]::UtcNow
        $null = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:EngineDir
        $after = [datetime]::UtcNow
        $ticks = [long](@(Read-EngineLog -Name $name | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks)
        $ticks | Should -BeGreaterOrEqual ($before.AddMinutes($Minutes).Ticks)
        $ticks | Should -BeLessOrEqual ($after.AddMinutes($Minutes).Ticks)
    }

    It 'does not throw for a timeout of <Label>, which is too large for a date: the module gets the latest date there is, and runs' -ForEach @(
        @{ Label = '1e300'; Option = 1e300 }
        @{ Label = '[double]::MaxValue'; Option = [double]::MaxValue }
        @{ Label = '[uint64]::MaxValue'; Option = [uint64]::MaxValue }
        @{ Label = '[long]::MaxValue'; Option = [long]::MaxValue }
        @{ Label = 'a big integer above [long]::MaxValue'; Option = [System.Numerics.BigInteger]::Pow(2, 70) }
        @{ Label = '[decimal]::MaxValue'; Option = [decimal]::MaxValue }
    ) {
        $name = 'deadline-huge-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $catalog = New-TestCatalog -Name $name -Module @(@{ Id = 'm-1' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $entries[0].options['timeoutMinutes'] = $Option
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:EngineDir
        [long](@(Read-EngineLog -Name $name | Where-Object { $_.kind -ceq 'run-start' })[0].deadlineTicks) | Should -Be ([datetime]::MaxValue.Ticks)
        (Get-Result -Run $run -Id 'm-1').coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'Invoke-ScanEngines: the limits that its help states' {

    BeforeAll {
        $script:LimitsHelp = ((Get-Help -Name Invoke-ScanEngines -Full).description | Out-String) -replace '\s+', ' '
        $script:OrchestratorHeader = (Get-Content -LiteralPath $script:OrchestratorPath -Raw) -replace '\s+', ' '
    }

    Context 'the help' {

        It 'says that the deadline is cooperative and that a module is unavailable(timeout) only when it throws ScanDeadlineExceeded' {
            $script:LimitsHelp | Should -Match 'The deadline is cooperative: nothing watches the clock and the time is not checked when a module returns'
            $script:LimitsHelp | Should -Match 'becomes unavailable\(timeout\) only when it throws ScanDeadlineExceeded, which Invoke-ScanAzRest does when the deadline has passed before it sends a request'
        }

        It 'says that a module that never returns hangs the stage and that a result that comes back after the deadline is kept as it is' {
            $script:LimitsHelp | Should -Match 'A module that never returns hangs the stage, and a result that comes back after the deadline is kept as it is'
        }

        It 'names the deferral of the concurrent execution as the reason, and the core-security group as the place where the limits are revisited' {
            $script:LimitsHelp | Should -Match 'modules run in this process'
            $script:LimitsHelp | Should -Match 'the concurrent execution of modules is deferred'
            $script:LimitsHelp | Should -Match 'the core-security group, which builds the first modules that call Azure, revisits them'
        }

        It 'says that a change to the working folder, $env: and $global: stays after the module returns, for the next module and for the caller' {
            $script:LimitsHelp | Should -Match 'a change it makes to process-wide state \(the working folder, \$env: and \$global: values\) stays after it returns, for the next module and for the caller'
        }

        It 'says that the context copy is shallow, that DeadlineUtc and PriorResults are the module''s own and that the objects inside it are the caller''s' {
            $script:LimitsHelp | Should -Match 'Each module gets a shallow copy of the context \(PSObject\.Copy\(\)\)'
            $script:LimitsHelp | Should -Match 'DeadlineUtc and PriorResults are its own, but the objects inside the copy, such as the entries of RestoredRefs, are the caller''s'
            $script:LimitsHelp | Should -Match 'seen by the modules that run after it and by the caller'
        }

        It 'does not say in the module help that every module that runs past its deadline becomes an unavailable result' {
            $script:OrchestratorHeader | Should -Not -Match 'returns the wrong thing or runs past its deadline becomes an unavailable result'
            $script:OrchestratorHeader | Should -Match 'the deadline is cooperative: a module that ignores it is not stopped'
        }
    }

    Context 'the behaviour that the help describes (remove a test and its sentence together when a limit is lifted)' {

        It 'keeps a result that comes back after its deadline, as it is, with no diagnostic' {
            $scan = Invoke-TestScan -Name 'limits-late' -Module @(@{ Id = 'm-1'; Option = @{ timeoutMinutes = 0.005; sleepMs = 700 } })
            $started = @($scan.Log | Where-Object { $_.kind -ceq 'run-start' })[0]
            $ended = @($scan.Log | Where-Object { $_.kind -ceq 'run-end' })[0]
            [long]$ended.ticks | Should -BeGreaterThan ([long]$started.deadlineTicks) -Because 'the module returned after its deadline'
            (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'complete'
            @($scan.Run.diagnostics) | Should -HaveCount 0
        }

        It 'leaves the working folder, $env: and $global: as a module set them, for the next module and for the caller' {
            $elsewhere = Join-Path $TestDrive 'scan-limits-elsewhere'
            $null = New-Item -ItemType Directory -Path $elsewhere -Force
            $before = (Get-Location).Path
            try {
                $scan = Invoke-TestScan -Name 'limits-state' -Module @(
                    @{ Id = 'm-1'; Option = @{ behavior = 'process-state'; location = $elsewhere } }
                    @{ Id = 'm-2'; Option = @{ behavior = 'see-process-state' } }
                )
                $seen = @($scan.Log | Where-Object { $_.kind -ceq 'process-state-seen' })
                $seen | Should -HaveCount 1
                (Split-Path -Leaf ([string]$seen[0].location)) | Should -BeExactly 'scan-limits-elsewhere'
                $seen[0].env | Should -BeExactly 'set-by-module'
                $seen[0].global | Should -BeExactly 'set-by-module'
                (Split-Path -Leaf (Get-Location).Path) | Should -BeExactly 'scan-limits-elsewhere'
                $env:SCAN_LIMITS_STATE | Should -BeExactly 'set-by-module'
                (Get-Variable -Name 'ScanLimitsState' -Scope Global -ValueOnly) | Should -BeExactly 'set-by-module'
            }
            finally {
                Set-Location -LiteralPath $before
                Remove-Item -LiteralPath 'Env:\SCAN_LIMITS_STATE' -ErrorAction SilentlyContinue
                Remove-Variable -Name 'ScanLimitsState' -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It 'shares the objects inside the context copy: a change to a restored reference is seen by the next module and by the caller' {
            $scan = Invoke-TestScan -Name 'limits-shared' -Module @(
                @{ Id = 'm-1'; Option = @{ behavior = 'change-ref' } }
                @{ Id = 'm-2'; Option = @{ behavior = 'see-ref' } }
            )
            $seen = @($scan.Log | Where-Object { $_.kind -ceq 'ref-seen' })
            $seen | Should -HaveCount 1
            $seen[0].seenKind | Should -BeExactly 'changed-by-module'
            $scan.Context.RestoredRefs[0].kind | Should -BeExactly 'changed-by-module'
        }
    }
}

Describe 'Invoke-ScanEngines: a failure while a result is checked' {

    BeforeAll {
        # The body of a mock runs in the scope of this file, so the real function of the module is kept here for the mock to call.
        $script:RealResultCheck = & (Get-Module ScanOrchestrator) { Get-Command Get-ScanResultProblem }
        $script:RealResultCopy = & (Get-Module ScanOrchestrator) { Get-Command ConvertTo-ScanResultObject }
    }

    It 'turns any exception of the check of a result into engine-error for that module only, and gives none of its text' {
        Mock Get-ScanResultProblem -ModuleName ScanOrchestrator -MockWith { & $script:RealResultCheck @PesterBoundParameters }
        Mock Get-ScanResultProblem -ModuleName ScanOrchestrator -ParameterFilter { $ExpectedId -ceq 'm-2' } -MockWith { throw ($script:CanaryWord + '-check-exception-text') }
        $scan = Invoke-TestScan -Name 'check-throws' -Module @(@{ Id = 'm-1' }, @{ Id = 'm-2' }, @{ Id = 'm-3' })
        $broken = Get-Result -Run $scan.Run -Id 'm-2'
        Test-ResultSchema -Result $broken | Should -BeTrue
        $broken.coverage.state | Should -BeExactly 'unavailable'
        (Get-ReasonOf -Result $broken) | Should -BeExactly 'engine-error'
        $diagnostic = @($scan.Run.diagnostics)
        $diagnostic | Should -HaveCount 1
        $diagnostic[0].id | Should -BeExactly 'm-2'
        $diagnostic[0].message | Should -BeExactly 'The module result could not be checked.'
        (Get-Content -LiteralPath (Join-Path $scan.Artifacts 'scan-engines' 'm-2.json') -Raw) | Should -Not -Match $script:CanaryWord
        foreach ($id in @('m-1', 'm-3')) {
            (Get-Result -Run $scan.Run -Id $id).coverage.state | Should -BeExactly 'complete' -Because "$id ran after and before the failure and keeps its result"
        }
        @($scan.Run.results).Count | Should -Be 3
    }

    It 'does the same when the stamping of the result fails' {
        Mock ConvertTo-ScanResultObject -ModuleName ScanOrchestrator -MockWith { & $script:RealResultCopy @PesterBoundParameters }
        Mock ConvertTo-ScanResultObject -ModuleName ScanOrchestrator -ParameterFilter { [string]$Result.engine.id -ceq 'm-2' } -MockWith { throw ($script:CanaryWord + '-stamp-exception-text') }
        $scan = Invoke-TestScan -Name 'stamp-throws' -Module @(@{ Id = 'm-1' }, @{ Id = 'm-2' }, @{ Id = 'm-3' })
        (Get-ReasonOf -Result (Get-Result -Run $scan.Run -Id 'm-2')) | Should -BeExactly 'engine-error'
        @($scan.Run.diagnostics)[0].message | Should -BeExactly 'The module result could not be checked.'
        (Get-Result -Run $scan.Run -Id 'm-1').coverage.state | Should -BeExactly 'complete'
        (Get-Result -Run $scan.Run -Id 'm-3').coverage.state | Should -BeExactly 'complete'
    }

    It 'does not let a module that cannot be checked fail the gate by itself: an advisory module is only incomplete' {
        Mock Get-ScanResultProblem -ModuleName ScanOrchestrator -MockWith { & $script:RealResultCheck @PesterBoundParameters }
        Mock Get-ScanResultProblem -ModuleName ScanOrchestrator -ParameterFilter { $ExpectedId -ceq 'm-2' } -MockWith { throw ($script:CanaryWord + '-gate-text') }
        $scan = Invoke-TestScan -Name 'check-throws-gate' -Module @(@{ Id = 'm-1' }, @{ Id = 'm-2' })
        $scan.Run.gate.outcome | Should -BeExactly 'passed'
        @($scan.Run.coverage.incomplete) | Should -Be @('m-2')
    }
}

Describe 'Invoke-ScanEngines: artifacts and what it writes' {

    It 'writes each result to scan-engines/ID.json under the ArtifactsDir as UTF-8 without a BOM, and writes nothing else' {
        $catalog = $script:MockCatalogAll
        $json = '{"mock-throws":{"enabled":false},"mock-slow":{"enabled":false}}'
        $profileFile = Join-Path $TestDrive 'profile-artifacts.json'
        [System.IO.File]::WriteAllText($profileFile, $json, $script:Utf8NoBom)
        $resolution = Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog -ProfilePath $profileFile
        $artifacts = Join-Path $TestDrive 'artifacts-written'
        $before = Get-FileSnapshot -Folder $TestDrive
        $run = Invoke-ScanEngines -Entry $resolution.entries -Context (New-ScanTestContext -ArtifactsDir $artifacts) -EngineRoot $script:MockEngineDir
        $after = Get-FileSnapshot -Folder $TestDrive
        $created = @($after | Where-Object { $_ -notin $before })

        $expected = @($run.results | ForEach-Object { Join-Path $artifacts 'scan-engines' "$($_.engine.id).json" })
        $expected | Should -HaveCount 6 -Because 'four mock modules ran and two were disabled, which leaves a skipped result each'
        (Sort-Ordinal -Value $created) -join '|' | Should -BeExactly ((Sort-Ordinal -Value $expected) -join '|')
        foreach ($file in $expected) {
            $bytes = [System.IO.File]::ReadAllBytes($file)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse -Because "$file must have no BOM"
            $text = [System.IO.File]::ReadAllText($file, [System.Text.UTF8Encoding]::new($false, $true))
            $text | Test-Json -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeTrue
        }
        $written = Get-Content -LiteralPath (Join-Path $artifacts 'scan-engines' 'mock-high-finding.json') -Raw | ConvertFrom-Json
        $written.coverage.state | Should -BeExactly 'complete'
        $written.mode | Should -BeExactly (Get-Result -Run $run -Id 'mock-high-finding').mode
    }

    It 'writes nothing at all when the context has no ArtifactsDir' {
        $catalog = $script:MockCatalogAll
        $resolution = Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog
        $entries = @($resolution.entries | Where-Object { $_.id -cin @('mock-complete', 'mock-partial') })
        $before = Get-FileSnapshot -Folder $TestDrive
        $run = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:MockEngineDir
        $after = Get-FileSnapshot -Folder $TestDrive
        @($run.results) | Should -HaveCount 2
        @($after | Where-Object { $_ -notin $before }) | Should -HaveCount 0
    }

    It 'writes a relative ArtifactsDir under the current location' {
        $catalog = $script:MockCatalogAll
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries | Where-Object { $_.id -ceq 'mock-complete' })
        $location = Join-Path $TestDrive 'cwd'
        $null = New-Item -ItemType Directory -Path $location -Force
        Push-Location -LiteralPath $location
        try {
            $null = Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext -ArtifactsDir 'relative-artifacts') -EngineRoot $script:MockEngineDir
        }
        finally {
            Pop-Location
        }
        Test-Path -LiteralPath (Join-Path $location 'relative-artifacts' 'scan-engines' 'mock-complete.json') | Should -BeTrue
    }
}

Describe 'Invoke-ScanEngines: redaction of exception text' {

    BeforeAll {
        $word = $script:CanaryWord
        $script:Canaries = @("${word}SIG123", "${word}BEARER", ('hunter2' + $word.ToLowerInvariant()), "${word}TOKEN9", "${word}JWTSIGNATURE", 'sv=2022-11-02', 'se=2026-10-27')
        $script:CanaryScan = Invoke-TestScan -Name 'canary' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'throw-canary' } }, @{ Id = 'm-2'; Option = @{ behavior = 'preflight-throws' } })
    }

    It 'starts from an exception text that holds every secret-like piece, so that the checks below are not empty' {
        $failure = Get-Failure { & (Join-Path $script:EngineDir 'Invoke-ScriptedEngine.ps1') -Context (New-ScanTestContext) -Options @{ behavior = 'throw-canary'; engineId = 'm-1' } }
        $failure | Should -Not -BeNullOrEmpty
        foreach ($canary in $script:Canaries) { $failure.Exception.Message | Should -Match ([regex]::Escape($canary)) }
    }

    It 'keeps every secret-like piece of the exception text out of the diagnostics' {
        $diagnostic = @($script:CanaryScan.Run.diagnostics | Where-Object { $_.id -ceq 'm-1' })[0]
        foreach ($canary in $script:Canaries) { $diagnostic.message | Should -Not -Match ([regex]::Escape($canary)) }
        $diagnostic.message | Should -Match 'https://acct.blob.core.windows.net/c/b\?<redacted>' -Because 'the URL keeps its host and path and loses its query string'
        $diagnostic.message | Should -Not -Match '[\r\n]'
    }

    It 'keeps every secret-like piece of the exception text out of the results, the result files and the gate' {
        $everything = @(
            (ConvertTo-Json -InputObject $script:CanaryScan.Run.results -Depth 20)
            (ConvertTo-Json -InputObject $script:CanaryScan.Run.gate -Depth 20)
            (ConvertTo-Json -InputObject $script:CanaryScan.Run.coverage -Depth 20)
        ) + @(Get-ChildItem -LiteralPath (Join-Path $script:CanaryScan.Artifacts 'scan-engines') -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })
        $joined = $everything -join "`n"
        foreach ($canary in $script:Canaries) { $joined | Should -Not -Match ([regex]::Escape($canary)) }
        $joined | Should -Not -Match 'blob.core.windows.net'
        $joined | Should -Not -Match 'scripted engine failure'
    }

    It 'redacts bearer tokens, key=value secrets and JWT-like strings' {
        $diagnostic = @($script:CanaryScan.Run.diagnostics | Where-Object { $_.id -ceq 'm-1' })[0]
        $diagnostic.message | Should -Match 'bearer <redacted>'
        $diagnostic.message | Should -Match 'password=<redacted>'
        $diagnostic.message | Should -Match 'token=<redacted>'
        $diagnostic.message | Should -Match '<token-redacted>'
    }

    It 'shortens a very long message' {
        $scan = Invoke-TestScan -Name 'long-message' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'throw-long' } })
        $scan.Run.diagnostics[0].message.Length | Should -BeLessOrEqual 303
        $scan.Run.diagnostics[0].message | Should -Match '\.\.\.$'
    }

    It 'names the reason as a token only, so no message reaches a result' {
        $result = Get-Result -Run $script:CanaryScan.Run -Id 'm-1'
        (Get-ReasonOf -Result $result) | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
    }

    It 'says in the module header that the warnings and the host text a module writes pass through as it wrote them' {
        $header = (Get-Content -LiteralPath $script:OrchestratorPath -Raw) -replace '\s+', ' '
        $header | Should -Match 'The message is cleaned by ConvertTo-ScanRedactedMessage of ScanEngine\.Common; the warnings and the host text a module writes pass through as it wrote them'
    }

    It 'lets the warnings and the host text of a module through as it wrote them, while the diagnostic it keeps is cleaned' {
        $said = 'the call failed with ' + 'client_secret' + '=hunter2 and was not retried'
        $streams = @(& { $script:TalkScan = Invoke-TestScan -Name 'talks' -Module @(@{ Id = 'm-1'; Option = @{ behavior = 'talk-throw'; text = $said } }) } 3>&1 6>&1)
        @($streams | Where-Object { $_ -is [System.Management.Automation.WarningRecord] -and $_.Message -ceq $said }) | Should -HaveCount 1
        @($streams | Where-Object { $_ -is [System.Management.Automation.InformationRecord] -and [string]$_.MessageData -ceq $said }) | Should -HaveCount 1
        $diagnostic = @($script:TalkScan.Run.diagnostics)[0]
        $diagnostic.id | Should -BeExactly 'm-1'
        $diagnostic.message | Should -Not -Match 'hunter2'
        $diagnostic.message | Should -Match '<redacted>'
    }
}

Describe 'ConvertTo-ScanRedactedMessage: the one redaction of the orchestrator and the plan' {

    BeforeAll {
        # True when the second text holds nothing that the first one did not: with the markers taken out of both, it is the first text with some
        # characters left out. A second pass that gave back text, or wrote some, would fail it.
        function Test-RedactionOnlyAdded {
            param([string]$Before, [string]$After)
            $small = $After.Replace('<token-redacted>', '').Replace('<redacted>', '')
            $big = $Before.Replace('<token-redacted>', '').Replace('<redacted>', '')
            $matched = 0
            foreach ($character in $big.ToCharArray()) {
                if ($matched -lt $small.Length -and $small[$matched] -ceq $character) { $matched++ }
            }
            $matched -eq $small.Length
        }
    }

    It 'turns <Label> into the text it keeps, with no canary left' -ForEach $script:RedactionCases {
        # The made-up secret reached the function whole: a text that was written with the placeholder holds the word now.
        if ($HasWord) { $Text | Should -Match $Word }
        $Text | Should -Not -Match '\{canary\}'
        $result = ConvertTo-ScanRedactedMessage -Text $Text
        $result | Should -BeExactly $Expected
        $result | Should -Not -Match $Word
    }

    It 'returns the same text a second time, so redacting twice is the same as redacting once: <Label>' -ForEach $script:IdempotenceCases {
        $once = ConvertTo-ScanRedactedMessage -Text $Text
        ConvertTo-ScanRedactedMessage -Text $once | Should -BeExactly $once
    }

    It 'has at least 40 messages in that table, with every header followed by every kind of line break' -ForEach @(
        @{ Total = @($script:IdempotenceCases).Count; HeaderRows = @($script:HeaderBreakCases).Count }
    ) {
        $Total | Should -BeGreaterOrEqual 40
        $HeaderRows | Should -Be 24
    }

    It 'lets a header take the rest of the message, whatever line break follows it: <Label>' -ForEach $script:HeaderBreakCases {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Expected
    }

    It 'removes a format character, so that a name hidden by one is found: <Label>' -ForEach $script:FormatCharacterCases {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Expected
    }

    It 'takes the text glued to the closing quote of a value with the value, as it does for a value without quotes: <Label>' -ForEach $script:QuotedValueCases {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Expected
    }

    It 'takes a quote after an Authorization header into the header only when it opens the value of a credential name: <Label>' -ForEach $script:HeaderCredentialCases {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Expected
    }

    It 'takes a Cookie header that follows an Authorization header whole, in either order: <Label>' -ForEach $script:HeaderCookieCases {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Expected
        ConvertTo-ScanRedactedMessage -Text $Text | Should -Not -Match 'hunter'
    }

    It 'gives what the help lists as known and not covered: <Label>' -ForEach $script:RedactionResidualCases {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Expected
    }

    It 'can change a result that was cut once more on a second pass, and shows no more of the message than the first pass did: <Label>' -ForEach $script:RedactionCutCases {
        $first = ConvertTo-ScanRedactedMessage -Text $Text
        $first | Should -BeExactly $ExpectedOnce
        $first.Length | Should -BeGreaterThan 300
        $second = ConvertTo-ScanRedactedMessage -Text $first
        $second | Should -BeExactly $ExpectedTwice
        $second | Should -Not -Match 'hunter2'
    }

    It 'redacts more on a second pass in a URL with a credential name in it, only by adding redaction, and a third pass changes nothing: <Label>' -ForEach $script:RedactionSecondPassCases {
        $first = ConvertTo-ScanRedactedMessage -Text $Text
        $first | Should -BeExactly $ExpectedOnce
        $second = ConvertTo-ScanRedactedMessage -Text $first
        $second | Should -BeExactly $ExpectedTwice
        $second | Should -Not -BeExactly $first
        Test-RedactionOnlyAdded -Before $first -After $second | Should -BeTrue
        ConvertTo-ScanRedactedMessage -Text $second | Should -BeExactly $second
    }

    It 'adds only redaction on a second pass and changes nothing on a third, for 3000 generated URL-shaped messages that are not cut' {
        $random = [System.Random]::new(31012)
        $schemes = @('s', 'c', 'http', 'https', 'ftp', 'postgres', '')
        $users = @('', '', 'u', 'user', 'user:', 'a b', 'a/b')
        $names = @('Key', 'Authorization', 'Proxy-Authorization', 'token', 'password', 'sig', 'cookie', 'secret', 'x', 'Set-Cookie')
        $separators = @(':', '=', ': ', ' = ', '', '":"')
        $values = @('c', '/', '//', ' ', 'c d', 'a/b', '?', 'a?b', ';', '"q"', "'q'", 'bearer abc', '', '@', 'a@b')
        $delimiters = @('', ' ', ';', ',', '}', ')', ']', '&', '"', "'")
        $tails = @('@', '?', '?q=1', '/p', '@host', '', '#f', '@h/p?x=1')
        $pieces = @('s', 'c', 'http', '://', 'Key', 'Authorization', ':', '/', ';', '@', '?', ' ', '}', '=', '&', ',', ')', '"')
        $pick = { param([object[]]$From) $From[$random.Next($From.Count)] }
        $changed = 0
        $failures = [System.Collections.Generic.List[string]]::new()
        foreach ($index in 1..3000) {
            $message = (& $pick $schemes) + '://' + (& $pick $users) + (& $pick $names) + (& $pick $separators) + (& $pick $values) + (& $pick $delimiters) + (& $pick $tails)
            $extraCount = $random.Next(0, 3)
            for ($extra = 0; $extra -lt $extraCount; $extra++) { $message += & $pick $pieces }
            $first = ConvertTo-ScanRedactedMessage -Text $message
            $second = ConvertTo-ScanRedactedMessage -Text $first
            $third = ConvertTo-ScanRedactedMessage -Text $second
            if (-not [string]::Equals($first, $second, [System.StringComparison]::Ordinal)) {
                $changed++
                if (-not (Test-RedactionOnlyAdded -Before $first -After $second)) { $failures.Add("not only redaction: first=[$first] second=[$second]") }
            }
            if (-not [string]::Equals($second, $third, [System.StringComparison]::Ordinal)) { $failures.Add("a third pass changed it: second=[$second] third=[$third]") }
        }
        $changed | Should -BeGreaterThan 20 -Because 'the generator makes the shape of the second exception, so some of its messages change on a second pass'
        $failures.Count | Should -Be 0 -Because (($failures | Select-Object -First 3) -join ' | ')
    }

    It 'returns the same text a second time for 600 generated messages built from the shapes of the rules, whenever the first result was not cut' {
        $random = [System.Random]::new(12012)
        $names = @('token', 'access_token', 'key', 'apikey', 'x-api-key', 'AccountKey', 'client_secret', 'password', 'pwd', 'sig', 'signature', 'credential', 'cookie', 'status', 'design', 'tokenCount', 'keyVaultName')
        $headers = @('Authorization', 'Proxy-Authorization', 'Cookie', 'Set-Cookie', 'authorization')
        $separators = @('=', ': ', ' = ', ':')
        $values = @('hunter2', 'a1b2c3d4e5', 'Basic aHVudGVyMg==', 'bearer hunter2', 'Negotiate hunter2', 'a=b; c=d', '"quoted value"', "'single quoted'", 'x y z', 'p@ss', 'https://h.example/p?sig=abc&se=1', 'v1;v2')
        $glue = @('', '', '', 'tail')
        $breaks = @(' ', ' ', "`n", "`r`n", "`t", ', ', '; ', '&', [string][char]0x0085, [string][char]0x2028, [string][char]0x0001)
        $hidden = @([string][char]0x00AD, [string][char]0x200B, [string][char]0xFEFF)
        $plain = @('The call failed', 'GET /x?id=1', 'status 404', 'retry later', 'see https://example.invalid/path', 'rg-twin')
        $pick = { param([object[]]$From) $From[$random.Next($From.Count)] }
        $checked = 0
        $failures = [System.Collections.Generic.List[string]]::new()
        foreach ($index in 1..600) {
            $pieces = $random.Next(2, 9)
            $parts = foreach ($piece in 1..$pieces) {
                switch ($random.Next(10)) {
                    { $_ -le 3 } {
                        $name = & $pick $names
                        if ($random.Next(8) -eq 0) { $name = $name.Insert($random.Next(1, $name.Length), (& $pick $hidden)) }
                        $name + (& $pick $separators) + (& $pick $values) + (& $pick $glue)
                    }
                    { $_ -in 4, 5 } { (& $pick $headers) + (& $pick $separators) + (& $pick $values) + (& $pick $glue) }
                    default { & $pick $plain }
                }
                & $pick $breaks
            }
            $once = ConvertTo-ScanRedactedMessage -Text (-join $parts)
            if ($once.Length -gt 300) { continue }
            $checked++
            $twice = ConvertTo-ScanRedactedMessage -Text $once
            if (-not [string]::Equals($once, $twice, [System.StringComparison]::Ordinal)) { $failures.Add("once=[$once] twice=[$twice]") }
        }
        $checked | Should -BeGreaterThan 400 -Because 'most generated messages are short enough not to be cut'
        $failures.Count | Should -Be 0 -Because (($failures | Select-Object -First 3) -join ' | ')
    }

    It 'leaves a message with no credential in it as it was: <Label>' -ForEach $script:RedactionUnchanged {
        ConvertTo-ScanRedactedMessage -Text $Text | Should -BeExactly $Text
    }

    It 'gives an empty text for no text' {
        ConvertTo-ScanRedactedMessage -Text '' | Should -BeExactly ''
        ConvertTo-ScanRedactedMessage -Text $null | Should -BeExactly ''
    }

    It 'turns every control character and line break into a space, and removes the format characters' {
        ConvertTo-ScanRedactedMessage -Text "a`r`nb`tc`u{0085}d`u{2028}e`u{200B}f" | Should -BeExactly 'a  b c d ef'
    }

    It 'replaces the control characters before the patterns run: a Cookie header and the line after it become one value' {
        ConvertTo-ScanRedactedMessage -Text "Cookie: a=b`nHost: x" | Should -BeExactly 'Cookie: <redacted>'
        ConvertTo-ScanRedactedMessage -Text "Cookie: a=b`nHost: x" | Should -Not -Match 'Host'
    }

    It 'cuts a message at 300 characters and marks the cut, and keeps 300 as they are' {
        (ConvertTo-ScanRedactedMessage -Text ('y' * 300)) | Should -BeExactly ('y' * 300)
        (ConvertTo-ScanRedactedMessage -Text ('y' * 301)) | Should -BeExactly (('y' * 300) + '...')
    }

    It 'redacts before it cuts, so a secret that crosses the cut leaves no part of itself behind' {
        $result = ConvertTo-ScanRedactedMessage -Text (('x' * 290) + ' key=' + $script:CanaryWord + '-str-1')
        $result | Should -Not -Match $script:CanaryWord.Substring(0, 5)
        $result | Should -Match 'key=<reda'
    }

    It 'looks at the first 2048 characters of a message only: what follows them is dropped, not kept unread' {
        # The value of password takes everything up to a space. At 2048 characters the space is the last one that is looked at, and the t of tail is not.
        ConvertTo-ScanRedactedMessage -Text ('password=' + ('a' * 2038) + ' tail') | Should -BeExactly 'password=<redacted> '
        ConvertTo-ScanRedactedMessage -Text ('password=' + ('a' * 2039) + ' tail') | Should -BeExactly 'password=<redacted>'
        $result = ConvertTo-ScanRedactedMessage -Text ('password=' + ('a' * 5000) + ' and key=' + $script:CanaryWord + '-late-1')
        $result | Should -BeExactly 'password=<redacted>'
    }

    It 'costs little for the slowest shapes, because the cap of 2048 characters bounds the time that a pattern can take' -ForEach @(
        @{ Label = 'pwd repeated'; Word = 'pwd' }
        @{ Label = 'sig. repeated'; Word = 'sig.' }
        @{ Label = '-sig repeated'; Word = '-sig' }
        @{ Label = 'key repeated'; Word = 'key' }
        @{ Label = 'token_ repeated'; Word = 'token_' }
    ) {
        # About 8190 characters of one repeated word. At the former cap of 8192 the slowest of these took about 575 ms on the machine that measured
        # them, and at 2048 it takes about 45 ms. The limit lies between the two, and the minimum of five runs keeps a busy machine from failing it.
        $text = $Word * [int][Math]::Floor(8190 / $Word.Length)
        $times = foreach ($run in 1..5) {
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            $null = ConvertTo-ScanRedactedMessage -Text $text
            $timer.Stop()
            $timer.Elapsed.TotalMilliseconds
        }
        ($times | Measure-Object -Minimum).Minimum | Should -BeLessThan 250
    }

    It 'returns in good time for text of a size and a shape that makes a pattern slow: <Label>' -ForEach @(
        @{ Label = 'a long run of one letter'; Text = ('a' * 1000000) }
        @{ Label = 'a long run of JWT headers with no dots'; Text = ('eyJ' * 20000) }
        @{ Label = 'a long run of equals signs'; Text = ('key=' * 200000) }
        @{ Label = 'a long URL scheme'; Text = ('http://' + ('a' * 1000000)) }
        @{ Label = 'a long run of names with no assignment'; Text = ('token ' * 200000) }
    ) {
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $result = ConvertTo-ScanRedactedMessage -Text $Text
        $timer.Stop()
        $timer.Elapsed.TotalSeconds | Should -BeLessThan 3
        $result.Length | Should -BeLessOrEqual 303
    }

    It 'is the function of ScanEngine.Common, and the orchestrator has no copy of its own' {
        (Get-Command ConvertTo-ScanRedactedMessage).Source | Should -BeExactly 'ScanEngine.Common'
        $inside = & (Get-Module ScanOrchestrator) { (Get-Command ConvertTo-ScanRedactedMessage).Source }
        $inside | Should -BeExactly 'ScanEngine.Common'
    }

    Context 'the help: each sentence is checked here, so that a change to the function and a change to its help go together' {

        BeforeAll {
            $script:RedactionHelp = ((Get-Help -Name ConvertTo-ScanRedactedMessage -Full).description | Out-String) -replace '\s+', ' '
            $script:RedactionCap = & (Get-Module ScanEngine.Common) { $script:MaxRedactInput }
        }

        It 'says how many characters it looks at, and that number is the cap of the code' {
            $script:RedactionCap | Should -Be 2048
            $script:RedactionHelp | Should -Match "looks at the first $($script:RedactionCap) characters of a message and no more"
        }

        It 'states <Label>' -ForEach @(
            @{ Label = 'the order, first step: the format characters of the Basic Multilingual Plane are removed'; Sentence = 'It removes every format character of the Basic Multilingual Plane (Unicode category Cf: a soft hyphen, a zero-width space or joiner, a byte order mark), so that one of them inside a name does not hide it.' }
            @{ Label = 'the order, second step: every other control character and the like becomes a space'; Sentence = 'It turns every other control character (a line break is one), every private-use or unassigned code point, every half of a surrogate pair and the line and paragraph separators (U+2028, U+2029) into a space.' }
            @{ Label = 'the order, third step: an emoji is two spaces, a space splits a name, then the patterns'; Sentence = 'An emoji is two halves, so it becomes two spaces, and so does a format character beyond that plane (U+E0001). A space splits a name, as the list at the end says. Then it replaces:' }
            @{ Label = 'that a value in quotes takes the text glued to it'; Sentence = 'A value in quotes runs on to the next delimiter like a value without quotes, so text that is glued to the closing quote goes with it.' }
            @{ Label = 'the cut, and the message that comes back as it was'; Sentence = 'Last, the text is cut at 300 characters with ... added. A message that holds none of this and has 300 characters or fewer is returned as it was.' }
            @{ Label = 'that the Cookie rule runs before the Authorization rule'; Sentence = 'The Cookie rule runs before the Authorization rule, so a Cookie header that follows an Authorization header is taken whole, and the Authorization header does not end at the first semicolon of the cookies: Authorization: Basic abc Cookie: sid=V1; other=V2 becomes Authorization: <redacted>.' }
            @{ Label = 'that the label of a Cookie or Authorization header may have other letters before it'; Sentence = 'The label of such a header may have other letters before it: HTTP_AUTHORIZATION=Basic abc becomes HTTP_AUTHORIZATION=<redacted>, and xcookie: sid=V1; other=V2 becomes xcookie: <redacted>.' }
            @{ Label = 'how a quote after a credential name is told from the quote that closes the string that holds the header'; Sentence = 'A quote after a credential name is told from the quote that closes the string that holds the header by the character right after it. A quote that is followed by white space, a comma, a semicolon, a closing bracket, a greater-than sign, the same quote again or the end of the text closes that string, as the quote after the base64 padding does in {"h":"Authorization: Basic bGdiNrPWdYp=","password":"V"}, where the base64 text holds the word pwd: the header ends there, and the key that follows stays visible to the last rule.' }
            @{ Label = 'that a quote followed by any other character opens a value, whatever follows its closing quote'; Sentence = 'A quote that is followed by any other character opens a value, and what follows the closing quote of the value does not matter, so a value in single quotes inside a JSON string ({"msg":"Authorization: Basic abc api_key=''V''"}) goes with the header.' }
            @{ Label = 'that a quoted text that a sign follows is a name and not a value'; Sentence = 'A quoted text that a colon or an equals sign follows, with or without white space before the sign, is a name and not a value, and it does not open one either.' }
            @{ Label = 'what a header takes'; Sentence = 'a Cookie or Set-Cookie header takes the rest of the message, and an Authorization or Proxy-Authorization header takes the text up to the next comma, semicolon, quote or closing bracket, not only the rest of its line.' }
            @{ Label = 'idempotence and its two rare exceptions'; Sentence = 'Redacting a result again changes nothing for the shapes that the rules cover, with two rare exceptions.' }
            @{ Label = 'the first exception, a result that was cut'; Sentence = 'The first is a result that was cut: it can end inside a replacement or right after it (bearer <re..., <redacted>...), and a second pass then reads that end as a value.' }
            @{ Label = 'the second exception, a URL with a credential name in it'; Sentence = 'The second is a URL with a credential name in it: the URL rules run before the header and name rules, and they do not match while a space, a slash, a question mark, a number sign or a quote stands between the :// and the @ or ?, so when a later rule takes a value that held such a character, a second pass lets a URL rule take more (s://Key:/;@ becomes s://Key:<redacted>;@ and then s://<redacted>@, and http://Authorization:c }? becomes http://Authorization:<redacted>}? and then http://Authorization:<redacted>}?<redacted>).' }
            @{ Label = 'that a second pass only adds redaction, and a third changes nothing'; Sentence = 'In a message that was not cut, a second pass only ever adds redaction and never gives back text that the first pass took, and a third pass changed nothing in any case measured.' }
            @{ Label = 'how rare the second exception was measured to be'; Sentence = 'The second exception did not occur in 340,000 messages built from the shapes of the rules, and it occurred in 6 of 300,000 random strings of 3 to 12 pieces of URL, header and delimiter text.' }
            @{ Label = 'the cost and what bounds it'; Sentence = 'The cap bounds the cost: on a message of one repeated word the patterns take time that grows with the square of the length, and the slowest shape measured (pwd repeated) took about 575 ms at 8192 characters and takes about 45 ms at 2048, on one machine.' }
            @{ Label = 'best effort, and the text that it covers'; Sentence = 'This is a best-effort cleaning of the shapes it knows, not a promise that no secret is left: a module should not put one in a message. It covers the text the orchestrator and the plan keep of a module (the exception text, the preflight rows). The warnings and the host text a module writes pass through as the module wrote them.' }
            @{ Label = 'the Digest residual'; Sentence = 'A Digest Authorization value is cleaned only up to its first quote.' }
            @{ Label = 'the flag residual'; Sentence = 'A flag whose value follows after a space (-p secret, --password secret, -Password secret) is not read, because it has no equals sign or colon.' }
            @{ Label = 'the delimiter residual'; Sentence = 'A value that holds a comma, a space or a line break is cut at that character, and the rest of it stays.' }
            @{ Label = 'the fullwidth residual'; Sentence = 'A fullwidth equals sign or colon (U+FF1D, U+FF1A) is not read as a separator.' }
            @{ Label = 'the look-alike residual'; Sentence = 'Look-alike letters in a name (a Cyrillic a for a Latin a) hide the name.' }
            @{ Label = 'the split JWT residual'; Sentence = 'A JWT that a line break or a space splits is not recognised whole, so a part of it can stay.' }
            @{ Label = 'the over-redaction residual'; Sentence = 'Some redaction loses meaning: AuthorizationPermissionMismatch: ..., tokenCount=5 and keyVaultName=kv lose their values.' }
            @{ Label = 'that a quote that opens the value of a credential name does not end the text of a header'; Sentence = 'A quote that opens the value of a credential name does not end the text of an Authorization or Proxy-Authorization header: Authorization: Basic abc api_key="V" becomes Authorization: <redacted>, and so do a value in single quotes, a value after a colon and a name that follows an ampersand in place of the space. The text after such a value goes with it, up to the next comma, semicolon, closing bracket or quote.' }
            @{ Label = 'that a quote after a name that is not a credential name still ends the text of a header'; Sentence = 'A credential name is a name that the last rule reads as one, and a quote after any other name still ends the text: Authorization: Basic abc user="bob" becomes Authorization: <redacted>"bob".' }
            @{ Label = 'the credentials after a header that the first rule never lost'; Sentence = 'A credential that follows after a comma or a semicolon, one whose value is not in quotes and one whose name is in quotes ("api_key":"V") are cleaned as well: the header stops before them or takes their value, and the last rule reads the rest.' }
            @{ Label = 'the exception of a quoted name that directly follows the separator of the header'; Sentence = 'The exception is a quoted name that directly follows the separator of the header: Authorization: "api_key":"V" becomes Authorization: <redacted>"V".' }
            @{ Label = 'the residual of an escaped quote, a JSON text inside a JSON string'; Sentence = 'A quote that a backslash escapes is not read as the start or the end of a value, so a JSON text inside a JSON string is not cleaned: in api_key=\"V\" the value is the backslash, and api_key=\"V\" becomes api_key=<redacted>"V\"; the name in {\"password\":\"V\"} is not found, and that text stays as it was.' }
            @{ Label = 'the residual of other spellings of a quote and of a bracketed name'; Sentence = 'Other spellings of a quote are not read either: a JSON escape (\u0022), an HTML entity (&quot;) or a percent escape (%22) around a name or a value; a doubled quote inside a value (password="a""V" and password=''a''''V'' keep "V" and ''V''); a backtick or a typographic quote around a name; and more than one backslash before a quote ({\\\"password\\\":\\\"V\\\"}). A name that is followed by a closing bracket or an index is not read: [api_key]="V", (api_key)="V" and api_key[0]="V" keep their values, and Authorization: Basic abc [api_key]="V" becomes Authorization: <redacted>]="V".' }
            @{ Label = 'the residual of a value that starts with white space or a closing delimiter'; Sentence = 'A quote that opens a value after an Authorization header is not read as one when the value starts with white space, a comma, a semicolon, a closing bracket or a greater-than sign: in Authorization: Basic abc api_key=",V" the header takes api_key= and stops at the quote, so ",V" stays.' }
            @{ Label = 'the residual of a value that a colon or an equals sign follows'; Sentence = 'A quoted text that a colon or an equals sign follows is a name and not a value, so a value that one follows stays after an Authorization header: in Authorization: Basic abc api_key="V" :tail the header takes api_key= and stops at the quote, so "V" :tail stays.' }
            @{ Label = 'the residual of the quote of a string that holds the header, followed by another character'; Sentence = 'A quote that closes the string that holds the header but is followed by another character (a vertical bar, a slash, a letter) is read as the start of a value, and a key that the text up to the next quote holds can stay visible: in {"h":"Authorization: Basic bGdiNrPWdYp="|"password":"V"} the quote before password closes the value, the word password goes with the header, and V stays.' }
            @{ Label = 'the residual of a character that splits the word that names a credential'; Sentence = 'A character inside the word that names a credential hides the name when it is not removed. A control character, a private-use or unassigned code point, a half of a surrogate pair or a line or paragraph separator becomes a space and splits the word: pass<BEL>word=V becomes pass word=V and keeps its value (BEL is U+0007; NUL, ESC, DEL, NEL, a tab, an emoji and U+E0001 do the same).' }
            @{ Label = 'the residual of a mark or a letter that shows nothing'; Sentence = 'A mark or a letter that shows nothing and is not a format character (U+034F, U+FE0F, U+0301, U+3164, U+115F, U+FFFC) stays in the text, so a name that holds one is not found.' }
            @{ Label = 'the residual of an @ inside the password of a URL'; Sentence = 'An @ inside the user name or the password of a URL ends what is taken at the first @, so the rest stays: https://user:pa@V@host/db becomes https://<redacted>@V@host/db.' }
            @{ Label = 'the residual of a separator that is not an equals sign or a colon'; Sentence = 'A separator that is not an equals sign or a colon is not read: in password => V the > is taken as the value, in password := V the =, and V stays in both, and password -> V and password(V) are left as they are.' }
            @{ Label = 'the residual of XML'; Sentence = 'An XML element (<password>V</password>) is not read. Of a pair of attributes (<add key="password" value="V"/>) only the word password is taken, and V stays. An attribute that is named like a credential (password="V") is read.' }
            @{ Label = 'the residual of a bare Basic credential'; Sentence = 'A Basic credential that no Authorization header holds (Basic and a base64 text) is not recognised.' }
            @{ Label = 'the residual of a PEM block'; Sentence = 'A PEM block (a private key between its BEGIN and END lines) is not recognised, so its body stays.' }
            @{ Label = 'the residual of a token known by its prefix'; Sentence = 'A token that is known by its prefix (ghp_ for a GitHub token, AKIA for an AWS access key id) is not recognised unless a name that the last rule knows stands before it.' }
            @{ Label = 'the residual of a JWT with one dot only'; Sentence = 'A JWT with one dot only (a header and a payload) is not recognised, because the pattern needs the second dot; the signature after it may be empty.' }
        ) {
            $script:RedactionHelp.Contains($Sentence, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Label
        }

        It 'no longer says what it said before: the cap of 8192, that no message can make a pattern slow, that a second pass changes nothing with one exception, that a format character is all that can hide a name, and that a quote opens a value only when the quoted text ends at a quote that a listed character follows' {
            $script:RedactionHelp | Should -Not -Match 'Only the first 8192'
            $script:RedactionHelp | Should -Not -Match 'cannot make a pattern slow'
            $script:RedactionHelp | Should -Not -Match 'returned as it was, and redacting a result again changes nothing'
            $script:RedactionHelp | Should -Not -Match 'changes nothing, with one exception'
            $script:RedactionHelp | Should -Not -Match 'so that one cannot hide a name'
            $script:RedactionHelp | Should -Not -Match 'every other control character and line break into a space'
            $script:RedactionHelp | Should -Not -Match 'opens a value only when the quoted text ends at a quote'
            $script:RedactionHelp | Should -Not -Match 'glued to its closing quote does not open a value'
        }

        It 'does not repeat the old claims in the comments of the code either' {
            $source = (Get-Content -LiteralPath $script:CommonPath -Raw) -replace '\s+', ' '
            $source | Should -Not -Match 'cannot hide a name'
            $source | Should -Not -Match 'a second pass finds nothing more to take'
            $source | Should -Not -Match 'opens a value only if the text it opens ends at a quote'
        }
    }
}

Describe 'Invoke-ScanEngines: what it refuses to start with' {

    It 'throws ScanOrchestratorInvalid for a context with no CellType' {
        $catalog = New-TestCatalog -Name 'bad-context' -Module @(@{ Id = 'm-1' })
        $entries = (Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries
        foreach ($context in @([pscustomobject]@{ RunId = 'x' }, [pscustomobject]@{ CellType = '' }, [pscustomobject]@{ CellType = $null })) {
            $failure = Get-Failure { Invoke-ScanEngines -Entry $entries -Context $context -EngineRoot $script:EngineDir }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanOrchestratorInvalid'
        }
    }

    It 'throws ScanOrchestratorInvalid for an entry that is not sound: <Title>' -ForEach @(
        @{ Title = 'a mode that is neither gate nor advisory'; Change = { param($entry) $entry.mode = 'blocking' } }
        @{ Title = 'a mode that differs in case'; Change = { param($entry) $entry.mode = 'Gate' } }
        @{ Title = 'a required flag that is text'; Change = { param($entry) $entry.required = 'true' } }
        @{ Title = 'an enabled flag that is text'; Change = { param($entry) $entry.enabled = 'yes' } }
        @{ Title = 'an id that is not a token'; Change = { param($entry) $entry.id = 'Not A Token' } }
        @{ Title = 'an id with a trailing line break'; Change = { param($entry) $entry.id = "m-1`n" } }
        @{ Title = 'no descriptor'; Change = { param($entry) $entry.PSObject.Properties.Remove('descriptor') } }
    ) {
        $catalog = New-TestCatalog -Name 'bad-entry' -Module @(@{ Id = 'm-1' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        & $Change $entries[0]
        $failure = Get-Failure { Invoke-ScanEngines -Entry $entries -Context (New-ScanTestContext) -EngineRoot $script:EngineDir }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanOrchestratorInvalid'
    }

    It 'throws ScanOrchestratorInvalid when two entries have the same id' {
        $catalog = New-TestCatalog -Name 'duplicate' -Module @(@{ Id = 'm-1' })
        $entries = @((Resolve-ScanProfile -CellType recovery-twin-ephemeral -CatalogPath $catalog).entries)
        $failure = Get-Failure { Invoke-ScanEngines -Entry @($entries[0], $entries[0]) -Context (New-ScanTestContext) -EngineRoot $script:EngineDir }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanOrchestratorInvalid'
    }
}

Describe 'ScanOrchestrator.psm1: repository rules' {

    BeforeAll {
        $script:Text = Get-Content -LiteralPath $script:OrchestratorPath -Raw
        $script:MockText = Get-Content -LiteralPath (Join-Path $script:MockEngineDir 'Invoke-MockScanEngine.ps1') -Raw
    }

    It 'is ASCII only, in both modules and in the mock engine' {
        foreach ($text in @($script:Text, (Get-Content -LiteralPath $script:CommonPath -Raw), $script:MockText)) {
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
        }
    }

    It 'sets strict mode and the Stop error preference' {
        $script:Text | Should -Match 'Set-StrictMode -Version Latest'
        $script:Text | Should -Match "\`$ErrorActionPreference = 'Stop'"
    }

    It 'has no empty catch block and no Write-Host in either module' {
        foreach ($path in @($script:OrchestratorPath, $script:CommonPath)) {
            $text = Get-Content -LiteralPath $path -Raw
            [regex]::IsMatch($text, 'catch\s*(\[[^\]]+\]\s*)?\{\s*\}') | Should -BeFalse -Because "$path must not swallow an error"
            $text | Should -Not -Match 'Write-Host'
        }
    }

    It 'runs modules in this process: no job, thread, runspace, parallel loop or child process' {
        $script:Text | Should -Not -Match 'Start-Job|Start-ThreadJob|Start-Process|Invoke-Command|-Parallel|\[runspacefactory\]|\[System\.Threading|Register-ObjectEvent|\[System\.Diagnostics\.Process\]'
    }

    It 'imports Common without -Force, so a mock of az in that module survives' {
        $script:Text | Should -Match "Import-Module \(Join-Path \`$PSScriptRoot 'ScanEngine\.Common\.psm1'\)\s*(\r?\n|$)"
        $script:Text | Should -Not -Match 'Import-Module[^\r\n]*-Force'
    }

    It 'holds no GUID literal other than the all-zero one' {
        foreach ($guid in [regex]::Matches($script:Text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')) { $guid.Value | Should -BeExactly '00000000-0000-0000-0000-000000000000' }
    }

    It 'the mock engine has no network I/O, no az and no child process (checked on its syntax tree)' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:MockText, [ref]$null, [ref]$null)
        $names = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        $forbidden = @('az', 'az.cmd', 'az.exe', 'Invoke-RestMethod', 'Invoke-WebRequest', 'curl', 'wget', 'Start-Process', 'Invoke-Expression', 'Start-Job', 'Set-Content', 'Out-File', 'Add-Content', 'New-Item', 'Remove-Item', 'Copy-Item', 'Move-Item')
        foreach ($name in $names) { $forbidden | Should -Not -Contain $name -Because "the mock engine must not call $name" }
        $names | Should -Contain 'Invoke-ScanAzRest' -Because 'the slow scenario reaches Azure code only through the wrapper'
    }
}

Describe 'the two redaction test files: no made-up secret is written whole' {

    # A scan of the repository history by a secret scanner must not depend on how the branch is merged: a made-up token or secret that
    # is written out whole in the final tree is flagged when a squash or a rebase puts it in one new commit. The made-up values are put
    # together at run time, so these shapes must not occur in the text of the two files.
    It 'holds no whole upper-case secret word and no JWT-shaped literal: <Name>' -ForEach @(
        @{ Name = 'GetScanPlan.Tests.ps1' }
        @{ Name = 'ScanOrchestrator.Tests.ps1' }
    ) {
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $Name) -PathType Leaf)) {
            Set-ItResult -Skipped -Because "$Name is not part of this repository yet"
            return
        }
        $text = Get-Content -LiteralPath (Join-Path $PSScriptRoot $Name) -Raw
        [regex]::Matches($text, $script:CanaryWord).Count | Should -Be 0 -Because 'the word is built from two parts'
        [regex]::Matches($text, 'eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}').Count | Should -Be 0 -Because 'the token is joined from its three parts at run time'
    }
}
