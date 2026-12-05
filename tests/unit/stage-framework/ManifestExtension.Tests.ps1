#Requires -Version 7.4
#Requires -Modules Pester

# The manifest extension (the manifest-extension contract, an extension of the manifest schema). It guards the schema
# src/manifests/schema/manifest-extension.schema.json and the validator Test-ManifestExtension of ManifestExtension.psm1. Every valid
# fixture passes both and gives the warnings it should; every invalid fixture is refused by the module with exactly one error that names
# the member at which the fixture differs from its valid control, and by the schema too unless only code can tell (the calendar, the order
# of two instants, two fields that have to agree); a table of member values is judged alike by the schema and by the module on every kind
# of parsed manifest (a PSCustomObject, a Hashtable and the document of a YAML reader); the numbers, the instants and the cron
# expressions that the manifest-extension contract turns on are probed at their edges; the inline entry schema equals stage-module-entry.schema.json; the README
# examples and the scan foundation profiles keep validating. Fixtures are read, never written.

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureRoot = Join-Path $repoRoot 'tests' 'stage-framework' 'fixtures' 'manifests'
    $scanProfiles = Join-Path $repoRoot 'tests' 'scan' 'fixtures' 'profiles'

    # The warnings that a valid fixture gives, in the order of the sections of the manifest. A fixture that is not here gives none.
    $deprecation = "'backupPartner' is deprecated, use 'backupProvider'"
    $warningOf = @{
        'source-backup-partner-deprecated'  = @($deprecation)
        'source-provider-and-partner-agree' = @($deprecation)
        'extension-keys'                    = @(
            "spec.restore has the extension key 'x-owner' (ignored)."
            "spec.restore.recoveryPoint has the extension key 'x-note' (ignored)."
            "spec.validation.testPacks[0] has the extension key 'x-source' (ignored)."
            "spec.recovery has the extension key 'x-owner' (ignored)."
            "spec.recovery.blueprint has the extension key 'x-reviewed' (ignored)."
            "spec.evidence has the extension key 'x-ticket' (ignored)."
            "spec.evidence.ledger has the extension key 'x-region' (ignored)."
            "spec.schedule has the extension key 'x-owner' (ignored)."
            "spec.schedule.blackoutWindows[0] has the extension key 'x-approved-by' (ignored)."
            "spec.scenario has the extension key 'x-title' (ignored)."
        )
    }

    $script:ValidCases = @(foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot 'valid') -Filter '*.json' -File | Sort-Object -Property Name)) {
            $expected = [string[]]$(if ($warningOf.ContainsKey($file.BaseName)) { $warningOf[$file.BaseName] } else { @() })
            @{ Fixture = $file.BaseName; Label = ('valid/' + $file.Name); Warnings = $expected }
        })

    # fixture|valid control|JSON pointer of the one member that differs|start of the one error line|code when only the module can refuse it
    $invalidText = @'
provider-unknown|source-provider-azure-backup|/spec/source/backupProvider|spec.source.backupProvider must be one of|
partner-id-uppercase|source-provider-azure-backup|/spec/source/backupProvider|spec.source.backupProvider must be one of|
partner-id-trailing-newline|source-provider-azure-backup|/spec/source/backupProvider|spec.source.backupProvider must be one of|
neither-provider-field|source-provider-azure-backup|/spec/source/backupProvider|Manifest source needs 'backupProvider' (or the deprecated 'backupPartner').|
providers-disagree|source-provider-and-partner-agree|/spec/source/backupPartner|spec.source.backupProvider and spec.source.backupPartner disagree|code
backup-partner-uppercase|source-backup-partner-deprecated|/spec/source/backupPartner|spec.source.backupPartner must be a partner id|
source-not-object|source-provider-azure-backup|/spec/source|spec.source must be an object|
spec-not-object|source-provider-azure-backup|/spec|spec must be an object|
restore-unknown-key|restore-latest|/spec/restore/colour|spec.restore has the unknown key 'colour'|
restore-provider-uppercase|restore-latest|/spec/restore/provider|spec.restore.provider must be a module id|
restore-options-not-object|restore-latest|/spec/restore/options|spec.restore.options must be an object|
selection-unknown|restore-latest|/spec/restore/recoveryPoint/selection|spec.restore.recoveryPoint.selection must be|
tier-preference-unknown|restore-latest|/spec/restore/recoveryPoint/tierPreference|spec.restore.recoveryPoint.tierPreference must be|
recovery-point-unknown-key|restore-latest|/spec/restore/recoveryPoint/note|spec.restore.recoveryPoint has the unknown key 'note'|
selection-at-without-at|restore-at|/spec/restore/recoveryPoint/at|spec.restore.recoveryPoint.at is required when selection is 'at'|
at-without-zone|restore-at|/spec/restore/recoveryPoint/at|spec.restore.recoveryPoint.at must be an ISO 8601 instant|
at-not-a-date|restore-at|/spec/restore/recoveryPoint/at|spec.restore.recoveryPoint.at must be an ISO 8601 instant|
at-impossible-date|restore-at|/spec/restore/recoveryPoint/at|spec.restore.recoveryPoint.at must be an ISO 8601 instant|code
integrity-entry-unknown-key|validation-entries|/spec/validation/integrity/example-integrity-check/colour|spec.validation.integrity.example-integrity-check has the unknown key 'colour'|
integrity-entry-missing-enabled|validation-entries|/spec/validation/integrity/example-integrity-check/enabled|spec.validation.integrity.example-integrity-check.enabled is required|
integrity-entry-required-with-advisory|validation-entries|/spec/validation/integrity/example-integrity-check/mode|spec.validation.integrity.example-integrity-check.mode must be 'gate'|
integrity-key-malformed|validation-entries|/spec/validation/integrity/Bad Key|spec.validation.integrity has the key 'Bad Key'|
functional-entry-enabled-not-boolean|validation-entries|/spec/validation/functional/example-functional-test/enabled|spec.validation.functional.example-functional-test.enabled must be true or false|
testpacks-string-item|validation-entries|/spec/validation/testPacks/0|spec.validation.testPacks[0] must be an object|
testpacks-item-unknown-key|validation-entries|/spec/validation/testPacks/0/note|spec.validation.testPacks[0] has the unknown key 'note'|
testpacks-empty-id|validation-entries|/spec/validation/testPacks/0/id|spec.validation.testPacks[0].id must be a pack id|
testpacks-bad-version|validation-entries|/spec/validation/testPacks/0/version|spec.validation.testPacks[0].version must be|
blueprint-without-name|recovery-blueprint|/spec/recovery/blueprint/name|spec.recovery.blueprint.name is required|
blueprint-unknown-key|recovery-blueprint|/spec/recovery/blueprint/hash|spec.recovery.blueprint has the unknown key 'hash'|
blueprint-path-empty|recovery-blueprint|/spec/recovery/blueprint/path|spec.recovery.blueprint.path must be|
recovery-unknown-key|recovery-blueprint|/spec/recovery/runbook|spec.recovery has the unknown key 'runbook'|
retention-days-zero|evidence|/spec/evidence/retentionDays|spec.evidence.retentionDays must be an integer from 1 to 146000|
retention-days-146001|evidence|/spec/evidence/retentionDays|spec.evidence.retentionDays must be an integer from 1 to 146000|
signing-unknown|evidence|/spec/evidence/signing|spec.evidence.signing must be|
evidence-unknown-key|evidence|/spec/evidence/colour|spec.evidence has the unknown key 'colour'|
framework-empty-item|evidence|/spec/evidence/frameworks/0|spec.evidence.frameworks[0] must be|
ledger-unknown-key|evidence|/spec/evidence/ledger/uri|spec.evidence.ledger has the unknown key 'uri'|
frequency-unknown|schedule-frequency|/spec/schedule/frequency|spec.schedule.frequency must be|
schedule-time-zone-key|schedule-cron-full|/spec/schedule/timeZone|spec.schedule has the unknown key 'timeZone'|
schedule-frequency-and-cron|schedule-cron-full|/spec/schedule/frequency|spec.schedule takes one of 'frequency' or 'cron', not both|
schedule-neither-frequency-nor-cron|schedule-cron-full|/spec/schedule/cron|spec.schedule needs one of 'frequency' or 'cron'|
cron-four-fields|schedule-cron-full|/spec/schedule/cron|spec.schedule.cron must be a five-field cron expression|
cron-day-name-upper-case|schedule-cron-full|/spec/schedule/cron|spec.schedule.cron must be a five-field cron expression|
cron-trailing-newline|schedule-cron-full|/spec/schedule/cron|spec.schedule.cron must be a five-field cron expression|
cron-unicode-digit|schedule-cron-full|/spec/schedule/cron|spec.schedule.cron must be a five-field cron expression|
blackout-ends-before-start|schedule-cron-full|/spec/schedule/blackoutWindows/0/end|spec.schedule.blackoutWindows[0].end must be later than its start|code
blackout-start-without-zone|schedule-cron-full|/spec/schedule/blackoutWindows/0/start|spec.schedule.blackoutWindows[0].start must be an ISO 8601 instant|
blackout-without-end|schedule-cron-full|/spec/schedule/blackoutWindows/0/end|spec.schedule.blackoutWindows[0].end is required|
blackout-unknown-key|schedule-cron-full|/spec/schedule/blackoutWindows/0/colour|spec.schedule.blackoutWindows[0] has the unknown key 'colour'|
budget-zero|schedule-cron-full|/spec/schedule/budgetUsd|spec.schedule.budgetUsd must be a number greater than 0 (a monthly ceiling in USD for the schedule).|
budget-negative|schedule-cron-full|/spec/schedule/budgetUsd|spec.schedule.budgetUsd must be a number greater than 0 (a monthly ceiling in USD for the schedule).|
budget-string|schedule-cron-full|/spec/schedule/budgetUsd|spec.schedule.budgetUsd must be a number greater than 0 (a monthly ceiling in USD for the schedule).|
ttl-minutes-10|schedule-cron-full|/spec/schedule/ttlMinutes|spec.schedule.ttlMinutes must be an integer from 30 to 1440 (minutes; default 480).|
ttl-minutes-29|schedule-cron-full|/spec/schedule/ttlMinutes|spec.schedule.ttlMinutes must be an integer from 30 to 1440 (minutes; default 480).|
ttl-minutes-1441|schedule-cron-full|/spec/schedule/ttlMinutes|spec.schedule.ttlMinutes must be an integer from 30 to 1440 (minutes; default 480).|
ttl-minutes-fractional|schedule-cron-full|/spec/schedule/ttlMinutes|spec.schedule.ttlMinutes must be an integer from 30 to 1440 (minutes; default 480).|
scenario-without-id|scenario|/spec/scenario/id|spec.scenario.id is required|
scenario-id-uppercase|scenario|/spec/scenario/id|spec.scenario.id must be a scenario id|
scenario-unknown-key|scenario|/spec/scenario/title|spec.scenario has the unknown key 'title'|
'@

    $script:InvalidCases = @(foreach ($line in ($invalidText -split '\r?\n')) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $part = $line -split '\|'
            @{
                Fixture      = $part[0]
                Control      = $part[1]
                Offender     = $part[2]
                ErrorStart   = $part[3]
                CodeOnly     = ($part.Count -gt 4 -and [string]::Equals($part[4], 'code', [System.StringComparison]::Ordinal))
                Label        = ('invalid/' + $part[0] + '.json')
                ControlLabel = ('valid/' + $part[1] + '.json')
            }
        })

    $script:FolderCases = @(, @{
            Declared    = @($script:InvalidCases | ForEach-Object { $_.Fixture })
            OnDisk      = @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot 'invalid') -Filter '*.json' -File | ForEach-Object { $_.BaseName })
            ValidOnDisk = @(Get-ChildItem -LiteralPath (Join-Path $fixtureRoot 'valid') -Filter '*.json' -File | ForEach-Object { $_.BaseName })
        })

    # Member values that the schema and the module have to judge alike. A row is a verdict character, a character for the kinds of parsed
    # manifest and the JSON of the value: + valid, - invalid, ~ invalid for the module only (the schema cannot tell: a calendar date, the
    # order of two instants, a range written backwards); y all three kinds (PSCustomObject, Hashtable, YAML document), j the two JSON kinds
    # (the YAML reader reads a number or a date by its own rules), s the YAML document only (ConvertFrom-Json reads these spellings of an
    # instant as a DateTime, which is an instant, so only a string is held to the strict form). Every invalid row gives exactly one error
    # that starts as the group says.
    $lowerId63 = 'a' + ('b' * 62)
    $lowerId64 = 'a' + ('b' * 63)
    $token64 = 'a' * 64
    $token65 = 'a' * 65
    function ConvertTo-RowJson { param([string]$Text) ConvertTo-Json -InputObject $Text -Compress }
    function Get-TextRow {
        param([int]$Maximum)
        @(
            '+y"example"', '+y"a"', '+y"with inner space"', '+y"ISO 27001:2022"', '+y"path/with/slash.json"', '+y"caf\u00e9"',
            ('+y' + (ConvertTo-RowJson -Text ('x' * $Maximum))),
            '-y""', '-y" "', '-y" lead"', '-y"trail "', '-y"tab\there"', '-y"new\nline"', '-y"bell\u0007"', '-y"zero\u200bwidth"', '-y"private\ue000"',
            '-y"\u00a0lead"', '-y"trail\u00a0"', ('-y' + (ConvertTo-RowJson -Text ('x' * ($Maximum + 1)))),
            '-y5', '-ynull', '-ytrue', '-y[]', '-y{}'
        )
    }

    $groups = @(
        @{
            Group = 'backupProvider'; Control = 'source-provider-azure-backup'; Pointer = '/spec/source/backupProvider'; ErrorStart = 'spec.source.backupProvider must be one of'
            Row   = @(
                '+y"azure-backup"', '+y"azure-site-recovery"', '+y"mars"', '+y"mabs"', '+y"restic"', '+y"kopia"', '+y"velero"', '+y"pgbackrest"', '+y"walg"', '+y"azure-sql"', '+y"azure-cosmos-db"', '+y"azure-postgresql"', '+y"azure-mysql"',
                '+y"partner:contoso-backup"', '+y"partner:ab"', '+y"partner:a1"', '+y"partner:a-b-c-9"', ('+y' + (ConvertTo-RowJson -Text ('partner:' + $lowerId63))),
                '-y"Azure-Backup"', '-y"AZURE-BACKUP"', '-y"azure-backup "', '-y" azure-backup"', '-y"azure-backup\n"', '-y"azure_backup"', '-y"azure"', '-y"asr"',
                '-y"partner"', '-y"partner:"', '-y"partner:a"', '-y"partner:Contoso"', '-y"partner:1ab"', '-y"partner:-ab"', '-y"partner:ab_c"', '-y"partner:ab\n"',
                '-y"partner:ab "', '-y"Partner:ab"', '-y"partner:ab:cd"', '-y""', '-y" "', '-y5', '-ytrue', '-ynull', '-y[]', '-y{}', '-y["azure-backup"]',
                ('-y' + (ConvertTo-RowJson -Text ('partner:' + $lowerId64)))
            )
        }
        @{
            Group = 'backupPartner'; Control = 'source-backup-partner-deprecated'; Pointer = '/spec/source/backupPartner'; ErrorStart = 'spec.source.backupPartner must be a partner id'
            Row   = @(
                '+y"contoso-backup"', '+y"ab"', '+y"a1"', ('+y' + (ConvertTo-RowJson -Text $lowerId63)),
                '-y"Contoso-Backup"', '-y"a"', '-y"1ab"', '-y"ab_c"', '-y"ab\n"', '-y"ab "', '-y""', '-y"partner:ab"', '-y5', '-ytrue', '-ynull', '-y["ab"]', '-y{}',
                ('-y' + (ConvertTo-RowJson -Text $lowerId64))
            )
        }
        @{
            Group = 'restore.provider'; Control = 'restore-latest'; Pointer = '/spec/restore/provider'; ErrorStart = 'spec.restore.provider must be a module id'
            Row   = @(
                '+y"azure-backup-vm"', '+y"a"', '+y"0abc"', ('+y' + (ConvertTo-RowJson -Text $token64)),
                '-y"Azure"', '-y"-ab"', '-y"ab_c"', '-y"ab\n"', '-y""', '-y"partner:ab"', '-y5', '-ynull', '-ytrue', '-y[]', ('-y' + (ConvertTo-RowJson -Text $token65))
            )
        }
        @{
            Group = 'selection'; Control = 'restore-at'; Pointer = '/spec/restore/recoveryPoint/selection'; ErrorStart = 'spec.restore.recoveryPoint.selection must be'
            Row   = @('+y"at"', '+y"latest"', '-y"Latest"', '-y"AT"', '-y"latest "', '-y"at\n"', '-y"newest"', '-y""', '-y5', '-ynull', '-ytrue', '-y["latest"]')
        }
        @{
            Group = 'tierPreference'; Control = 'restore-latest'; Pointer = '/spec/restore/recoveryPoint/tierPreference'; ErrorStart = 'spec.restore.recoveryPoint.tierPreference must be'
            Row   = @('+y"snapshot"', '+y"vault"', '+y"any"', '-y"Snapshot"', '-y"VAULT"', '-y"vault "', '-y"archive"', '-y"snapshot-first"', '-y"snapshot-only"', '-y""', '-y5', '-ynull', '-y["any"]')
        }
        @{
            Group = 'at'; Control = 'restore-at'; Pointer = '/spec/restore/recoveryPoint/at'; ErrorStart = 'spec.restore.recoveryPoint.at must be an ISO 8601 instant'
            Row   = @(
                '+y"2026-10-21T02:00:00Z"', '+y"2026-10-21T02:00:00+00:00"', '+y"2026-10-21T02:00:00-08:00"', '+y"2026-10-21T02:00:00+05:30"', '+y"2026-10-21T02:00:00.5Z"',
                '+y"2026-10-21T02:00:00.1234567Z"', '+y"2028-02-29T12:00:00Z"', '+y"2026-12-31T23:59:59Z"', '+y"2026-01-01T00:00:00+14:00"', '+y"2026-01-01T00:00:00-12:00"',
                '-y"2026-10-21T02:00:00"', '-y"2026-10-21 02:00:00Z"', '-y"2026-10-21T02:00Z"', '-y"2026-10-21T02:00:00.12345678Z"', '-y"2026-10-21"', '-y"2026-13-01T00:00:00Z"',
                '-y"2026-00-10T00:00:00Z"', '-y"2026-10-00T00:00:00Z"', '-y"2026-10-32T00:00:00Z"', '-s"2026-10-21T24:00:00Z"', '-y"2026-10-21T02:60:00Z"', '-y"2026-10-21T02:00:60Z"',
                '-s"2026-10-21T02:00:00z"', '-y"2026-10-21t02:00:00Z"', '-s"2026-10-21T02:00:00+0000"', '-s"2026-10-21T02:00:00+00"', '-y"2026-10-21T02:00:00 Z"',
                '-y" 2026-10-21T02:00:00Z"', '-y"2026-10-21T02:00:00Z "', '-y"2026-10-21T02:00:00Z\n"', '-y"\u0662\u0660\u0662\u0666-10-21T02:00:00Z"', '-y"not a date"', '-y""',
                '-s"2026-10-21T02:00:00+24:00"', '-s"2026-10-21T02:00:00+00:60"', '-y1760000000', '-ytrue', '-ynull', '-y[]', '-y{}',
                '~y"2026-02-30T00:00:00Z"', '~y"2026-04-31T00:00:00Z"', '~y"2027-02-29T00:00:00Z"', '~s"2026-10-21T02:00:00+14:30"', '~s"2026-10-21T02:00:00-14:30"', '~s"2026-10-21T02:00:00+15:00"'
            )
        }
        @{
            Group = 'retentionDays'; Control = 'evidence'; Pointer = '/spec/evidence/retentionDays'; ErrorStart = 'spec.evidence.retentionDays must be an integer from 1 to 146000'
            Row   = @(
                '+y1', '+y365', '+y146000', '+y1.0', '+y146000.0', '-y0', '-y146001', '-y-1', '-y1.5', '-y146000.5', '-y"365"', '-ytrue', '-ynull', '-y[]', '-y{}', '-y""',
                '-j1e400', '-j99999999999999999999'
            )
        }
        @{
            Group = 'signing'; Control = 'evidence'; Pointer = '/spec/evidence/signing'; ErrorStart = 'spec.evidence.signing must be'
            Row   = @('+y"none"', '+y"sigstore"', '+y"cosign-keyvault"', '-y"gpg"', '-y"None"', '-y"SIGSTORE"', '-y"cosign"', '-y"cosign-keyvault "', '-y""', '-y5', '-ynull', '-ytrue', '-y["none"]')
        }
        @{
            Group = 'frequency'; Control = 'schedule-frequency'; Pointer = '/spec/schedule/frequency'; ErrorStart = 'spec.schedule.frequency must be'
            Row   = @('+y"weekly"', '+y"monthly"', '+y"quarterly"', '-y"daily"', '-y"Weekly"', '-y"weekly "', '-y"yearly"', '-y""', '-y5', '-ynull', '-y["weekly"]')
        }
        @{
            Group = 'cron'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/cron'; ErrorStart = 'spec.schedule.cron must be a five-field cron expression'
            Row   = @(
                '+y"0 3 * * 1"', '+y"*/15 * * * *"', '+y"0 0 1 1 *"', '+y"0,30 9-17 * * 1-5"', '+y"59 23 31 12 7"', '+y"0 0 * * 0"', '+y"5-10/2 * * * *"', '+y"00 03 * * 01"',
                '+y"* * * * *"', '+y"0 0 29 2 *"', '+y"0 0 */2 * *"', '+y"15,45 */6 * * 0,6"', '+y"0 12 1-15/7 * *"', '+y"0 0 * 1-12 *"', '+y"0 0 * * 0-7"', '+y"*/99 * * * *"',
                '+y"5-5 * * * *"', '+y"0-0 * * * *"', '+y"* 23-23 * * *"', '+y"* * 1-1 * *"', '+y"* * * 1-1 *"', '+y"* * * * 7-7"',
                '-y""', '-y" "', '-y"0 3 * *"', '-y"0 3 * * * *"', '-y" 0 3 * * 1"', '-y"0 3 * * 1 "', '-y"0  3 * * 1"', '-y"0\t3 * * 1"', '-y"60 * * * *"', '-y"* 24 * * *"',
                '-y"* * 0 * *"', '-y"* * 32 * *"', '-y"* * * 0 *"', '-y"* * * 13 *"', '-y"* * * * 8"', '-y"*/0 * * * *"', '-y"*/ * * * *"', '-y"1- * * * *"', '-y"-1 * * * *"',
                '-y"1,,2 * * * *"', '-y",1 * * * *"', '-y"1, * * * *"', '-y"0 3 * * MON"', '-y"0 3 * * mon"', '-y"0 0 * JAN *"', '-y"@daily"', '-y"0 3 * * 1\n"',
                '-y"0 \u0663 * * 1"', '-y"5/15 * * * *"', '-y"*/15/2 * * * *"', '-y"1-2-3 * * * *"', '-y"? * * * *"', '-y"L * * * *"', '-y"0 0 * * 1#2"', '-y"0 0 * * 1W"',
                '-y"*/100 * * * *"', '-y"*/-5 * * * *"', '-y"+5 * * * *"', '-y"005 * * * *"', '-y"0 3 * * 1,"', '-y"0-0-0 * * * *"', '-y"0 3 * * 1 UTC"', '-y"TZ=UTC 0 3 * * 1"',
                '-y"0 3 * * *\u00a0"', '-y"0 3\u00a0* * 1"', '-y5', '-ynull', '-ytrue', '-y[]', '-y{}',
                '~y"5-3 * * * *"', '~y"0 23-1 * * *"', '~y"* * * * 7-0"',
                '~y"0 1,23-1 * * *"', '~y"0 5-3,9 * * *"', '~y"* * * * 0,7-0"', '~y"1,5-3,7 * * * *"', '~y"* * 5-3 * *"', '~y"* * * 12-1 *"', '~y"5-3/2 * * * *"'
            )
        }
        @{
            Group = 'blackout start'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/blackoutWindows/0/start'; ErrorStart = 'spec.schedule.blackoutWindows[0].start must be an ISO 8601 instant'
            Row   = @(
                '+y"2026-12-24T00:00:00Z"', '+y"2026-12-24T00:00:00-08:00"', '+y"2026-12-25T23:59:59Z"', '+y"2026-12-24T00:00:00.5Z"',
                '-y"2026-12-24T00:00:00"', '-y"2026-12-24"', '-y"2026-12-24 00:00:00Z"', '-y"soon"', '-y""', '-y5', '-ynull', '-ytrue', '-y[]', '~y"2026-02-30T00:00:00Z"'
            )
        }
        @{
            Group = 'blackout end'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/blackoutWindows/0/end'; ErrorStart = 'spec.schedule.blackoutWindows[0].end must be an ISO 8601 instant'
            Row   = @(
                '+y"2026-12-26T00:00:00Z"', '+y"2026-12-26T00:00:00+00:00"', '+y"2026-12-26T09:00:00-08:00"',
                '-y"2026-12-26T00:00:00"', '-y"2026-12-26"', '-y"later"', '-y""', '-y5', '-ynull', '-ytrue', '-y[]'
            )
        }
        @{
            Group = 'blackout order'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/blackoutWindows/0/end'; ErrorStart = 'spec.schedule.blackoutWindows[0].end must be later than its start'
            Row   = @(
                '+y"2026-12-24T00:00:00.0000001Z"', '+y"2026-12-24T00:00:01Z"', '+y"2026-12-24T09:00:01+09:00"',
                '~y"2026-12-24T00:00:00Z"', '~y"2026-12-23T23:59:59Z"', '~y"2026-12-24T00:00:00.0000000Z"', '~y"2026-12-24T09:00:00+09:00"', '~y"2026-12-23T00:00:00Z"',
                '~y"2026-12-23T16:00:00-08:00"', '~y"2026-12-23T15:59:59-08:00"'
            )
        }
        @{
            Group = 'budgetUsd'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/budgetUsd'
            ErrorStart = 'spec.schedule.budgetUsd must be a number greater than 0 (a monthly ceiling in USD for the schedule).'
            Row   = @(
                '+y250', '+y250.0', '+y0.01', '+y1250.5', '+y1e2', '+y1.5e3', '+y0.000001', '+j99999999999999999999',
                '-y0', '-y0.0', '-j-0.0', '-y-5', '-y-0.01', '-y"250"', '-y"0"', '-ytrue', '-ynull', '-y[250]', '-y{}', '-y""', '-j1e400', '-j-1e400'
            )
        }
        @{
            Group = 'ttlMinutes'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/ttlMinutes'
            ErrorStart = 'spec.schedule.ttlMinutes must be an integer from 30 to 1440 (minutes; default 480).'
            Row   = @(
                '+y30', '+y60', '+y480', '+y1440', '+y480.0', '+j4.8e2',
                '-y29', '-y1441', '-y29.9', '-y90.5', '-y30.5', '-y0', '-y-30', '-y10', '-y1440.0001', '-y"480"', '-ytrue', '-ynull', '-y[480]', '-y{}', '-y""', '-j1e400', '-j99999999999999999999'
            )
        }
        @{
            Group = 'scenario.id'; Control = 'scenario'; Pointer = '/spec/scenario/id'; ErrorStart = 'spec.scenario.id must be a scenario id'
            Row   = @(
                '+y"example-scenario"', '+y"ab"', ('+y' + (ConvertTo-RowJson -Text $lowerId63)),
                '-y"Example-Scenario"', '-y"a"', '-y"1ab"', '-y"ab_c"', '-y"ab\n"', '-y""', '-y5', '-ynull', '-y["ab"]', ('-y' + (ConvertTo-RowJson -Text $lowerId64))
            )
        }
        @{
            Group = 'testPack id'; Control = 'validation-entries'; Pointer = '/spec/validation/testPacks/0/id'; ErrorStart = 'spec.validation.testPacks[0].id must be a pack id'
            Row   = @('+y"example-pack"', '+y"ab"', '-y"Pack"', '-y"a"', '-y"1pack"', '-y"pack@1.0.0"', '-y""', '-y5', '-ynull', '-ytrue')
        }
        @{
            Group = 'testPack version'; Control = 'validation-entries'; Pointer = '/spec/validation/testPacks/0/version'; ErrorStart = 'spec.validation.testPacks[0].version must be'
            Row   = @(
                '+y"1"', '+y"1.0.0"', '+y"v1-beta.2"', '+y"A"', '+y"1.2.3-rc.1"', ('+y' + (ConvertTo-RowJson -Text ('1' * 32))),
                '-y""', '-y"1_0"', '-y"1 0"', '-y"1.0\n"', '-y"1+build"', '-y"1.0.0@x"', '-y5', '-ynull', ('-y' + (ConvertTo-RowJson -Text ('1' * 33)))
            )
        }
        @{ Group = 'blueprint.name'; Control = 'recovery-blueprint'; Pointer = '/spec/recovery/blueprint/name'; ErrorStart = 'spec.recovery.blueprint.name must be'; Row = (Get-TextRow -Maximum 128) }
        @{ Group = 'blueprint.path'; Control = 'recovery-blueprint'; Pointer = '/spec/recovery/blueprint/path'; ErrorStart = 'spec.recovery.blueprint.path must be'; Row = (Get-TextRow -Maximum 260) }
        @{ Group = 'ledger.name'; Control = 'evidence'; Pointer = '/spec/evidence/ledger/name'; ErrorStart = 'spec.evidence.ledger.name must be'; Row = (Get-TextRow -Maximum 128) }
        @{ Group = 'ledger.collectionId'; Control = 'evidence'; Pointer = '/spec/evidence/ledger/collectionId'; ErrorStart = 'spec.evidence.ledger.collectionId must be'; Row = (Get-TextRow -Maximum 128) }
        @{ Group = 'frameworks item'; Control = 'evidence'; Pointer = '/spec/evidence/frameworks/0'; ErrorStart = 'spec.evidence.frameworks[0] must be'; Row = (Get-TextRow -Maximum 64) }
        @{ Group = 'blackout reason'; Control = 'schedule-cron-full'; Pointer = '/spec/schedule/blackoutWindows/0/reason'; ErrorStart = 'spec.schedule.blackoutWindows[0].reason must be'; Row = (Get-TextRow -Maximum 256) }
    )

    $script:ValueCases = @(foreach ($group in $groups) {
            foreach ($row in $group.Row) {
                $kind = $row.Substring(0, 1)
                $shown = $row.Substring(2)
                if ($shown.Length -gt 48) { $shown = $shown.Substring(0, 45) + '...' }
                @{
                    Group       = $group.Group
                    Control     = $group.Control
                    Pointer     = $group.Pointer
                    ErrorStart  = $group.ErrorStart
                    ValueJson   = $row.Substring(2)
                    Valid       = [string]::Equals($kind, '+', [System.StringComparison]::Ordinal)
                    SchemaValid = (-not [string]::Equals($kind, '-', [System.StringComparison]::Ordinal))
                    Representation = $(switch ($row.Substring(1, 1)) { 'y' { @('object', 'hashtable', 'yaml') } 'j' { @('object', 'hashtable') } default { @('yaml') } })
                    Shown       = $shown
                }
            }
        })

    # The closed objects of the added sections, as the JSON pointer of one in the valid fixture all-sections and its path in a message.
    $script:ClosedCases = @(
        @{ Pointer = '/spec/restore'; Path = 'spec.restore' }
        @{ Pointer = '/spec/restore/recoveryPoint'; Path = 'spec.restore.recoveryPoint' }
        @{ Pointer = '/spec/validation/testPacks/0'; Path = 'spec.validation.testPacks[0]' }
        @{ Pointer = '/spec/recovery'; Path = 'spec.recovery' }
        @{ Pointer = '/spec/recovery/blueprint'; Path = 'spec.recovery.blueprint' }
        @{ Pointer = '/spec/evidence'; Path = 'spec.evidence' }
        @{ Pointer = '/spec/evidence/ledger'; Path = 'spec.evidence.ledger' }
        @{ Pointer = '/spec/schedule'; Path = 'spec.schedule' }
        @{ Pointer = '/spec/schedule/blackoutWindows/0'; Path = 'spec.schedule.blackoutWindows[0]' }
        @{ Pointer = '/spec/scenario'; Path = 'spec.scenario' }
    )

    # The objects that stay open: nothing that a manifest carries there today is refused, and nothing warns.
    $script:OpenCases = @(
        @{ Pointer = ''; Name = 'the root of the manifest' }
        @{ Pointer = '/metadata'; Name = 'metadata' }
        @{ Pointer = '/spec'; Name = 'spec' }
        @{ Pointer = '/spec/source'; Name = 'spec.source' }
        @{ Pointer = '/spec/validation'; Name = 'spec.validation' }
        @{ Pointer = '/spec/restore/options'; Name = 'spec.restore.options' }
        @{ Pointer = '/spec/evidence/export'; Name = 'spec.evidence.export' }
    )

    # The combinations of the entry fields: the module and the standalone entry schema have to say the same.
    $script:EntryCases = @(foreach ($enabled in @('true', 'false', '"true"', 'null', 'absent')) {
            foreach ($mode in @('"gate"', '"advisory"', '"Gate"', '1', 'absent')) {
                foreach ($required in @('true', 'false', '"true"', 'absent')) {
                    @{ Enabled = $enabled; Mode = $mode; Required = $required; Shown = ('enabled {0}, mode {1}, required {2}' -f $enabled, $mode, $required) }
                }
            }
        })

    $script:ProfileCases = @(foreach ($file in @(Get-ChildItem -LiteralPath $scanProfiles -Filter '*.json' -File | Sort-Object -Property Name)) {
            @{ Label = $file.Name; Path = $file.FullName }
        })

    # Keys of the maps spec.validation.integrity and .functional. ConvertFrom-Json cannot read an empty property name into a PSCustomObject.
    $script:KeyCases = @(foreach ($row in @(
                @{ Shown = 'a'; Key = 'a'; Valid = $true }
                @{ Shown = '0a'; Key = '0a'; Valid = $true }
                @{ Shown = 'abc-def'; Key = 'abc-def'; Valid = $true }
                @{ Shown = 'a-'; Key = 'a-'; Valid = $true }
                @{ Shown = '64 characters'; Key = ('a' * 64); Valid = $true }
                @{ Shown = 'A'; Key = 'A'; Valid = $false }
                @{ Shown = '-a'; Key = '-a'; Valid = $false }
                @{ Shown = 'a_b'; Key = 'a_b'; Valid = $false }
                @{ Shown = 'an empty key'; Key = ''; Valid = $false; Forms = @('hashtable', 'yaml') }
                @{ Shown = 'a b'; Key = 'a b'; Valid = $false }
                @{ Shown = '65 characters'; Key = ('a' * 65); Valid = $false }
                @{ Shown = 'a, a newline'; Key = "a`n"; Valid = $false }
                @{ Shown = 'a letter with an accent'; Key = ([string][char]0xE9); Valid = $false }
            )) {
            if (-not $row.ContainsKey('Forms')) { $row['Forms'] = @('object', 'hashtable', 'yaml') }
            $row
        })

    # Inputs that must never make the validator throw: objects whose reading fails, cycles, deep nesting and members of the wrong kinds.
    $throwingProperty = [pscustomobject]@{}
    Add-Member -InputObject $throwingProperty -MemberType ScriptProperty -Name 'spec' -Value { throw 'boom' }
    $cycleThroughSpec = @{}
    $cycleThroughSpec['spec'] = $cycleThroughSpec
    $cycleThroughRestore = @{}
    $cycleThroughRestore['spec'] = @{ restore = $cycleThroughRestore }
    $deepMember = @{}
    for ($depth = 0; $depth -lt 3000; $depth++) { $deepMember = @{ next = $deepMember } }
    $nullSpec = [System.Collections.Generic.Dictionary[string, object]]::new()
    $nullSpec['spec'] = $null
    $script:HostileCases = @(
        @{ Name = 'a property that throws when it is read'; Value = $throwingProperty }
        @{ Name = 'a hashtable with an integer key'; Value = @{ 1 = 'a'; spec = @{ source = @{ backupProvider = 'azure-backup' } } } }
        @{ Name = 'a cycle through spec'; Value = $cycleThroughSpec }
        @{ Name = 'a cycle through restore'; Value = $cycleThroughRestore }
        @{ Name = 'a deeply nested open member'; Value = @{ spec = @{ futureSection = $deepMember } } }
        @{ Name = 'a dictionary with a null spec'; Value = $nullSpec }
        @{ Name = 'a PSObject around a string'; Value = [psobject]'text' }
        @{ Name = 'a directory object'; Value = (Get-Item -LiteralPath $PSScriptRoot) }
        @{ Name = 'a type'; Value = [string] }
        @{ Name = 'sections that are numbers, dates and a GUID'; Value = @{ spec = @{ source = 5; restore = [datetime]'2026-01-01'; evidence = 1.5; schedule = [guid]::Empty; scenario = $true } } }
        @{
            Name  = 'restore members of the wrong kinds'
            Value = @{ spec = @{ restore = @{ provider = [datetime]'2026-01-01'; options = 5; recoveryPoint = @{ selection = @(1); tierPreference = @{}; at = [guid]::Empty } } } }
        }
        @{
            Name  = 'schedule members of the wrong kinds'
            Value = @{ spec = @{ schedule = @{ frequency = [datetime]'2026-01-01'; cron = 5; blackoutWindows = @($null, 5, @{ start = [guid]::Empty }); budgetUsd = [datetime]'2026-01-01'; ttlMinutes = 'x' } } }
        }
        @{
            Name  = 'validation members of the wrong kinds'
            Value = @{ spec = @{ validation = @{ integrity = @{ 'a' = @{ enabled = @(1); mode = @{}; required = 'x'; options = 5 } }; functional = 5; testPacks = @($null, @{ id = 5; version = @() }, @(1)) } } }
        }
    )

    # How many problems of one kind a manifest has, and what the list of that kind holds then: the first 100, and a closing message when
    # some are left out. Each list is cut on its own, so a manifest with only warnings stays valid however many it has.
    $script:CapRows = @(
        @{ Found = 99; Listed = 99; Cut = $false; Ending = 'with no closing message' }
        @{ Found = 100; Listed = 100; Cut = $false; Ending = 'with no closing message' }
        @{ Found = 101; Listed = 100; Cut = $true; Ending = 'with the closing message' }
        @{ Found = 150; Listed = 100; Cut = $true; Ending = 'with the closing message' }
    )

    # 101 extension keys (101 warnings) next to one real error, with the error found in a section read before restore, in restore itself
    # and in a section read after it: the error is listed once, and the 101 warnings are cut to 100 and the closing warning.
    $script:MixedRows = @(
        @{ Where = 'a section that is read before restore'; Unknown = 0; Section = @{ source = @{} }; Problem = "Manifest source needs 'backupProvider' (or the deprecated 'backupPartner')." }
        @{ Where = 'restore itself'; Unknown = 1; Section = @{}; Problem = "spec.restore has the unknown key 'bad-001'." }
        @{ Where = 'a section that is read after restore'; Unknown = 0; Section = @{ scenario = @{} }; Problem = 'spec.scenario.id is required.' }
    )

    # An exception that is thrown after the problems of restore are listed counts as one more problem of the list.
    $script:ThrownRows = @(
        @{ Unknown = 99; Entries = 100; Last = '^The manifest could not be checked \(' }
        @{ Unknown = 100; Entries = 101; Last = '^More than 100 problems: the rest are not listed\.$' }
        @{ Unknown = 150; Entries = 101; Last = '^More than 100 problems: the rest are not listed\.$' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'manifests'
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ManifestExtension.psm1'
    $script:SchemaRelative = 'src/manifests/schema/manifest-extension.schema.json'
    $script:EntrySchemaRelative = 'src/manifests/schema/stage-module-entry.schema.json'
    $script:IdPrefix = 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/'
    $script:ReadmePath = Join-Path $script:RepoRoot 'src' 'manifests' 'README.md'

    . (Join-Path $script:FixtureRoot 'FixtureTools.ps1')
    . (Join-Path $script:FixtureRoot 'Get-ReadmeManifestExample.ps1')
    Import-Module powershell-yaml -ErrorAction Stop
    Import-Module $script:ModulePath -Force -ErrorAction Stop

    $script:TextCache = @{}
    $script:VerdictCache = @{}

    function Get-RepoText {
        param([Parameter(Mandatory)][string]$Relative)
        if (-not $script:TextCache.ContainsKey($Relative)) { $script:TextCache[$Relative] = Get-Content -LiteralPath (Join-Path $script:RepoRoot $Relative) -Raw -ErrorAction Stop }
        $script:TextCache[$Relative]
    }

    function Get-FixtureText {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Name)
        Get-Content -LiteralPath (Join-Path $script:FixtureRoot $Kind ($Name + '.json')) -Raw -ErrorAction Stop
    }

    # Test-Json takes the schema as text. A path, or text it cannot parse, makes it say True for every instance.
    function Get-SchemaVerdict {
        param([Parameter(Mandatory)][string]$Json, [string]$SchemaText = (Get-RepoText -Relative $script:SchemaRelative))
        $isValid = $Json | Test-Json -Schema $SchemaText -ErrorAction SilentlyContinue -ErrorVariable problems
        [pscustomobject]@{ IsValid = [bool]$isValid; Messages = @($problems | ForEach-Object { $_.Exception.Message }) }
    }

    # The three kinds of parsed manifest that a caller can hold: what ConvertFrom-Json gives (a PSCustomObject, a date read as a DateTime),
    # the same as a Hashtable, and the document of the YAML reader (strings stay strings, numbers follow the reader's own rules).
    function ConvertFrom-ManifestText {
        param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][ValidateSet('object', 'hashtable', 'yaml')][string]$As)
        switch ($As) {
            'object' { ConvertFrom-Json -InputObject $Json -Depth 50 }
            'hashtable' { ConvertFrom-Json -InputObject $Json -Depth 50 -AsHashtable }
            'yaml' { ConvertFrom-Yaml -Yaml $Json }
        }
    }

    function Get-VariantText {
        param([Parameter(Mandatory)][string]$Control, [Parameter(Mandatory)][hashtable[]]$Operation)
        Edit-JsonText -Json (Get-FixtureText -Kind 'valid' -Name $Control) -Operation $Operation
    }

    function Test-ManifestText {
        param([Parameter(Mandatory)][string]$Json, [string]$As = 'object')
        Test-ManifestExtension -Manifest (ConvertFrom-ManifestText -Json $Json -As $As)
    }

    function Get-Rule {
        & (Get-Module ManifestExtension) { $script:ExtensionRule }
    }

    function Get-SchemaTree {
        param([string]$Relative = $script:SchemaRelative)
        ConvertFrom-Json -InputObject (Get-RepoText -Relative $Relative) -AsHashtable -Depth 50
    }

    function Get-SchemaReference {
        param([AllowNull()]$Node)
        if ($Node -is [System.Collections.IDictionary]) {
            foreach ($key in @($Node.Keys)) {
                if ([string]::Equals([string]$key, '$ref', [System.StringComparison]::Ordinal)) { [string]$Node[$key] }
                Get-SchemaReference -Node $Node[$key]
            }
        }
        elseif ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string]) {
            foreach ($item in $Node) { Get-SchemaReference -Node $item }
        }
    }

    # A manifest as nested Dictionary<string,object> and List<object>: a container that neither ConvertFrom-Json nor the YAML reader makes.
    function ConvertTo-DictionaryTree {
        param([AllowNull()]$Node, [switch]$Ordered)
        if ($Node -is [System.Collections.IDictionary]) {
            $copy = if ($Ordered) { [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal) } else { [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal) }
            foreach ($key in @($Node.Keys)) { $copy[[string]$key] = ConvertTo-DictionaryTree -Node $Node[$key] -Ordered:$Ordered }
            return $copy
        }
        if ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string]) {
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Node) { $list.Add((ConvertTo-DictionaryTree -Node $item -Ordered:$Ordered)) }
            return , $list
        }
        $Node
    }

    function Get-ResultLine {
        param([Parameter(Mandatory)]$Result)
        'valid={0}|errors={1}|warnings={2}' -f $Result.valid, (@($Result.errors) -join '~'), (@($Result.warnings) -join '~')
    }

    # The fixtures (valid and invalid) as { Name; Json } for a test that runs all of them.
    function Get-AllFixture {
        foreach ($kind in @('valid', 'invalid')) {
            foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot $kind) -Filter '*.json' -File | Sort-Object -Property Name)) {
                [pscustomobject]@{ Name = ('{0}/{1}' -f $kind, $file.Name); Json = (Get-Content -LiteralPath $file.FullName -Raw) }
            }
        }
    }

    # A manifest whose spec.restore has a good provider, Unknown keys that the section does not have (an error each, bad-001 to bad-NNN)
    # and Extension keys that start x- (a warning each, x-note-001 to x-note-NNN), and the sections of Section next to it.
    function Get-CappedManifest {
        param([int]$Unknown = 0, [int]$Extension = 0, [System.Collections.IDictionary]$Section = @{})
        $restore = [ordered]@{ provider = 'azure-backup-vm' }
        for ($number = 1; $number -le $Unknown; $number++) { $restore['bad-' + $number.ToString('000', [System.Globalization.CultureInfo]::InvariantCulture)] = 'free text' }
        for ($number = 1; $number -le $Extension; $number++) { $restore['x-note-' + $number.ToString('000', [System.Globalization.CultureInfo]::InvariantCulture)] = 'free text' }
        $spec = [ordered]@{ restore = $restore }
        foreach ($name in $Section.Keys) { $spec[$name] = $Section[$name] }
        [ordered]@{ spec = $spec }
    }

    # What differs between two lists of messages, as the text that a failed test prints: an empty string when they are the same.
    function Compare-MessageList {
        param([string[]]$Actual, [string[]]$Expected)
        if ($Actual.Count -ne $Expected.Count) { return ('{0} entries, expected {1}' -f $Actual.Count, $Expected.Count) }
        for ($index = 0; $index -lt $Expected.Count; $index++) {
            if (-not [string]::Equals($Actual[$index], $Expected[$index], [System.StringComparison]::Ordinal)) {
                return ('entry {0} is "{1}", expected "{2}"' -f $index, $Actual[$index], $Expected[$index])
            }
        }
        ''
    }

    # A hashtable whose Keys throw when the validator reads them, to make it fail in the middle of a manifest.
    function Initialize-ThrowingMap {
        if (-not ('ManifestExtensionTestThrowingMap' -as [type])) {
            Add-Type -TypeDefinition 'public class ManifestExtensionTestThrowingMap : System.Collections.Hashtable { public override System.Collections.ICollection Keys { get { throw new System.InvalidOperationException("secret-looking-text"); } } }'
        }
    }
}

AfterAll {
    Remove-Module ManifestExtension -Force -ErrorAction SilentlyContinue
}

Describe 'Schema file' {

    It 'exists, parses, names draft 2020-12 and describes an object' {
        $document = Get-RepoText -Relative $script:SchemaRelative | ConvertFrom-Json -Depth 50 -ErrorAction Stop
        $document.'$schema' | Should -Be 'https://json-schema.org/draft/2020-12/schema'
        $document.type | Should -Be 'object'
    }

    It '$id is the raw repository form of its own path' {
        $document = Get-RepoText -Relative $script:SchemaRelative | ConvertFrom-Json -Depth 50
        [string]::Equals([string]$document.'$id', ($script:IdPrefix + $script:SchemaRelative), [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'is read by Test-Json and applies its rules (an unreadable schema would accept anything)' {
        $verdict = Get-SchemaVerdict -Json '[]'
        $verdict.Messages | Should -Not -Contain 'Cannot parse the JSON schema.'
        $verdict.IsValid | Should -BeFalse -Because 'the root is an object, so an array is refused'
        (Get-SchemaVerdict -Json '{"spec":{"scenario":{}}}').IsValid | Should -BeFalse -Because 'a scenario without an id is refused, so the rules below the root are read'
    }

    It 'is self-contained: every $ref is a definition of the same file and every definition is used' {
        $tree = Get-SchemaTree
        $references = @(Get-SchemaReference -Node $tree)
        $definitions = @($tree['$defs'].Keys)
        $broken = foreach ($reference in $references) {
            $target = [regex]::Match($reference, '\A#/\$defs/([A-Za-z0-9]+)\z')
            if (-not $target.Success -or $target.Groups[1].Value -cnotin $definitions) { $reference }
        }
        @($broken) | Should -BeNullOrEmpty -Because 'a $ref to another file is not resolved'
        $unused = foreach ($definition in $definitions) { if (('#/$defs/' + $definition) -cnotin $references) { $definition } }
        @($unused) | Should -BeNullOrEmpty
    }

    It 'is open at the root, at spec, at spec.source and at spec.validation, so a manifest that validates today still does' {
        $tree = Get-SchemaTree
        $tree.ContainsKey('additionalProperties') | Should -BeFalse
        foreach ($name in @('spec', 'source', 'validation')) {
            $tree['$defs'][$name].ContainsKey('additionalProperties') | Should -BeFalse -Because $name
            $tree['$defs'][$name].ContainsKey('unevaluatedProperties') | Should -BeFalse -Because $name
        }
    }

    It 'closes every added section and lets a key that starts x- through' {
        $tree = Get-SchemaTree
        foreach ($name in @('restore', 'recoveryPoint', 'testPack', 'recovery', 'blueprint', 'evidence', 'ledger', 'schedule', 'blackoutWindow', 'scenario')) {
            $tree['$defs'][$name]['additionalProperties'] | Should -BeFalse -Because $name
            @($tree['$defs'][$name]['patternProperties'].Keys) | Should -Contain '^x-' -Because $name
        }
        $tree['$defs']['entry']['additionalProperties'] | Should -BeFalse
        $tree['$defs']['entry'].ContainsKey('patternProperties') | Should -BeFalse -Because 'the entry is a copy of the stage-descriptor contract entry schema, which has no x- keys'
    }

    It 'gives every member of the added sections a description' {
        $tree = Get-SchemaTree
        $missing = foreach ($name in @('source', 'restore', 'recoveryPoint', 'validation', 'testPack', 'recovery', 'blueprint', 'evidence', 'ledger', 'schedule', 'blackoutWindow', 'scenario')) {
            foreach ($member in @($tree['$defs'][$name]['properties'].Keys)) {
                $description = $tree['$defs'][$name]['properties'][$member]['description']
                if ($description -isnot [string] -or $description.Length -lt 12) { '{0}.{1}' -f $name, $member }
            }
        }
        @($missing) | Should -BeNullOrEmpty
    }

    It 'says in the descriptions what the manifest-extension contract asks for' {
        $tree = Get-SchemaTree
        $schedule = $tree['$defs']['schedule']['properties']
        $schedule['budgetUsd']['description'] | Should -Match 'monthly ceiling in USD'
        $schedule['budgetUsd']['description'] | Should -Match 'no per-drill cap'
        $schedule['ttlMinutes']['description'] | Should -Match 'time to live in minutes'
        $schedule['ttlMinutes']['description'] | Should -Match '30 to 1440'
        $schedule['ttlMinutes']['description'] | Should -Match 'default 480'
        $schedule['cron']['description'] | Should -Match 'five-field'
        $schedule['cron']['description'] | Should -Match 'UTC'
        $schedule['cron']['description'] | Should -Match 'no timeZone'
        $schedule['frequency']['description'] | Should -Match 'spec\.validation\.schedule'
        $recoveryPoint = $tree['$defs']['recoveryPoint']['properties']
        $recoveryPoint['tierPreference']['description'] | Should -Match "default 'snapshot'"
        $recoveryPoint['selection']['description'] | Should -Match "default 'latest'"
        $recoveryPoint['at']['description'] | Should -Match "required when selection is 'at'"
        $evidence = $tree['$defs']['evidence']['properties']
        $evidence['signing']['description'] | Should -Match "default 'none'"
        $evidence['retentionDays']['description'] | Should -Match '1 to 146000'
        $tree['$defs']['source']['properties']['backupPartner']['description'] | Should -Match 'deprecated'
        $tree['$defs']['testPack']['description'] | Should -Match 'string form'
    }

    It 'gives the defaults that the descriptions name' {
        $tree = Get-SchemaTree
        $tree['$defs']['recoveryPoint']['properties']['tierPreference']['default'] | Should -BeExactly 'snapshot'
        $tree['$defs']['recoveryPoint']['properties']['selection']['default'] | Should -BeExactly 'latest'
        $tree['$defs']['evidence']['properties']['signing']['default'] | Should -BeExactly 'none'
        $tree['$defs']['schedule']['properties']['ttlMinutes']['default'] | Should -Be 480
    }
}

Describe 'The module' {

    It 'exports Test-ManifestExtension and nothing else' {
        $module = Get-Module ManifestExtension
        (@($module.ExportedFunctions.Keys) -join '|') | Should -BeExactly 'Test-ManifestExtension'
        @($module.ExportedCmdlets.Keys) | Should -BeNullOrEmpty
        @($module.ExportedVariables.Keys) | Should -BeNullOrEmpty
        @($module.ExportedAliases.Keys) | Should -BeNullOrEmpty
    }

    It 'takes one mandatory parameter, Manifest' {
        $command = Get-Command -Module ManifestExtension -Name Test-ManifestExtension
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        ($own -join '|') | Should -BeExactly 'Manifest'
        @($command.Parameters['Manifest'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
    }

    It 'returns valid, errors and warnings, and the two lists are string arrays that are never null' {
        $result = Test-ManifestExtension -Manifest ([pscustomobject]@{})
        (@($result.PSObject.Properties.Name) -join '|') | Should -BeExactly 'valid|errors|warnings'
        $result.valid | Should -BeOfType [bool]
        $result.valid | Should -BeTrue
        ($result.errors -is [string[]]) | Should -BeTrue
        ($result.warnings -is [string[]]) | Should -BeTrue
        $result.errors.Count | Should -Be 0
        $result.warnings.Count | Should -Be 0
        $broken = Test-ManifestExtension -Manifest ([pscustomobject]@{ spec = 5 })
        ($broken.errors -is [string[]]) | Should -BeTrue
        $broken.warnings.Count | Should -Be 0
    }

    It 'is pure: no file, network, process, registry, Azure, YAML or JSON-schema call in its code' {
        $text = Get-Content -LiteralPath $script:ModulePath -Raw
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $code = (@($tokens | Where-Object { $_.Kind -ne [System.Management.Automation.Language.TokenKind]::Comment } | ForEach-Object { $_.Text }) -join ' ')
        foreach ($forbidden in @('Write-Host', 'Invoke-Expression', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Get-Content', 'Set-Content', 'Out-File', 'Import-Module', 'Test-Json',
                'ConvertFrom-Yaml', 'ConvertFrom-Json', 'ConvertTo-Json', 'Get-Date', '\[System\.IO\.File\]', '\[datetime\]::(Now|UtcNow)', '\[DateTimeOffset\]::(Now|UtcNow)', '\baz\b', 'Get-Az', 'HKLM:', 'Get-Random', 'Start-Sleep')) {
            $code | Should -Not -Match $forbidden -Because ('the validator must not use ' + $forbidden)
        }
    }

    It 'has no empty catch block and no Write-Host, and sets strict mode' {
        $text = Get-Content -LiteralPath $script:ModulePath -Raw
        $text | Should -Not -Match 'catch\s*\{\s*\}'
        $text | Should -Match 'Set-StrictMode -Version Latest'
    }

    It 'reads every constant of its rule table: a constant that no code reads is a second copy of a fact, and it drifts' {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput((Get-Content -LiteralPath $script:ModulePath -Raw), [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $read = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.MemberExpressionAst] -and
                    $node.Expression -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    [string]::Equals($node.Expression.VariablePath.UserPath, 'script:ExtensionRule', [System.StringComparison]::OrdinalIgnoreCase) -and
                    $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]
                }, $true) | ForEach-Object { [string]$_.Member.Value })
        $read.Count | Should -BeGreaterThan 0
        @((Get-Rule).Keys | Where-Object { $_ -cnotin $read }) | Should -BeNullOrEmpty
    }

    It 'says the messages that the plan names, word for word' {
        $neither = Test-ManifestExtension -Manifest @{ spec = @{ source = @{ production = 'prod-example-rg' } } }
        @($neither.errors) | Should -HaveCount 1
        $neither.errors[0] | Should -BeExactly "Manifest source needs 'backupProvider' (or the deprecated 'backupPartner')."
        $partner = Test-ManifestExtension -Manifest @{ spec = @{ source = @{ backupPartner = 'contoso-backup' } } }
        $partner.valid | Should -BeTrue
        @($partner.warnings) | Should -HaveCount 1
        $partner.warnings[0] | Should -BeExactly "'backupPartner' is deprecated, use 'backupProvider'"
        $budget = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; budgetUsd = 0 } } }
        @($budget.errors) | Should -HaveCount 1
        $budget.errors[0] | Should -BeExactly 'spec.schedule.budgetUsd must be a number greater than 0 (a monthly ceiling in USD for the schedule).'
        $ttl = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; ttlMinutes = 10 } } }
        @($ttl.errors) | Should -HaveCount 1
        $ttl.errors[0] | Should -BeExactly 'spec.schedule.ttlMinutes must be an integer from 30 to 1440 (minutes; default 480).'
    }
}

Describe 'Schema and module keep the same constants' {

    It 'has the nine native backup providers and the partner form, in both' {
        $rule = Get-Rule
        $tree = Get-SchemaTree
        $expected = @('azure-backup', 'azure-site-recovery', 'mars', 'mabs', 'restic', 'kopia', 'velero', 'pgbackrest', 'walg', 'azure-sql', 'azure-cosmos-db', 'azure-postgresql', 'azure-mysql')
        ($rule.BackupProviders -join '|') | Should -BeExactly ($expected -join '|')
        $branches = @($tree['$defs']['backupProvider']['anyOf'])
        ($branches[0]['enum'] -join '|') | Should -BeExactly ($expected -join '|')
        $branches[1]['pattern'] | Should -BeExactly ('^' + $rule.PartnerPrefix + $rule.LowerIdPattern.Substring(1))
    }

    It 'has the same patterns of an id, a module id, a pack version and an instant' {
        $rule = Get-Rule
        $tree = Get-SchemaTree
        $tree['$defs']['lowerId']['pattern'] | Should -BeExactly $rule.LowerIdPattern
        $tree['$defs']['token']['pattern'] | Should -BeExactly $rule.TokenPattern
        $tree['$defs']['instant']['pattern'] | Should -BeExactly $rule.InstantPattern
        $tree['$defs']['text']['pattern'] | Should -BeExactly $rule.TextPattern
        $tree['$defs']['testPack']['properties']['version']['pattern'] | Should -BeExactly $rule.PackVersionPattern
    }

    It 'has the same words and bounds for restore, evidence and schedule' {
        $rule = Get-Rule
        $tree = Get-SchemaTree
        $recoveryPoint = $tree['$defs']['recoveryPoint']['properties']
        ($recoveryPoint['selection']['enum'] -join '|') | Should -BeExactly ($rule.Selections -join '|')
        $recoveryPoint['selection']['default'] | Should -BeExactly $rule.DefaultSelection
        ($recoveryPoint['tierPreference']['enum'] -join '|') | Should -BeExactly ($rule.TierPreferences -join '|')
        $recoveryPoint['tierPreference']['default'] | Should -BeExactly $rule.DefaultTierPreference
        $evidence = $tree['$defs']['evidence']['properties']
        ($evidence['signing']['enum'] -join '|') | Should -BeExactly ($rule.SigningValues -join '|')
        $evidence['signing']['default'] | Should -BeExactly $rule.DefaultSigning
        $evidence['retentionDays']['minimum'] | Should -Be $rule.RetentionDaysMinimum
        $evidence['retentionDays']['maximum'] | Should -Be $rule.RetentionDaysMaximum
        $schedule = $tree['$defs']['schedule']['properties']
        ($schedule['frequency']['enum'] -join '|') | Should -BeExactly ($rule.Frequencies -join '|')
        $schedule['ttlMinutes']['minimum'] | Should -Be $rule.TtlMinutesMinimum
        $schedule['ttlMinutes']['maximum'] | Should -Be $rule.TtlMinutesMaximum
        $schedule['ttlMinutes']['default'] | Should -Be $rule.TtlMinutesDefault
        $schedule['budgetUsd']['exclusiveMinimum'] | Should -Be 0
        $rule.TtlMinutesDefault | Should -Be 480
        $rule.RetentionDaysMaximum | Should -Be 146000
    }

    It 'has the same maximum lengths for the text members' {
        $rule = Get-Rule
        $tree = Get-SchemaTree
        $length = @{
            'blueprint.name'          = $tree['$defs']['blueprint']['properties']['name']['maxLength']
            'blueprint.path'          = $tree['$defs']['blueprint']['properties']['path']['maxLength']
            'ledger.name'             = $tree['$defs']['ledger']['properties']['name']['maxLength']
            'ledger.collectionId'     = $tree['$defs']['ledger']['properties']['collectionId']['maxLength']
            'frameworks item'         = $tree['$defs']['evidence']['properties']['frameworks']['items']['maxLength']
            'blackout reason'         = $tree['$defs']['blackoutWindow']['properties']['reason']['maxLength']
        }
        foreach ($name in $length.Keys) { $length[$name] | Should -Be $rule.TextMaximum[$name] -Because $name }
    }

    It 'has the same grammar of a cron field in the schema pattern and in the module' {
        $rule = Get-Rule
        $tree = Get-SchemaTree
        $tree['$defs']['schedule']['properties']['cron']['pattern'] | Should -BeExactly $rule.CronPattern
    }
}

Describe 'Fixture folders' {

    It 'holds valid and invalid fixtures' -ForEach $script:FolderCases {
        @($ValidOnDisk).Count | Should -BeGreaterThan 15
        @($OnDisk).Count | Should -BeGreaterThan 50
    }

    It 'declares every invalid fixture on disk with a control and an offender' -ForEach $script:FolderCases {
        @($OnDisk | Where-Object { $_ -cnotin $Declared }) | Should -BeNullOrEmpty
    }

    It 'has on disk every invalid fixture that is declared' -ForEach $script:FolderCases {
        @($Declared | Where-Object { $_ -cnotin $OnDisk }) | Should -BeNullOrEmpty
    }

    It 'holds only synthetic values: no GUID, no host, no vendor name' {
        $offenders = foreach ($file in @(Get-ChildItem -LiteralPath $script:FixtureRoot -Recurse -Filter '*.json' -File)) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            if ([regex]::IsMatch($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')) { '{0}: a GUID' -f $file.Name }
            if ([regex]::IsMatch($text, 'https?://')) { '{0}: a URL' -f $file.Name }
            if ([regex]::IsMatch($text, 'litware|tailspin|proseware|wingtip', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { '{0}: a vendor name' -f $file.Name }
        }
        @($offenders) | Should -BeNullOrEmpty
    }
}

Describe 'Valid fixtures' {

    It 'accepts <Label> in the schema' -ForEach $script:ValidCases {
        $verdict = Get-SchemaVerdict -Json (Get-FixtureText -Kind 'valid' -Name $Fixture)
        $verdict.IsValid | Should -BeTrue -Because ($verdict.Messages -join '; ')
    }

    It 'accepts <Label> in the module on each kind of manifest and gives the warnings it should' -ForEach $script:ValidCases {
        $json = Get-FixtureText -Kind 'valid' -Name $Fixture
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $json -As $form
            @($result.errors) | Should -BeNullOrEmpty -Because ('the ' + $form + ' form')
            $result.valid | Should -BeTrue -Because ('the ' + $form + ' form')
            (@($result.warnings) -join "`n") | Should -BeExactly (@($Warnings) -join "`n") -Because ('the ' + $form + ' form')
        }
    }
}

Describe 'Invalid fixtures break exactly one rule' {

    It 'refuses <Label> in the module with one error that starts as the rule says, on each kind of manifest' -ForEach $script:InvalidCases {
        $json = Get-FixtureText -Kind 'invalid' -Name $Fixture
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $json -As $form
            $result.valid | Should -BeFalse -Because ('the ' + $form + ' form')
            @($result.errors) | Should -HaveCount 1 -Because ('the ' + $form + ' form: ' + (@($result.errors) -join ' / '))
            $result.errors[0].StartsWith($ErrorStart, [System.StringComparison]::Ordinal) | Should -BeTrue -Because ('the ' + $form + ' form says: ' + $result.errors[0])
        }
    }

    It 'is refused by the schema too, unless only the module can tell: <Label>' -ForEach $script:InvalidCases {
        $verdict = Get-SchemaVerdict -Json (Get-FixtureText -Kind 'invalid' -Name $Fixture)
        $verdict.IsValid | Should -Be $CodeOnly -Because 'the schema refuses a fixture exactly when it is not on the list of what only code can tell'
    }

    It 'accepts the control <ControlLabel> of <Label>' -ForEach $script:InvalidCases {
        $json = Get-FixtureText -Kind 'valid' -Name $Control
        (Get-SchemaVerdict -Json $json).IsValid | Should -BeTrue
        (Test-ManifestText -Json $json).valid | Should -BeTrue
    }

    It 'differs from its control only at <Offender> in <Label>' -ForEach $script:InvalidCases {
        $controlNode = Read-JsonNode -Text (Get-FixtureText -Kind 'valid' -Name $Control)
        $brokenNode = Read-JsonNode -Text (Get-FixtureText -Kind 'invalid' -Name $Fixture)
        $differences = @(Get-JsonDifference -Left $controlNode -Right $brokenNode)
        $differences | Should -HaveCount 1 -Because 'a fixture that differs at two places can fail for either'
        $differences[0] | Should -BeExactly $Offender
    }
}

Describe 'Member values' {

    It 'judges <Group> <Shown> alike in the schema and in the module, on each kind of manifest' -ForEach $script:ValueCases {
        $json = Get-VariantText -Control $Control -Operation @(@{ Pointer = $Pointer; ValueJson = $ValueJson })
        $schema = Get-SchemaVerdict -Json $json
        $schema.IsValid | Should -Be $SchemaValid -Because 'the schema verdict'
        foreach ($form in $Representation) {
            $result = Test-ManifestText -Json $json -As $form
            $result.valid | Should -Be $Valid -Because ('the module, ' + $form + ' form: ' + (@($result.errors) -join ' / '))
            if (-not $Valid) {
                @($result.errors) | Should -HaveCount 1 -Because ('the ' + $form + ' form: ' + (@($result.errors) -join ' / '))
                $result.errors[0].StartsWith($ErrorStart, [System.StringComparison]::Ordinal) | Should -BeTrue -Because ('the ' + $form + ' form says: ' + $result.errors[0])
            }
        }
    }
}

Describe 'The provider fields together' {

    It 'judges <Name>' -ForEach @(
        @{ Name = 'a native provider alone'; Source = @{ production = 'prod-example-rg'; backupProvider = 'azure-backup' }; ErrorStart = @(); WarningLine = @() }
        @{ Name = 'a partner provider alone'; Source = @{ production = 'prod-example-rg'; backupProvider = 'partner:contoso-backup' }; ErrorStart = @(); WarningLine = @() }
        @{ Name = 'the deprecated partner alone'; Source = @{ production = 'prod-example-rg'; backupPartner = 'contoso-backup' }; ErrorStart = @(); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'") }
        @{ Name = 'a partner provider and the same partner'; Source = @{ backupProvider = 'partner:contoso-backup'; backupPartner = 'contoso-backup' }; ErrorStart = @(); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'") }
        @{
            Name = 'a native provider and a partner'; Source = @{ backupProvider = 'azure-backup'; backupPartner = 'contoso-backup' }
            ErrorStart = @('spec.source.backupProvider and spec.source.backupPartner disagree'); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'")
        }
        @{
            Name = 'a partner provider and another partner'; Source = @{ backupProvider = 'partner:contoso-backup'; backupPartner = 'other-partner' }
            ErrorStart = @('spec.source.backupProvider and spec.source.backupPartner disagree'); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'")
        }
        @{ Name = 'a source with neither field'; Source = @{}; ErrorStart = @("Manifest source needs 'backupProvider' (or the deprecated 'backupPartner').") ; WarningLine = @() }
        @{ Name = 'a source with other members only'; Source = @{ production = 'prod-example-rg'; partnerCluster = 'example' }; ErrorStart = @("Manifest source needs 'backupProvider' (or the deprecated 'backupPartner').") ; WarningLine = @() }
        @{ Name = 'a provider that is null'; Source = @{ backupProvider = $null }; ErrorStart = @('spec.source.backupProvider must be one of'); WarningLine = @() }
        @{
            Name = 'a partner that is null'; Source = @{ backupPartner = $null }
            ErrorStart = @('spec.source.backupPartner must be a partner id'); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'")
        }
        @{
            Name = 'a bad partner next to a native provider'; Source = @{ backupProvider = 'azure-backup'; backupPartner = 'Contoso' }
            ErrorStart = @('spec.source.backupPartner must be a partner id'); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'")
        }
        @{
            Name = 'a bad provider next to a good partner'; Source = @{ backupProvider = 'nonsense'; backupPartner = 'contoso-backup' }
            ErrorStart = @('spec.source.backupProvider must be one of'); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'")
        }
        @{
            Name = 'a bad provider and a bad partner'; Source = @{ backupProvider = 'nonsense'; backupPartner = 'Contoso' }
            ErrorStart = @('spec.source.backupProvider must be one of', 'spec.source.backupPartner must be a partner id'); WarningLine = @("'backupPartner' is deprecated, use 'backupProvider'")
        }
        @{ Name = 'members that the extension does not know'; Source = @{ backupProvider = 'azure-backup'; partnerConfig = @{ retries = 3 }; contosoCluster = 'x' }; ErrorStart = @(); WarningLine = @() }
    ) {
        $result = Test-ManifestExtension -Manifest @{ spec = @{ source = $Source } }
        $result.valid | Should -Be (@($ErrorStart).Count -eq 0)
        @($result.errors) | Should -HaveCount @($ErrorStart).Count -Because (@($result.errors) -join ' / ')
        for ($index = 0; $index -lt @($ErrorStart).Count; $index++) {
            $result.errors[$index].StartsWith($ErrorStart[$index], [System.StringComparison]::Ordinal) | Should -BeTrue -Because $result.errors[$index]
        }
        (@($result.warnings) -join "`n") | Should -BeExactly (@($WarningLine) -join "`n")
    }

    It 'takes no source section at all: a manifest that names no source validates and warns of nothing' {
        $result = Test-ManifestExtension -Manifest @{ spec = @{ cell = @{ region = 'eastus' } } }
        $result.valid | Should -BeTrue
        @($result.warnings) | Should -BeNullOrEmpty
    }

    It 'warns of the deprecated partner once, even when it is the only member that is wrong' {
        $result = Test-ManifestExtension -Manifest @{ spec = @{ source = @{ backupPartner = 'Contoso' } } }
        $result.valid | Should -BeFalse
        @($result.warnings) | Should -HaveCount 1
    }
}

Describe 'spec.restore' {

    It 'warns that at is ignored unless selection is at: <Name>' -ForEach @(
        @{ Name = 'selection latest with at'; RecoveryPoint = @{ selection = 'latest'; at = '2026-10-21T02:00:00Z' } }
        @{ Name = 'no selection with at'; RecoveryPoint = @{ at = '2026-10-21T02:00:00Z' } }
    ) {
        $result = Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ recoveryPoint = $RecoveryPoint } } }
        $result.valid | Should -BeTrue
        @($result.warnings) | Should -HaveCount 1
        $result.warnings[0] | Should -BeExactly "spec.restore.recoveryPoint.at is ignored unless selection is 'at'."
    }

    It 'does not warn when selection is at, and takes no selection or tierPreference' {
        (Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ recoveryPoint = @{ selection = 'at'; at = '2026-10-21T02:00:00Z' } } } }).warnings.Count | Should -Be 0
        $bare = Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ recoveryPoint = @{ tierPreference = 'vault' } } } }
        $bare.valid | Should -BeTrue
        $bare.warnings.Count | Should -Be 0
    }

    It 'takes an empty restore, an empty recovery point and every member left out' {
        foreach ($restore in @(@{}, @{ recoveryPoint = @{} }, @{ provider = 'azure-backup-vm' }, @{ options = @{} })) {
            $result = Test-ManifestExtension -Manifest @{ spec = @{ restore = $restore } }
            $result.valid | Should -BeTrue
            $result.warnings.Count | Should -Be 0
        }
    }

    It 'does not look inside restore.options or evidence.export' {
        $opaque = @{ vmCreation = 'attach'; nested = @{ 'any key' = @(1, $null, @{ deeper = $true }) }; 'x-y' = 1; null = $null }
        $result = Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ options = $opaque }; evidence = @{ export = $opaque } } }
        $result.valid | Should -BeTrue
        $result.warnings.Count | Should -Be 0
    }
}

Describe 'Validation entries and test packs' {

    It 'keeps the inline entry schema equal to stage-module-entry.schema.json apart from its identity' {
        $standalone = Read-JsonNode -Text (Get-RepoText -Relative $script:EntrySchemaRelative)
        [void]$standalone.Remove('$schema')
        [void]$standalone.Remove('$id')
        $extension = Read-JsonNode -Text (Get-RepoText -Relative $script:SchemaRelative)
        (ConvertTo-CanonicalJson -Node $extension['$defs']['entry']) | Should -BeExactly (ConvertTo-CanonicalJson -Node $standalone)
    }

    It 'sees a change of one character in the inline entry schema' {
        $standalone = Read-JsonNode -Text (Get-RepoText -Relative $script:EntrySchemaRelative)
        [void]$standalone.Remove('$schema')
        [void]$standalone.Remove('$id')
        $extension = Read-JsonNode -Text (Get-RepoText -Relative $script:SchemaRelative)
        $extension['$defs']['entry']['properties']['mode']['enum'][1] = 'advisorx'
        (ConvertTo-CanonicalJson -Node $extension['$defs']['entry']) | Should -Not -BeExactly (ConvertTo-CanonicalJson -Node $standalone)
    }

    It 'judges the entry with <Shown> as the standalone entry schema does, in both maps' -ForEach $script:EntryCases {
        $members = [System.Collections.Generic.List[string]]::new()
        if ($Enabled -cne 'absent') { $members.Add('"enabled":' + $Enabled) }
        if ($Mode -cne 'absent') { $members.Add('"mode":' + $Mode) }
        if ($Required -cne 'absent') { $members.Add('"required":' + $Required) }
        $entryJson = '{' + ($members -join ',') + '}'
        $standalone = Get-SchemaVerdict -Json $entryJson -SchemaText (Get-RepoText -Relative $script:EntrySchemaRelative)
        foreach ($map in @('integrity', 'functional')) {
            $json = Get-VariantText -Control 'validation-entries' -Operation @(@{ Pointer = ('/spec/validation/' + $map + '/example-entry'); ValueJson = $entryJson })
            (Get-SchemaVerdict -Json $json).IsValid | Should -Be $standalone.IsValid -Because ('the extension schema, ' + $map)
            foreach ($form in @('object', 'hashtable', 'yaml')) {
                $result = Test-ManifestText -Json $json -As $form
                $result.valid | Should -Be $standalone.IsValid -Because ('the module, ' + $map + ', ' + $form + ': ' + (@($result.errors) -join ' / '))
            }
        }
    }

    It 'takes the module id <Shown> as a key of the maps: valid is <Valid>' -ForEach $script:KeyCases {
        foreach ($map in @('integrity', 'functional')) {
            $json = Get-VariantText -Control 'validation-entries' -Operation @(@{ Pointer = ('/spec/validation/' + $map + '/' + $Key); ValueJson = '{"enabled":true}' })
            (Get-SchemaVerdict -Json $json).IsValid | Should -Be $Valid -Because ('the schema, ' + $map)
            foreach ($form in $Forms) {
                $result = Test-ManifestText -Json $json -As $form
                $result.valid | Should -Be $Valid -Because ('the module, ' + $map + ', ' + $form)
                if (-not $Valid) {
                    @($result.errors) | Should -HaveCount 1
                    $result.errors[0].StartsWith(('spec.validation.' + $map + ' has the key '''), [System.StringComparison]::Ordinal) | Should -BeTrue -Because $result.errors[0]
                }
            }
        }
    }
}

Describe 'Shapes of the sections' {

    It 'judges <Pointer> set to <ValueJson> alike in the schema and in the module' -ForEach @(
        @{ Pointer = '/spec'; ValueJson = '[]'; ErrorStart = 'spec must be an object' }
        @{ Pointer = '/spec'; ValueJson = 'null'; ErrorStart = 'spec must be an object' }
        @{ Pointer = '/spec/source'; ValueJson = '[]'; ErrorStart = 'spec.source must be an object' }
        @{ Pointer = '/spec/source'; ValueJson = 'null'; ErrorStart = 'spec.source must be an object' }
        @{ Pointer = '/spec/source'; ValueJson = '"azure-backup"'; ErrorStart = 'spec.source must be an object' }
        @{ Pointer = '/spec/restore'; ValueJson = '[]'; ErrorStart = 'spec.restore must be an object' }
        @{ Pointer = '/spec/restore'; ValueJson = 'null'; ErrorStart = 'spec.restore must be an object' }
        @{ Pointer = '/spec/restore'; ValueJson = '"latest"'; ErrorStart = 'spec.restore must be an object' }
        @{ Pointer = '/spec/restore'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/restore/options'; ValueJson = '[]'; ErrorStart = 'spec.restore.options must be an object' }
        @{ Pointer = '/spec/restore/options'; ValueJson = 'null'; ErrorStart = 'spec.restore.options must be an object' }
        @{ Pointer = '/spec/restore/options'; ValueJson = '"x"'; ErrorStart = 'spec.restore.options must be an object' }
        @{ Pointer = '/spec/restore/options'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/restore/recoveryPoint'; ValueJson = '[]'; ErrorStart = 'spec.restore.recoveryPoint must be an object' }
        @{ Pointer = '/spec/restore/recoveryPoint'; ValueJson = 'null'; ErrorStart = 'spec.restore.recoveryPoint must be an object' }
        @{ Pointer = '/spec/validation'; ValueJson = '[]'; ErrorStart = 'spec.validation must be an object' }
        @{ Pointer = '/spec/validation'; ValueJson = 'null'; ErrorStart = 'spec.validation must be an object' }
        @{ Pointer = '/spec/validation/integrity'; ValueJson = '[]'; ErrorStart = 'spec.validation.integrity must be an object' }
        @{ Pointer = '/spec/validation/integrity'; ValueJson = 'null'; ErrorStart = 'spec.validation.integrity must be an object' }
        @{ Pointer = '/spec/validation/integrity'; ValueJson = '"x"'; ErrorStart = 'spec.validation.integrity must be an object' }
        @{ Pointer = '/spec/validation/integrity'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/validation/functional'; ValueJson = '[]'; ErrorStart = 'spec.validation.functional must be an object' }
        @{ Pointer = '/spec/validation/integrity/example-integrity-check'; ValueJson = '[]'; ErrorStart = 'spec.validation.integrity.example-integrity-check must be an object' }
        @{ Pointer = '/spec/validation/integrity/example-integrity-check'; ValueJson = 'null'; ErrorStart = 'spec.validation.integrity.example-integrity-check must be an object' }
        @{ Pointer = '/spec/validation/integrity/example-integrity-check'; ValueJson = '"gate"'; ErrorStart = 'spec.validation.integrity.example-integrity-check must be an object' }
        @{ Pointer = '/spec/validation/integrity/example-integrity-check/options'; ValueJson = '[]'; ErrorStart = 'spec.validation.integrity.example-integrity-check.options must be an object' }
        @{ Pointer = '/spec/validation/integrity/example-integrity-check/options'; ValueJson = '{"any":{"nested":[1,2]}}'; ErrorStart = '' }
        @{ Pointer = '/spec/validation/testPacks'; ValueJson = '[]'; ErrorStart = '' }
        @{ Pointer = '/spec/validation/testPacks'; ValueJson = '{}'; ErrorStart = 'spec.validation.testPacks must be an array' }
        @{ Pointer = '/spec/validation/testPacks'; ValueJson = 'null'; ErrorStart = 'spec.validation.testPacks must be an array' }
        @{ Pointer = '/spec/validation/testPacks'; ValueJson = '"example-pack@1.0.0"'; ErrorStart = 'spec.validation.testPacks must be an array' }
        @{ Pointer = '/spec/validation/testPacks/0'; ValueJson = '"example-pack@1.0.0"'; ErrorStart = 'spec.validation.testPacks[0] must be an object' }
        @{ Pointer = '/spec/validation/testPacks/0'; ValueJson = 'null'; ErrorStart = 'spec.validation.testPacks[0] must be an object' }
        @{ Pointer = '/spec/validation/testPacks/0'; ValueJson = '[]'; ErrorStart = 'spec.validation.testPacks[0] must be an object' }
        @{ Pointer = '/spec/validation/testPacks/0'; ValueJson = '{}'; ErrorStart = 'spec.validation.testPacks[0].id is required' }
        @{ Pointer = '/spec/recovery'; ValueJson = '[]'; ErrorStart = 'spec.recovery must be an object' }
        @{ Pointer = '/spec/recovery'; ValueJson = 'null'; ErrorStart = 'spec.recovery must be an object' }
        @{ Pointer = '/spec/recovery'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/recovery/blueprint'; ValueJson = '[]'; ErrorStart = 'spec.recovery.blueprint must be an object' }
        @{ Pointer = '/spec/recovery/blueprint'; ValueJson = '"x"'; ErrorStart = 'spec.recovery.blueprint must be an object' }
        @{ Pointer = '/spec/recovery/blueprint'; ValueJson = 'null'; ErrorStart = 'spec.recovery.blueprint must be an object' }
        @{ Pointer = '/spec/evidence'; ValueJson = '[]'; ErrorStart = 'spec.evidence must be an object' }
        @{ Pointer = '/spec/evidence'; ValueJson = 'null'; ErrorStart = 'spec.evidence must be an object' }
        @{ Pointer = '/spec/evidence'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/evidence/export'; ValueJson = '[]'; ErrorStart = 'spec.evidence.export must be an object' }
        @{ Pointer = '/spec/evidence/export'; ValueJson = '"x"'; ErrorStart = 'spec.evidence.export must be an object' }
        @{ Pointer = '/spec/evidence/export'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/evidence/ledger'; ValueJson = '[]'; ErrorStart = 'spec.evidence.ledger must be an object' }
        @{ Pointer = '/spec/evidence/ledger'; ValueJson = '"x"'; ErrorStart = 'spec.evidence.ledger must be an object' }
        @{ Pointer = '/spec/evidence/ledger'; ValueJson = '{}'; ErrorStart = '' }
        @{ Pointer = '/spec/evidence/frameworks'; ValueJson = '{}'; ErrorStart = 'spec.evidence.frameworks must be an array' }
        @{ Pointer = '/spec/evidence/frameworks'; ValueJson = '"x"'; ErrorStart = 'spec.evidence.frameworks must be an array' }
        @{ Pointer = '/spec/evidence/frameworks'; ValueJson = 'null'; ErrorStart = 'spec.evidence.frameworks must be an array' }
        @{ Pointer = '/spec/evidence/frameworks'; ValueJson = '[]'; ErrorStart = '' }
        @{ Pointer = '/spec/schedule'; ValueJson = '[]'; ErrorStart = 'spec.schedule must be an object' }
        @{ Pointer = '/spec/schedule'; ValueJson = 'null'; ErrorStart = 'spec.schedule must be an object' }
        @{ Pointer = '/spec/schedule/blackoutWindows'; ValueJson = '{}'; ErrorStart = 'spec.schedule.blackoutWindows must be an array' }
        @{ Pointer = '/spec/schedule/blackoutWindows'; ValueJson = '"x"'; ErrorStart = 'spec.schedule.blackoutWindows must be an array' }
        @{ Pointer = '/spec/schedule/blackoutWindows'; ValueJson = 'null'; ErrorStart = 'spec.schedule.blackoutWindows must be an array' }
        @{ Pointer = '/spec/schedule/blackoutWindows'; ValueJson = '[]'; ErrorStart = '' }
        @{ Pointer = '/spec/schedule/blackoutWindows/0'; ValueJson = '"x"'; ErrorStart = 'spec.schedule.blackoutWindows[0] must be an object' }
        @{ Pointer = '/spec/schedule/blackoutWindows/0'; ValueJson = 'null'; ErrorStart = 'spec.schedule.blackoutWindows[0] must be an object' }
        @{ Pointer = '/spec/schedule/blackoutWindows/0'; ValueJson = '[]'; ErrorStart = 'spec.schedule.blackoutWindows[0] must be an object' }
        @{ Pointer = '/spec/scenario'; ValueJson = '[]'; ErrorStart = 'spec.scenario must be an object' }
        @{ Pointer = '/spec/scenario'; ValueJson = 'null'; ErrorStart = 'spec.scenario must be an object' }
        @{ Pointer = '/spec/scenario'; ValueJson = '"x"'; ErrorStart = 'spec.scenario must be an object' }
    ) {
        $json = Get-VariantText -Control 'all-sections' -Operation @(@{ Pointer = $Pointer; ValueJson = $ValueJson })
        $expectValid = [string]::IsNullOrEmpty($ErrorStart)
        (Get-SchemaVerdict -Json $json).IsValid | Should -Be $expectValid -Because 'the schema'
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $json -As $form
            $result.valid | Should -Be $expectValid -Because ('the module, ' + $form + ': ' + (@($result.errors) -join ' / '))
            if (-not $expectValid) {
                @($result.errors) | Should -HaveCount 1 -Because ('the ' + $form + ' form: ' + (@($result.errors) -join ' / '))
                $result.errors[0].StartsWith($ErrorStart, [System.StringComparison]::Ordinal) | Should -BeTrue -Because ('the ' + $form + ' form says: ' + $result.errors[0])
            }
        }
    }
}

Describe 'Keys' {

    It 'lets a key that starts x- through with one warning in <Path>' -ForEach $script:ClosedCases {
        $json = Get-VariantText -Control 'all-sections' -Operation @(@{ Pointer = ($Pointer + '/x-example'); ValueJson = '{"any":[1,null]}' })
        (Get-SchemaVerdict -Json $json).IsValid | Should -BeTrue
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $json -As $form
            $result.valid | Should -BeTrue -Because ('the ' + $form + ' form: ' + (@($result.errors) -join ' / '))
            @($result.warnings) | Should -HaveCount 1 -Because ('the ' + $form + ' form')
            $result.warnings[0] | Should -BeExactly ("$Path has the extension key 'x-example' (ignored).")
        }
    }

    It 'refuses a key that does not start x- in <Path>' -ForEach $script:ClosedCases {
        $json = Get-VariantText -Control 'all-sections' -Operation @(@{ Pointer = ($Pointer + '/example'); ValueJson = '1' })
        (Get-SchemaVerdict -Json $json).IsValid | Should -BeFalse
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $json -As $form
            $result.valid | Should -BeFalse -Because ('the ' + $form + ' form')
            @($result.errors) | Should -HaveCount 1 -Because ('the ' + $form + ' form')
            $result.errors[0] | Should -BeExactly ("$Path has the unknown key 'example'.")
        }
    }

    It 'refuses the key <Shown> in a closed section, though it looks like an extension key' -ForEach @(
        @{ Shown = 'X-example'; Key = 'X-example' }
        @{ Shown = 'x_example'; Key = 'x_example' }
        @{ Shown = 'x'; Key = 'x' }
        @{ Shown = 'xx-example'; Key = 'xx-example' }
        @{ Shown = '-x-example'; Key = '-x-example' }
        @{ Shown = 'ex-x-ample'; Key = 'ex-x-ample' }
    ) {
        $json = Get-VariantText -Control 'all-sections' -Operation @(@{ Pointer = ('/spec/schedule/' + $Key); ValueJson = '1' })
        (Get-SchemaVerdict -Json $json).IsValid | Should -BeFalse
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $json -As $form
            $result.valid | Should -BeFalse -Because ('the ' + $form + ' form')
            $result.errors[0] | Should -BeExactly ("spec.schedule has the unknown key '$Key'.")
        }
    }

    It 'takes any key in <Name> without an error or a warning' -ForEach $script:OpenCases {
        $json = Get-VariantText -Control 'all-sections' -Operation @(@{ Pointer = ($Pointer + '/futureMember'); ValueJson = '{"anything":[1,null,{"deeper":true}]}' })
        (Get-SchemaVerdict -Json $json).IsValid | Should -BeTrue
        $withExtension = Get-VariantText -Control 'all-sections' -Operation @(@{ Pointer = ($Pointer + '/x-future'); ValueJson = '1' })
        (Get-SchemaVerdict -Json $withExtension).IsValid | Should -BeTrue
        foreach ($text in @($json, $withExtension)) {
            foreach ($form in @('object', 'hashtable', 'yaml')) {
                $result = Test-ManifestText -Json $text -As $form
                $result.valid | Should -BeTrue -Because ('the ' + $form + ' form: ' + (@($result.errors) -join ' / '))
                @($result.warnings) | Should -BeNullOrEmpty -Because ('the ' + $form + ' form')
            }
        }
    }

    It 'refuses a key that starts x- in an entry: the entry schema has no such key' {
        $json = Get-VariantText -Control 'validation-entries' -Operation @(@{ Pointer = '/spec/validation/integrity/example-integrity-check/x-example'; ValueJson = '1' })
        (Get-SchemaVerdict -Json $json).IsValid | Should -BeFalse
        $result = Test-ManifestText -Json $json
        $result.valid | Should -BeFalse
        @($result.errors) | Should -HaveCount 1
        $result.errors[0] | Should -BeExactly "spec.validation.integrity.example-integrity-check has the unknown key 'x-example'."
    }

    It 'lists the keys of one object in ordinal order and the sections in the order of the manifest' {
        $manifest = [ordered]@{
            spec = [ordered]@{
                scenario = [ordered]@{ id = 'example-scenario'; 'x-b' = 1; 'x-a' = 1; b = 1; a = 1 }
                restore  = [ordered]@{ zzz = 1; 'x-b' = 1; 'x-A' = 1; aaa = 1 }
            }
        }
        $result = Test-ManifestExtension -Manifest $manifest
        (@($result.errors) -join '|') | Should -BeExactly ("spec.restore has the unknown key 'aaa'.|spec.restore has the unknown key 'zzz'.|spec.scenario has the unknown key 'a'.|spec.scenario has the unknown key 'b'.")
        (@($result.warnings) -join '|') | Should -BeExactly ("spec.restore has the extension key 'x-A' (ignored).|spec.restore has the extension key 'x-b' (ignored).|spec.scenario has the extension key 'x-a' (ignored).|spec.scenario has the extension key 'x-b' (ignored).")
    }
}

Describe 'spec.schedule' {

    It 'takes a schedule of <Name> and none of blackoutWindows, budgetUsd and ttlMinutes' -ForEach @(
        @{ Name = 'weekly'; Schedule = @{ frequency = 'weekly' } }
        @{ Name = 'monthly'; Schedule = @{ frequency = 'monthly' } }
        @{ Name = 'quarterly'; Schedule = @{ frequency = 'quarterly' } }
        @{ Name = 'a cron expression'; Schedule = @{ cron = '0 3 * * 1' } }
    ) {
        $result = Test-ManifestExtension -Manifest @{ spec = @{ schedule = $Schedule } }
        $result.valid | Should -BeTrue
        $result.warnings.Count | Should -Be 0
    }

    It 'counts a member that is present, even null, as the choice of frequency or cron' {
        $result = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = $null } } }
        @($result.errors) | Should -HaveCount 1
        $result.errors[0].StartsWith('spec.schedule.frequency must be', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'reports the problems of a schedule in a fixed order' {
        $schedule = [ordered]@{
            ttlMinutes      = 1
            budgetUsd       = 0
            blackoutWindows = @([ordered]@{ start = 'x'; end = 'y' })
            cron            = 'bad'
            frequency       = 'daily'
            timeZone        = 'UTC'
        }
        $result = Test-ManifestExtension -Manifest @{ spec = @{ schedule = $schedule } }
        $expected = @(
            "spec.schedule has the unknown key 'timeZone'."
            "spec.schedule takes one of 'frequency' or 'cron', not both."
            'spec.schedule.frequency must be'
            'spec.schedule.cron must be'
            'spec.schedule.blackoutWindows[0].start must be an ISO 8601 instant'
            'spec.schedule.blackoutWindows[0].end must be an ISO 8601 instant'
            'spec.schedule.budgetUsd must be a number greater than 0'
            'spec.schedule.ttlMinutes must be an integer from 30 to 1440'
        )
        @($result.errors) | Should -HaveCount $expected.Count -Because (@($result.errors) -join ' / ')
        for ($index = 0; $index -lt $expected.Count; $index++) {
            $result.errors[$index].StartsWith($expected[$index], [System.StringComparison]::Ordinal) | Should -BeTrue -Because $result.errors[$index]
        }
    }

    It 'names the index of the window that is wrong and takes windows that overlap or touch' {
        $windows = @(
            @{ start = '2026-12-24T00:00:00Z'; end = '2026-12-26T00:00:00Z' }
            @{ start = '2026-12-26T00:00:00Z'; end = '2026-12-25T00:00:00Z' }
            @{ start = '2026-12-25T00:00:00Z'; end = '2026-12-27T00:00:00Z' }
            @{ start = '2026-12-27T00:00:00Z'; end = '2026-12-28T00:00:00Z'; reason = 'new year' }
        )
        $result = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; blackoutWindows = $windows } } }
        @($result.errors) | Should -HaveCount 1
        $result.errors[0] | Should -BeExactly 'spec.schedule.blackoutWindows[1].end must be later than its start.'
        $good = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; blackoutWindows = @($windows[0], $windows[2], $windows[3]) } } }
        $good.valid | Should -BeTrue
    }

    It 'compares the instants of a window by the moment they name, whatever their kind' {
        $start = [datetime]::SpecifyKind([datetime]'2026-12-24T00:00:00', [System.DateTimeKind]::Utc)
        $same = [datetimeoffset]::new(2026, 12, 24, 9, 0, 0, [timespan]::FromHours(9))
        foreach ($case in @(@{ End = $same; Valid = $false }, @{ End = $same.AddTicks(1); Valid = $true }, @{ End = $same.AddTicks(-1); Valid = $false }, @{ End = '2026-12-24T09:00:00+09:00'; Valid = $false }, @{ End = '2026-12-24T09:00:01+09:00'; Valid = $true })) {
            $result = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; blackoutWindows = @(@{ start = $start; end = $case.End }) } } }
            $result.valid | Should -Be $case.Valid -Because ([string]$case.End)
        }
    }

    It 'leaves spec.validation.schedule alone: it is a different field of the existing manifest' {
        foreach ($value in @('weekly', 'monthly', 'quarterly', 'hourly', 5, $null, @{ cron = 'x' })) {
            $result = Test-ManifestExtension -Manifest @{ spec = @{ validation = @{ schedule = $value } } }
            $result.valid | Should -BeTrue -Because ([string]$value)
            $result.warnings.Count | Should -Be 0
        }
    }
}

Describe 'What a caller can pass' {

    It 'refuses <Name> as a manifest' -ForEach @(
        @{ Name = 'null'; Value = $null }
        @{ Name = 'an empty string'; Value = '' }
        @{ Name = 'a string'; Value = 'manifest' }
        @{ Name = 'JSON text'; Value = '{"spec":{}}' }
        @{ Name = 'a number'; Value = 5 }
        @{ Name = 'a boolean'; Value = $true }
        @{ Name = 'an empty array'; Value = @() }
        @{ Name = 'an array of numbers'; Value = @(1, 2) }
        @{ Name = 'an array of manifests'; Value = @(@{ spec = @{} }) }
        @{ Name = 'a date'; Value = [datetime]'2026-01-01' }
        @{ Name = 'a script block'; Value = { 'x' } }
    ) {
        $result = Test-ManifestExtension -Manifest $Value
        $result.valid | Should -BeFalse
        @($result.errors) | Should -HaveCount 1
        $result.errors[0] | Should -BeExactly 'Manifest must be an object (a parsed manifest).'
        @($result.warnings) | Should -BeNullOrEmpty
    }

    It 'takes <Name> as an object that carries none of the extension members' -ForEach @(
        @{ Name = 'an empty PSCustomObject'; Value = [pscustomobject]@{} }
        @{ Name = 'an empty hashtable'; Value = @{} }
        @{ Name = 'an empty ordered dictionary'; Value = [ordered]@{} }
        @{ Name = 'an empty generic dictionary'; Value = [System.Collections.Generic.Dictionary[string, object]]::new() }
        @{ Name = 'a manifest without a spec'; Value = @{ apiVersion = 'bcdr/v1'; kind = 'CellManifest' } }
    ) {
        $result = Test-ManifestExtension -Manifest $Value
        $result.valid | Should -BeTrue
        $result.errors.Count | Should -Be 0
        $result.warnings.Count | Should -Be 0
    }

    It 'gives the same answer for a PSCustomObject, a Hashtable, an ordered dictionary and a generic dictionary, for every fixture' {
        $different = foreach ($fixture in @(Get-AllFixture)) {
            $expected = Get-ResultLine -Result (Test-ManifestText -Json $fixture.Json -As 'object')
            $tree = ConvertFrom-ManifestText -Json $fixture.Json -As 'hashtable'
            $candidate = [ordered]@{
                hashtable  = $tree
                ordered    = (ConvertTo-DictionaryTree -Node $tree -Ordered)
                dictionary = (ConvertTo-DictionaryTree -Node $tree)
            }
            foreach ($kind in $candidate.Keys) {
                $line = Get-ResultLine -Result (Test-ManifestExtension -Manifest $candidate[$kind])
                if (-not [string]::Equals($line, $expected, [System.StringComparison]::Ordinal)) { '{0} as {1}' -f $fixture.Name, $kind }
            }
        }
        @($different) | Should -BeNullOrEmpty
    }

    It 'does not throw, and says why, whatever it is given: <Name>' -ForEach $script:HostileCases {
        { Test-ManifestExtension -Manifest $Value } | Should -Not -Throw
        $result = Test-ManifestExtension -Manifest $Value
        ($result.valid -is [bool]) | Should -BeTrue
        ($result.errors -is [string[]]) | Should -BeTrue
        ($result.warnings -is [string[]]) | Should -BeTrue
        if (-not $result.valid) { @($result.errors | Where-Object { [string]::IsNullOrWhiteSpace($_) }) | Should -BeNullOrEmpty }
    }

    It 'says that a manifest could not be checked when reading it throws, without the text of the exception' {
        Initialize-ThrowingMap
        $result = Test-ManifestExtension -Manifest ([ManifestExtensionTestThrowingMap]::new())
        $result.valid | Should -BeFalse
        @($result.errors) | Should -HaveCount 1
        $result.errors[0] | Should -Match '^The manifest could not be checked \([A-Za-z]+\)\.$'
        $result.errors[0] | Should -Not -Match 'secret-looking-text'
        $nested = Test-ManifestExtension -Manifest @{ spec = @{ restore = ([ManifestExtensionTestThrowingMap]::new()) } }
        $nested.valid | Should -BeFalse
        $nested.errors[0] | Should -Match '^The manifest could not be checked'
    }

    It 'lists at most 100 errors and says that the rest are not listed' {
        $windows = @(1..150 | ForEach-Object { @{ start = 'x'; end = 'y' } })
        $result = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; blackoutWindows = $windows } } }
        $result.valid | Should -BeFalse
        $result.errors.Count | Should -Be 101
        $result.errors[0] | Should -Match '^spec\.schedule\.blackoutWindows\[0\]\.start must be'
        $result.errors[100] | Should -BeExactly 'More than 100 problems: the rest are not listed.'
    }

    It 'lists <Listed> of <Found> errors, <Ending>' -ForEach $script:CapRows {
        $result = Test-ManifestExtension -Manifest (Get-CappedManifest -Unknown $Found)
        $expected = [System.Collections.Generic.List[string]]::new()
        for ($number = 1; $number -le $Listed; $number++) { $expected.Add("spec.restore has the unknown key 'bad-" + $number.ToString('000', [System.Globalization.CultureInfo]::InvariantCulture) + "'.") }
        if ($Cut) { $expected.Add('More than 100 problems: the rest are not listed.') }
        $result.valid | Should -BeFalse
        (Compare-MessageList -Actual $result.errors -Expected $expected.ToArray()) | Should -BeNullOrEmpty
        @($result.warnings) | Should -BeNullOrEmpty
    }

    It 'lists <Listed> of <Found> warnings, <Ending>, and the manifest stays valid' -ForEach $script:CapRows {
        $result = Test-ManifestExtension -Manifest (Get-CappedManifest -Extension $Found)
        $expected = [System.Collections.Generic.List[string]]::new()
        for ($number = 1; $number -le $Listed; $number++) { $expected.Add("spec.restore has the extension key 'x-note-" + $number.ToString('000', [System.Globalization.CultureInfo]::InvariantCulture) + "' (ignored).") }
        if ($Cut) { $expected.Add('More than 100 warnings: the rest are not listed.') }
        $result.valid | Should -BeTrue
        @($result.errors) | Should -BeNullOrEmpty
        (Compare-MessageList -Actual $result.warnings -Expected $expected.ToArray()) | Should -BeNullOrEmpty
    }

    It 'cuts the warnings on their own when the one real error is in <Where>: the error is listed once and the manifest is invalid' -ForEach $script:MixedRows {
        $result = Test-ManifestExtension -Manifest (Get-CappedManifest -Unknown $Unknown -Extension 101 -Section $Section)
        $expected = [System.Collections.Generic.List[string]]::new()
        for ($number = 1; $number -le 100; $number++) { $expected.Add("spec.restore has the extension key 'x-note-" + $number.ToString('000', [System.Globalization.CultureInfo]::InvariantCulture) + "' (ignored).") }
        $expected.Add('More than 100 warnings: the rest are not listed.')
        $result.valid | Should -BeFalse
        (Compare-MessageList -Actual $result.errors -Expected @($Problem)) | Should -BeNullOrEmpty
        (Compare-MessageList -Actual $result.warnings -Expected $expected.ToArray()) | Should -BeNullOrEmpty
    }

    It 'cuts the errors and the warnings each on its own, when a manifest has 150 of each' {
        $result = Test-ManifestExtension -Manifest (Get-CappedManifest -Unknown 150 -Extension 150)
        $result.valid | Should -BeFalse
        $result.errors.Count | Should -Be 101
        $result.errors[0] | Should -BeExactly "spec.restore has the unknown key 'bad-001'."
        $result.errors[99] | Should -BeExactly "spec.restore has the unknown key 'bad-100'."
        $result.errors[100] | Should -BeExactly 'More than 100 problems: the rest are not listed.'
        $result.warnings.Count | Should -Be 101
        $result.warnings[0] | Should -BeExactly "spec.restore has the extension key 'x-note-001' (ignored)."
        $result.warnings[99] | Should -BeExactly "spec.restore has the extension key 'x-note-100' (ignored)."
        $result.warnings[100] | Should -BeExactly 'More than 100 warnings: the rest are not listed.'
    }

    It 'counts the message that a manifest could not be checked as a problem of the list, so the errors never hold more than 101 entries: <Unknown> errors, then the read fails' -ForEach $script:ThrownRows {
        Initialize-ThrowingMap
        $result = Test-ManifestExtension -Manifest (Get-CappedManifest -Unknown $Unknown -Section @{ schedule = [ManifestExtensionTestThrowingMap]::new() })
        $result.valid | Should -BeFalse
        $result.errors.Count | Should -Be $Entries
        $result.errors[$Entries - 1] | Should -Match $Last
        $result.errors[0] | Should -BeExactly "spec.restore has the unknown key 'bad-001'."
        @($result.warnings) | Should -BeNullOrEmpty
    }

    It 'does not change the manifest it is given: <Form>' -ForEach @(@{ Form = 'object' }, @{ Form = 'hashtable' }, @{ Form = 'yaml' }) {
        $changed = foreach ($fixture in @(Get-AllFixture)) {
            $manifest = ConvertFrom-ManifestText -Json $fixture.Json -As $Form
            $before = ConvertTo-Json -InputObject $manifest -Depth 30 -Compress
            [void](Test-ManifestExtension -Manifest $manifest)
            $after = ConvertTo-Json -InputObject $manifest -Depth 30 -Compress
            if (-not [string]::Equals($before, $after, [System.StringComparison]::Ordinal)) { $fixture.Name }
        }
        @($changed) | Should -BeNullOrEmpty
    }

    It 'gives the same answer every time' {
        $different = foreach ($fixture in @(Get-AllFixture)) {
            $manifest = ConvertFrom-ManifestText -Json $fixture.Json -As 'object'
            $first = Get-ResultLine -Result (Test-ManifestExtension -Manifest $manifest)
            $second = Get-ResultLine -Result (Test-ManifestExtension -Manifest $manifest)
            if (-not [string]::Equals($first, $second, [System.StringComparison]::Ordinal)) { $fixture.Name }
        }
        @($different) | Should -BeNullOrEmpty
    }

    It 'gives the same answer under the Turkish culture, whose dotted and dotless i break a lower-casing comparison' {
        $trap = @(
            @{ Control = 'source-provider-azure-backup'; Pointer = '/spec/source/backupProvider'; Values = @('"kopia"', '"KOPIA"', '"KOP\u0130A"', '"kop\u0131a"', '"AZURE-BACKUP"', '"partner:contoso-b\u0131ckup"') }
            @{ Control = 'evidence'; Pointer = '/spec/evidence/signing'; Values = @('"sigstore"', '"SIGSTORE"', '"s\u0131gstore"', '"S\u0130GSTORE"', '"none"', '"NONE"') }
            @{ Control = 'restore-at'; Pointer = '/spec/restore/recoveryPoint/selection'; Values = @('"at"', '"AT"', '"latest"', '"LATEST"', '"l\u0131test"') }
            @{ Control = 'schedule-frequency'; Pointer = '/spec/schedule/frequency'; Values = @('"quarterly"', '"QUARTERLY"', '"weekly"', '"WEEKLY"', '"month\u0131y"') }
        )
        $texts = [System.Collections.Generic.List[string]]::new()
        foreach ($fixture in @(Get-AllFixture)) { $texts.Add($fixture.Json) }
        foreach ($group in $trap) { foreach ($value in $group.Values) { $texts.Add((Get-VariantText -Control $group.Control -Operation @(@{ Pointer = $group.Pointer; ValueJson = $value }))) } }
        $expected = @($texts | ForEach-Object { Get-ResultLine -Result (Test-ManifestText -Json $_) })
        $thread = [System.Threading.Thread]::CurrentThread
        $cultureBefore = $thread.CurrentCulture
        $uiCultureBefore = $thread.CurrentUICulture
        try {
            $thread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $thread.CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $actual = @($texts | ForEach-Object { Get-ResultLine -Result (Test-ManifestText -Json $_) })
        }
        finally {
            $thread.CurrentCulture = $cultureBefore
            $thread.CurrentUICulture = $uiCultureBefore
        }
        $actual.Count | Should -Be $expected.Count
        $different = for ($index = 0; $index -lt $expected.Count; $index++) { if (-not [string]::Equals($actual[$index], $expected[$index], [System.StringComparison]::Ordinal)) { $index } }
        @($different) | Should -BeNullOrEmpty
    }

    It 'reads member names with ordinal operations, though a Hashtable and a property lookup ignore case' {
        (Test-ManifestExtension -Manifest @{ Spec = @{ restore = @{ bogus = 1 } } }).valid | Should -BeTrue -Because 'a key Spec is not spec, so this manifest has no spec'
        (Test-ManifestExtension -Manifest @{ spec = @{ Restore = @{ bogus = 1 }; SOURCE = @{ nonsense = 1 } } }).valid | Should -BeTrue
        (Test-ManifestExtension -Manifest (ConvertFrom-Json '{"spec":{"Restore":{"bogus":1},"Source":{}}}')).valid | Should -BeTrue
        $result = Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ Provider = 'x'; RecoveryPoint = @{} } } }
        $result.valid | Should -BeFalse
        (@($result.errors) -join '|') | Should -BeExactly "spec.restore has the unknown key 'Provider'.|spec.restore has the unknown key 'RecoveryPoint'."
        $partner = Test-ManifestExtension -Manifest @{ spec = @{ source = @{ BackupProvider = 'azure-backup' } } }
        (@($partner.errors) -join '|') | Should -BeExactly "Manifest source needs 'backupProvider' (or the deprecated 'backupPartner')."
    }

    It 'echoes at most 64 characters of a key and never a control character' {
        $key = "bad`nkey`t" + ('x' * 200)
        $result = Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ $key = 1 } } }
        $result.valid | Should -BeFalse
        $result.errors[0] | Should -Not -Match '[\p{C}]'
        $result.errors[0] | Should -Match "^spec\.restore has the unknown key 'bad\?key\?x{56}\.\.\.'\.$"
        $malformed = Test-ManifestExtension -Manifest @{ spec = @{ validation = @{ integrity = @{ $key = @{ enabled = $true } } } } }
        $malformed.errors[0] | Should -Not -Match '[\p{C}]'
        $malformed.errors[0].Length | Should -BeLessThan 260
    }

    It 'reads <Name> as an instant: valid is <Valid>' -ForEach @(
        @{ Name = 'a DateTime of kind Utc'; Value = [datetime]::SpecifyKind([datetime]'2026-10-21T02:00:00', [System.DateTimeKind]::Utc); Valid = $true }
        @{ Name = 'a DateTime of kind Local'; Value = [datetime]::SpecifyKind([datetime]'2026-10-21T02:00:00', [System.DateTimeKind]::Local); Valid = $true }
        @{ Name = 'a DateTime of kind Unspecified (it names no zone)'; Value = [datetime]::SpecifyKind([datetime]'2026-10-21T02:00:00', [System.DateTimeKind]::Unspecified); Valid = $false }
        @{ Name = 'a DateTimeOffset'; Value = [datetimeoffset]::new(2026, 10, 21, 2, 0, 0, [timespan]::FromHours(-8)); Valid = $true }
        @{ Name = 'a string with a zone'; Value = '2026-10-21T02:00:00-08:00'; Valid = $true }
        @{ Name = 'a string without a zone'; Value = '2026-10-21T02:00:00'; Valid = $false }
        @{ Name = 'a number'; Value = 1760000000; Valid = $false }
        @{ Name = 'a TimeSpan'; Value = [timespan]::FromHours(1); Valid = $false }
    ) {
        $at = Test-ManifestExtension -Manifest @{ spec = @{ restore = @{ recoveryPoint = @{ selection = 'at'; at = $Value } } } }
        $at.valid | Should -Be $Valid -Because ('at: ' + (@($at.errors) -join ' / '))
        $window = Test-ManifestExtension -Manifest @{ spec = @{ schedule = @{ frequency = 'weekly'; blackoutWindows = @(@{ start = $Value; end = '2030-01-01T00:00:00Z' }) } } }
        $window.valid | Should -Be $Valid -Because ('blackout start: ' + (@($window.errors) -join ' / '))
    }

    It 'reads <Name> as the number it is for <Field>: valid is <Valid>' -ForEach @(
        @{ Name = 'an Int32 250'; Field = 'budgetUsd'; Value = [int]250; Valid = $true }
        @{ Name = 'an Int64 250'; Field = 'budgetUsd'; Value = [long]250; Valid = $true }
        @{ Name = 'a UInt64 250'; Field = 'budgetUsd'; Value = [uint64]250; Valid = $true }
        @{ Name = 'a Byte 1'; Field = 'budgetUsd'; Value = [byte]1; Valid = $true }
        @{ Name = 'a BigInteger beyond Int64'; Field = 'budgetUsd'; Value = [System.Numerics.BigInteger]::Parse('99999999999999999999'); Valid = $true }
        @{ Name = 'a Single 1.5'; Field = 'budgetUsd'; Value = [single]1.5; Valid = $true }
        @{ Name = 'a Double 250.5'; Field = 'budgetUsd'; Value = [double]250.5; Valid = $true }
        @{ Name = 'the smallest positive Double'; Field = 'budgetUsd'; Value = [double]::Epsilon; Valid = $true }
        @{ Name = 'a Decimal 250.5'; Field = 'budgetUsd'; Value = [decimal]250.5; Valid = $true }
        @{ Name = 'an Int32 0'; Field = 'budgetUsd'; Value = [int]0; Valid = $false }
        @{ Name = 'an Int64 0'; Field = 'budgetUsd'; Value = [long]0; Valid = $false }
        @{ Name = 'a BigInteger 0'; Field = 'budgetUsd'; Value = [System.Numerics.BigInteger]::Zero; Valid = $false }
        @{ Name = 'a Double 0'; Field = 'budgetUsd'; Value = [double]0; Valid = $false }
        @{ Name = 'a Double -0'; Field = 'budgetUsd'; Value = [double]::NegativeZero; Valid = $false }
        @{ Name = 'a Decimal 0'; Field = 'budgetUsd'; Value = [decimal]0; Valid = $false }
        @{ Name = 'a Single 0'; Field = 'budgetUsd'; Value = [single]0; Valid = $false }
        @{ Name = 'a negative Decimal'; Field = 'budgetUsd'; Value = [decimal]-0.5; Valid = $false }
        @{ Name = 'a Double NaN'; Field = 'budgetUsd'; Value = [double]::NaN; Valid = $false }
        @{ Name = 'a Double +Infinity'; Field = 'budgetUsd'; Value = [double]::PositiveInfinity; Valid = $false }
        @{ Name = 'a Double -Infinity'; Field = 'budgetUsd'; Value = [double]::NegativeInfinity; Valid = $false }
        @{ Name = 'a Boolean'; Field = 'budgetUsd'; Value = $true; Valid = $false }
        @{ Name = 'a String 250'; Field = 'budgetUsd'; Value = '250'; Valid = $false }
        @{ Name = 'a Char 5'; Field = 'budgetUsd'; Value = [char]'5'; Valid = $false }
        @{ Name = 'a DateTime'; Field = 'budgetUsd'; Value = [datetime]'2026-01-01'; Valid = $false }
        @{ Name = 'an Int32 30'; Field = 'ttlMinutes'; Value = [int]30; Valid = $true }
        @{ Name = 'an Int64 1440'; Field = 'ttlMinutes'; Value = [long]1440; Valid = $true }
        @{ Name = 'a UInt64 480'; Field = 'ttlMinutes'; Value = [uint64]480; Valid = $true }
        @{ Name = 'a Byte 200'; Field = 'ttlMinutes'; Value = [byte]200; Valid = $true }
        @{ Name = 'a BigInteger 480'; Field = 'ttlMinutes'; Value = [System.Numerics.BigInteger]480; Valid = $true }
        @{ Name = 'a Double 480.0'; Field = 'ttlMinutes'; Value = [double]480.0; Valid = $true }
        @{ Name = 'a Decimal 480.0'; Field = 'ttlMinutes'; Value = [decimal]480.0; Valid = $true }
        @{ Name = 'a Single 480'; Field = 'ttlMinutes'; Value = [single]480; Valid = $true }
        @{ Name = 'an Int32 29'; Field = 'ttlMinutes'; Value = [int]29; Valid = $false }
        @{ Name = 'an Int64 1441'; Field = 'ttlMinutes'; Value = [long]1441; Valid = $false }
        @{ Name = 'a Double 480.5'; Field = 'ttlMinutes'; Value = [double]480.5; Valid = $false }
        @{ Name = 'a Decimal 29.999999999'; Field = 'ttlMinutes'; Value = [decimal]29.999999999; Valid = $false }
        @{ Name = 'a Single 480.5'; Field = 'ttlMinutes'; Value = [single]480.5; Valid = $false }
        @{ Name = 'a Double NaN'; Field = 'ttlMinutes'; Value = [double]::NaN; Valid = $false }
        @{ Name = 'a Double +Infinity'; Field = 'ttlMinutes'; Value = [double]::PositiveInfinity; Valid = $false }
        @{ Name = 'a BigInteger beyond Int64'; Field = 'ttlMinutes'; Value = [System.Numerics.BigInteger]::Parse('99999999999999999999'); Valid = $false }
        @{ Name = 'the largest UInt64'; Field = 'ttlMinutes'; Value = [uint64]::MaxValue; Valid = $false }
        @{ Name = 'a Double 1e300'; Field = 'ttlMinutes'; Value = [double]1e300; Valid = $false }
        @{ Name = 'the largest Decimal'; Field = 'ttlMinutes'; Value = [decimal]::MaxValue; Valid = $false }
        @{ Name = 'a Boolean'; Field = 'ttlMinutes'; Value = $true; Valid = $false }
        @{ Name = 'a String 480'; Field = 'ttlMinutes'; Value = '480'; Valid = $false }
        @{ Name = 'an Int32 1'; Field = 'retentionDays'; Value = [int]1; Valid = $true }
        @{ Name = 'an Int64 146000'; Field = 'retentionDays'; Value = [long]146000; Valid = $true }
        @{ Name = 'a Double 365.0'; Field = 'retentionDays'; Value = [double]365.0; Valid = $true }
        @{ Name = 'a BigInteger 146000'; Field = 'retentionDays'; Value = [System.Numerics.BigInteger]146000; Valid = $true }
        @{ Name = 'an Int32 0'; Field = 'retentionDays'; Value = [int]0; Valid = $false }
        @{ Name = 'an Int64 146001'; Field = 'retentionDays'; Value = [long]146001; Valid = $false }
        @{ Name = 'a Double 1.5'; Field = 'retentionDays'; Value = [double]1.5; Valid = $false }
        @{ Name = 'a BigInteger beyond Int64'; Field = 'retentionDays'; Value = [System.Numerics.BigInteger]::Parse('99999999999999999999'); Valid = $false }
        @{ Name = 'a String 365'; Field = 'retentionDays'; Value = '365'; Valid = $false }
    ) {
        $manifest = if ($Field -ceq 'retentionDays') { @{ spec = @{ evidence = @{ retentionDays = $Value } } } } else { @{ spec = @{ schedule = @{ frequency = 'weekly'; $Field = $Value } } } }
        $result = Test-ManifestExtension -Manifest $manifest
        $result.valid | Should -Be $Valid -Because (@($result.errors) -join ' / ')
        if (-not $Valid) { @($result.errors) | Should -HaveCount 1 }
    }
}

Describe 'Manifests that validate today keep validating' {

    It 'finds the manifest example of src/manifests/README.md' {
        $examples = @(Get-ReadmeManifestExample -Path $script:ReadmePath)
        $examples.Count | Should -BeGreaterOrEqual 1
        @($examples | Where-Object { $_.Role -ceq 'manifest' }) | Should -Not -BeNullOrEmpty -Because 'the README holds a manifest example'
    }

    It 'validates every manifest example of the README in the module, and warns only of the deprecated backupPartner' {
        foreach ($example in @(Get-ReadmeManifestExample -Path $script:ReadmePath)) {
            $result = Test-ManifestExtension -Manifest $example.Manifest
            $result.valid | Should -BeTrue -Because ($example.Label + ': ' + (@($result.errors) -join ' / '))
            @($result.warnings | Where-Object { $_ -cne "'backupPartner' is deprecated, use 'backupProvider'" }) | Should -BeNullOrEmpty -Because $example.Label
        }
    }

    It 'validates every manifest example of the README in the schema' {
        foreach ($example in @(Get-ReadmeManifestExample -Path $script:ReadmePath)) {
            $json = ConvertTo-Json -InputObject $example.Manifest -Depth 30 -Compress
            $verdict = Get-SchemaVerdict -Json $json
            $verdict.IsValid | Should -BeTrue -Because ($example.Label + ': ' + ($verdict.Messages -join '; '))
        }
    }

    It 'validates the scan foundation profile <Label> as spec.modules, and does not judge what a module entry holds' -ForEach $script:ProfileCases {
        $manifestText = '{"apiVersion":"bcdr/v1","kind":"CellManifest","spec":{"source":{"production":"prod-example-rg","backupProvider":"azure-backup"},"modules":' + (Get-Content -LiteralPath $Path -Raw) + '}}'
        (Get-SchemaVerdict -Json $manifestText).IsValid | Should -BeTrue
        foreach ($form in @('object', 'hashtable', 'yaml')) {
            $result = Test-ManifestText -Json $manifestText -As $form
            $result.valid | Should -BeTrue -Because ('the ' + $form + ' form: ' + (@($result.errors) -join ' / '))
            $result.warnings.Count | Should -Be 0
        }
    }
}

