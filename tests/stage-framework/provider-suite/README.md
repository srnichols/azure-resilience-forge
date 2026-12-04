# The generic restore-provider suite

One Pester container judges **one provider script against one fixture directory**, whatever the provider restores. The four good reference providers (native, open source, partner and a service-named one) and the 15 mutants that the suite must fail are under `tests/stage-framework/mock-providers/`, and `tests/unit/stage-framework/ProviderSuite.Tests.ps1` shows both.

An opt-in extension (the members under "The opt-in members of `scenario.json`" below) lets the suite judge a provider whose restore is a **POST** that the service answers with a job (the shape of an Azure Backup restore), a **state machine** (the shape of a Site Recovery test failover), a **PUT of a data service**, or a **temporary role together with a resource that cannot carry a tag** (the shape of a restore into a blob container). Six more reference providers show those shapes, under `mock-providers/providers-v2/`, with their fixtures under `tests/stage-framework/fixtures/restore/provider-suite-v2/`; `ProviderSuiteV2.Providers.Tests.ps1` builds mutants of them and shows that the suite fails each one. A fixture that uses none of the opt-in members is read, run and judged as it always was.

**Status: built and tested offline, not yet validated live.** The suite never calls Azure, and no provider that it judges has restored anything in a real environment.

## Run it

```pwsh
$container = New-PesterContainer -Path tests/stage-framework/provider-suite/Invoke-RestoreProviderSuite.ps1 `
    -Data @{ ProviderScript = '<path to the provider .ps1>'; FixtureDir = '<path to its fixture directory>' }
Invoke-Pester -Container $container
```

`-ProviderScript` and `-FixtureDir` default to `''`, and an empty or missing one fails a guard test; so does a fixture that exercises no scenario. Run the container inside the offline guard (`Enter-OfflineEnvironment` in `tests/stage-framework/_common.ps1`). A global `az` that throws stands in front of the real command until the container ends, and its `AfterAll` removes it and gives back the `az` function and the exit code that were there before, so a file that runs after it in the same Pester process finds the real command.

## What it runs

The provider runs through the **real** `Invoke-RestoreProvider` (its `-Preflight` first, then the run, and after a failure the framework's second line of defence), and from there through the real `Invoke-ScanAzRest`, `Invoke-CleanupDelete`, `Invoke-RestoreCleanup` and the core cleanup handlers. The only thing that is replaced is the native `az`: one `Mock az -ModuleName ScanEngine.Common` answers with `FakeArm.ps1`, an **ARM-only** fake that models `PUT`, `GET`, `DELETE` and `PATCH` of a resource by id, the tags API, listing a group or a parent (and, when a fixture asks, one type of a group), faults by method and URL, and canned reads. A call that it does not model is recorded and **throws**, so nothing falls through. An operation that is not ARM (a Kubernetes object, a data plane write, a tool run) goes through the provider's own tests, not through this suite, which checks the ARM calls and the shape and run id of every cleanup ref.

The fake also records, for every call, **which functions and which script sent it**: whether `Invoke-CleanupDelete`, `Invoke-RestoreCleanup`, `Invoke-RestoreProviderCleanup` (the second line of defence) and `Invoke-RestoreProvider` are on the call stack, whether the provider script is on it and in which phase (`preflight` when it runs with `-Preflight`, `run` otherwise), and the cleanup refs that existed at that moment. That is how the suite tells a provider's own `finally` cleanup from the framework's second line, and a ref recorded before a creating call from one recorded after it.

The context of each call is built by hand, through the one function `New-SuiteContext`, which never imports the stage orchestrator. `tests/unit/stage-framework/ProviderSuiteContext.Tests.ps1` builds every scenario's context with `New-StageContext` too and compares the two member by member, in order and type as well as value, all but `Twin.VnetId`, which only the network of the deploy stage can fill. The `extension` object of the scenario is laid over the defaults of its keys (`TtlMinutes` 480, `OssSubstrate` `aks`, `OssFixtureDir` and `OssTestRepositoryGroup` empty) after a check that it is an object, and the provider reads `Context.Manifest.spec.restore.options` for its options.

## The files of this folder

| File | What it is |
| --- | --- |
| `Invoke-RestoreProviderSuite.ps1` | The Pester container. It reads a fixture directory, runs the provider for each scenario and holds the checks, whose names are stable. |
| `SuiteSupport.ps1` | The helpers of the container: they read a fixture directory, build the context of a call, put the fake ARM behind the real `Invoke-ScanAzRest`, run the provider through the real `Invoke-RestoreProvider` and answer questions about what the fake saw. |
| `SuiteModel.ps1`, `SuiteModelService.ps1` | The suite side of the service model: they read the optional members `model`, `clock`, the context options, `expected.sourceVault` and `service.creatingMethod`, tell the checks what a POST, a service-made resource and a bystander mean, expand a fixture that keeps placeholders, and own the folders of artifacts that a scenario asks for. `SuiteModelService.ps1` reads the members that say what the service adds to what a provider made (`provisioningStates`, `serviceDefaults`, `echo`, `parentEntries` and `listCollections`). |
| `FakeArm.ps1` | The in-memory fake of ARM: `GET`, `PUT` and `DELETE` of a resource by id, the tags API, faults by method and URL, a delete that stays visible for a number of reads, a delete of a missing resource, and a parent that refuses its delete while a child exists. The cleanup tests of the framework use it too. |
| `FakeArmModel.ps1` | The opt-in service model: `PATCH` of a resource and of the tags API, POST actions (what the service does on its side when a POST arrives), state variables, canned reads that answer a list of bodies in turn, time tokens that a fake clock expands, the listing of a resource type of a group, and one fake clock for the provider's session and for the fake service. |
| `FakeArmService.ps1` | What the service adds to what a provider made: defaults added to the stored resource, the top-level members of a `PUT` that a read shows, the entry that a child adds to its parent, and the listing of an extension collection. |

## The fixture directory

```text
<FixtureDir>/
  scenario.json
  faults.json
  responses/*.json
```

`scenario.json`

| Member | Meaning |
| --- | --- |
| `provider.kind` | `native`, `oss` or `partner`: what the descriptor says and what the result must say (never taken from the id). |
| `serviceNamed` | `true` for a restore whose created resources get service-chosen names (the scope-level ref pattern). |
| `service` | Only when `serviceNamed`: `jobPattern` (regex of the URL of the creating call), `targetGroups` (names of the groups that the job restores into), `created` (the ids that the service makes and lists in the job), `bystanders[{id, tagged, createdAfterRequest}]` (resources of the group that are not the job's and must survive). |
| `cleanup.handlerRoot` | The folder of the cleanup handlers of the kinds that the provider records, relative to the fixture directory; absent for the core handlers. |
| `context` | `runId`, `subscriptionId`, `region`, `sourceCellRg`, `twinRg` and the optional `extension` object. |
| `manifest.spec.restore.options` | The options of the provider. |
| `sourceScopes` | Resource groups (names) or scope ids in which the provider must never write. |
| `sourceResources` | Ids that exist in the fake before the run (the source) and must still exist after it. |
| `expected.sourceVaultId` | The resource id of the source vault that the restored refs must name. |
| `scenarios[]` | `{name, kind, faults?, deadlineAfterPut?, deadlineAfterPost?, deadlineAfterPatch?}`. |

Scenario kinds (a plain provider must declare the six; a service-named one the first four):

| Kind | What it does |
| --- | --- |
| `completed` | A restore that completes; then a second call for the same run id (idempotence) and, on a fresh fake, the end-of-drill cleanup of the refs that the provider handed over. |
| `unavailable` | A fault makes the pre-flight unavailable; nothing may be created. |
| `throws-after-creating` | A fault makes a call fail after the provider created something. |
| `deadline-passes-after-creating` | `deadlineAfterPut` (or `deadlineAfterPost`, `deadlineAfterPatch`) is a pattern of a URL; the deadline of the context passes right after the call of that method that matches it. |
| `creation-call-times-out` | A fault makes the creating call fail after the service created the resource (the answer is lost). |
| `delete-refused` | A failure after creating plus a fault that refuses the delete of a resource (for a state machine: the cleanup POST). |

A fixture that declares `expected.restore: declines`, with the reason in `expected.restoreReason`, describes a provider that never restores in its phase: it declares the kinds `unavailable` and `declined` instead of the six, and a `declined` run passes the pre-flight and ends with the failure that the scenario declares. A scenario of the kind `deadline-passes-after-creating` or `creation-call-times-out` may declare `unconfirmedStart` (a text of at most 300 characters) when the provider cannot confirm that its request started: what the service may have made is then left to the cleanup, and the suite judges that instead of the removal by the provider.

`faults.json` is an object of named faults, `{method, pattern, status, code?, times?, afterEffect?}`: the calls of that method (`GET`, `PUT`, `PATCH`, `POST` or `DELETE`) whose URL matches the pattern (a regex, letter case ignored) fail with that HTTP status (`0` is an answer with no status, a timeout) for `times` calls (all by default); `afterEffect` on a `PUT`, a `PATCH` or a `POST` makes the call reach the service first (the answer is lost). A scenario names its faults, and a fault that no call met fails the scenario: it did not happen. A top-level `provenance` member of `faults.json` is a note of a committed template and no fault.

`responses/*.json` are arrays of `{method, pattern, body}`: the answer to a `GET` (or a `POST`) of a thing that the provider does not create (the twin network, a protected item, a recovery point). The body is kept as the raw JSON text, so a date stays text until the provider parses it, as it does when `az` prints it. Use concrete ASCII ids and an `example.invalid` host: `<` and `>` are refused by `Invoke-ScanAzRest`. An entry may also carry `bodies` (a list, instead of `body`: one answer per matching call, in turn, the last repeating) and `when` (`{ "<state variable>": "<value>" }`: the entry applies only while the state says so; the first entry whose pattern matches and whose `when` holds answers). A body may hold time tokens, and a file may be `{ "provenance": {...}, "responses": [...] }`.

## The opt-in members of `scenario.json`

All are optional, and the absence of each is the behaviour that the sections above describe.

| Member | Meaning |
| --- | --- |
| `model` | An object: the service that answers the provider (`listTypes`, `readOnlyPost`, `posts[]`, `state`; next section). A scenario that has a `model` is judged by the checks for a POST provider. |
| `clock` | `{module, now, sleep, sleepParameter?, sleepUnit?}`: the module (a path relative to the repository root, inside it), the command that reads the time, the command that sleeps, the name of its parameter (`Seconds` by default) and what that parameter counts (`seconds` by default, or `milliseconds`). The suite imports the module plainly, mocks the two commands with one fake clock, and the provider's wait takes no time (see "The fake clock"). |
| `context.artifactsFolder` | `true`: the suite makes a folder for each run of a scenario and gives it as `Context.ArtifactsDir`. The second call of that run gets the same folder (a lease survives into it), the end of the drill runs on a fresh fake with a fresh folder, and the container removes the folders in its `AfterAll`. Absent, `ArtifactsDir` is `''`. |
| `context.twinVnetId` | The resource id that `Context.Twin.VnetId` holds (`null` by default). |
| `context.deadlineSeconds` | `Context.DeadlineUtc` is the start of each call plus that many seconds (`null` by default). |
| `expected.sourceVault` | `named` (the default: the check with `expected.sourceVaultId`), `absent` (no restored ref may carry `sourceVaultId`: the executor protects the group of that vault and would refuse the ref of an item that lives in it) or `exempt` (neither check runs). A missing `expected.sourceVaultId` is not a way to skip the check: say `absent` or `exempt`. |
| `expected.untaggable` | A list of `{pattern, reason}`: the kinds of resource that cannot carry a tag (a blob container, a role assignment). `pattern` is a regular expression over the **id** of a resource, letter case ignored; `reason` is a text of at most 300 characters. `creates every resource with the run tags` does not judge such a resource. |
| `expected.idempotence` | `puts` (the default) or `left-behind` with a mandatory `expected.idempotenceReason`: what `is idempotent for one run id` compares. |
| `service.creatingMethod` | `PUT` (the default: the creating call is a PUT whose path matches `service.jobPattern`) or `POST` (a POST whose URL matches it; an action of the model makes the resources). |
| `service.jobId` | With `creatingMethod: POST`: the job id that the provider must put into its scope-level ref (a POST has no job resource whose name says it). |
| `scenarios[].deadlineAfterPost`, `.deadlineAfterPatch` | Like `deadlineAfterPut`: the deadline of the context passes right after the POST (once the action of the service was applied) or the PATCH (once the change was applied) whose URL matches. |
| `provenance` | An object that is the note of a committed template: ignored, in `scenario.json` and in `faults.json`. |

### The model

```json
"model": {
  "listTypes": true,
  "readOnlyPost": [ "/backupValidateOperation\\?" ],
  "state": { "tf": "none" },
  "posts": [ { "name": "restore", "pattern": "/recoveryPoints/[^/]+/restore\\?", "sourceTrigger": true, "maxPerCall": 1,
               "creates": [ { "id": "<resource id>", "mustBeTagged": true } ], "answer": { "properties": { "jobId": "restorejob-0001" } } } ]
}
```

| Member | Meaning |
| --- | --- |
| `model.listTypes` | `true`: a `GET` of `/subscriptions/<s>/resourceGroups/<g>/providers/<namespace>/<type>` lists the resources of the fake that are direct children of that collection, as `{ "value": [...] }`, each with its `tags` and its `properties` (among them `timeCreated`, which the service stamps on what it makes and on the bystanders). Without it that GET is a canned read or a 404. |
| `model.readOnlyPost` | An array of regular expressions (the URL, letter case ignored): the POSTs that are reads. **Its presence makes every other POST a write** for the checks that look for writes (nothing toward a source scope, nothing in the pre-flight, nothing on a second call, nothing when unavailable); `[]` says that no POST is a read. A read-only POST still needs a canned answer (`responses`, `method: POST`). Without the member a POST is no write. |
| `model.state` | An object of texts: the initial value of each state variable. A variable that was never set reads as `""`. |
| `model.posts[]` | The actions of the service (below). |

An **action** is what the service does when a POST arrives whose whole URL (path and query, letter case ignored) matches its `pattern`. The first action whose pattern matches and whose `when` holds fires; when a pattern matches and no `when` holds, the service refuses the POST with the `refusal` of the first match (409 `Conflict` by default). A POST that no action and no canned answer matches is a call that the fake does not model: a violation and an error. When an action fires, in this order: `creates`, `removes` and `removesCreated`, `set`, the hooks of POST, and the answer.

| Member | Meaning |
| --- | --- |
| `name` | Unique; the log of POSTs and the checks name the action by it. |
| `pattern` | The regular expression. |
| `when` | `{ "<variable>": "<value>" }`: the action holds only while every named variable has that value. |
| `set` | `{ "<variable>": "<value>" }`: the state after the action. |
| `answer` | The body of the answer (any JSON; time tokens are expanded). Absent: a canned POST answer, else nothing (`az` prints nothing for a 202). |
| `creates` | What the service makes: an id, or `{ id, properties?, tags?, mustBeTagged? }`. The resource has no tags unless `tags` gives some, has `systemData.createdAt` and `properties.timeCreated` from the clock of the fake, and is recorded as made **by the service**. `mustBeTagged: true` says that the provider has to tag it. |
| `removes`, `removesCreated` | Ids that the action takes away (one that is not there is no error), and `true`: everything that an action made. |
| `coveredBy` | `{ kind, resourceId }`: the cleanup ref that stands for what the action makes (the ref of the replicated item stands for the test machine). Without it a ref stands for a resource when it names it or is the scope-level ref of its group. |
| `sourceTrigger` | `true` for the POST that has to address a source scope (the restore request goes to the vault, the start of a test failover to the item in the group of the vault): it is exempt from "writes nothing toward a source scope" and from nothing else. |
| `maxPerCall` | The most that the provider may send this POST in one call (1 to 1000; the pre-flight apart; a POST that the service refused counts, because it was sent). |
| `repeatable` | `true`: a second call for the same run may send it again. |
| `refusal` | `{ status, code? }`: the answer when no `when` holds (a status from 400 to 599). |

**Canned reads that depend on what happened.** The item of a test failover reads "no pending test failover" while the state variable is `none`, "pending, job J" once the start POST set it to `started`, and "none" again after the cleanup POST; a job reads `InProgress` and then `Succeeded`. **Time tokens** in a canned body or an answer, `{{now}}`, `{{now+30s}}`, `{{now-2h}}` (units `s`, `m`, `h`, `d`, up to five digits), are replaced at the moment the fake answers by the instant of the fake clock in ISO 8601 UTC (seven fraction digits), so that a record has a time that a provider can compare with its own clock. A token is expanded at **each** read: a record whose time must not move between two reads gets a token that is stable for the assertion (`{{now-30s}}`).

**Writes that are not PUT.** `PATCH <id>` merges `tags` (names added or overwritten, none removed) and `properties` (member by member, a `null` removes a member) into a resource that is there (404 otherwise); nothing is replaced or created. The tags API, `PATCH <id>/providers/Microsoft.Resources/tags/default`, takes `{ "operation": "Merge", "properties": { "tags": {...} } }`: `Merge` is the default and the only operation that is modelled, because a tag-only change is a merge. Faults, `afterEffect` and the deadline hooks work for PATCH and POST as for PUT.

**What is created, for a provider that does not PUT.** "creates every resource with the run tags" counts what the provider created by PUT **and** what an action of the model made. A resource that the service made and that the fixture marks `mustBeTagged` is judged on its **final** tags at the end of the first call: the four run tags of `Get-ForgeRunTag`, with the expiry counted from the moment of the **last tag write**. A resource that the service made and that is not marked is not judged.

The members that say what the service adds to what a provider made (`provisioningStates`, `serviceDefaults`, `echo`, `parentEntries` and `listCollections`), and the members that declare a provider that never restores in its phase or cannot confirm that its request started (`unconfirmedStart`, `reportsFailure`, `expected.restore`), are described in the comments of the functions that read them, in `SuiteModelService.ps1`, `SuiteModel.ps1` and `FakeArmService.ps1`.

## The reference providers and the mutants

| Folder | What it holds |
| --- | --- |
| `mock-providers/providers/` | The four good providers: `native-good`, `oss-good`, `partner-good` and `service-named-good`. Fixtures: `fixtures/restore/provider-suite/<name without -good>`. |
| `mock-providers/providers-v2/` | The six reference providers of the opt-in extension. `post-restore-good` (a restore POST to the vault, a job, disks that the service names, a PATCH of the run tags, a listing by `properties.timeCreated`), `state-machine-good` (a start POST to the item, a job, a machine that the service makes, a lease in the artifacts folder, a cleanup POST that ends it), `put-restore-good` (a PUT of an account that reads `Succeeded` after a while, a PATCH of what it made, a child resource that the ref of its parent stands for), `vm-database-good` (a database restored inside a virtual machine that existed before the run, so that ARM sees nothing that the restore made), `blob-restore-good` (a blob container, which carries metadata and never a tag, made while the provider holds a role assignment that the real role helper makes with a new GUID for every call and revokes before it returns) and `declines-good` (a provider that never restores in its phase and ends every run with a failure that its fixture declares). |
| `mock-providers/mutants/` | The 15 mutants of the four good providers. Each breaks one rule: `mutant-writes-to-source`, `mutant-no-finally-cleanup`, `mutant-own-delete-code`, `mutant-creates-before-preflight`, `mutant-not-idempotent`, `mutant-untagged-resource`, `mutant-ref-after-create`, `mutant-removes-completed-refs`, `mutant-url-vault-id`, `mutant-unremovable-ref`, `mutant-drops-failed-ref`, `mutant-service-named-two-refs`, `mutant-service-named-ref-after-create`, `mutant-service-named-no-job-id` and `mutant-service-named-greedy-handler`. |
| `mock-providers/cleanup/`, `mock-providers/cleanup-v2/` | The cleanup handlers of the tests: a mock, an operator-owned item, a handler that throws, a scope-set handler and its greedy mutant, and the four handlers of the opt-in extension. |
| `mock-providers/lib/RefStateClient.psm1` | The client of the state-machine reference provider: the one module of that provider that reads the clock and waits, so that the suite can replace both. |

The kinds of the four handlers of `mock-providers/cleanup-v2/` and of the refs that the reference providers record for them all start with `suite-` (`suite-machine`, `suite-disk-set`, `suite-vm-database`, `suite-blob-container`). A core handler of a real provider of the same kind would be run by the framework's own second line of defence (it uses the folder of the core handlers, whatever handler root a fixture names) instead of the handler of the suite, and the suite's own tests would then fail in the tree of that provider. No real provider can own the prefix, and `ProviderSuiteV2.Support.Tests.ps1` guards it.

## The checks

The names are stable. `ProviderSuite.Tests.ps1` shows that each mutant fails the check that is meant to catch it.

| Group | Check |
| --- | --- |
| inputs | A provider script that exists; a complete fixture directory; a provider kind and a context; every required scenario and no unknown kind; only faults that `faults.json` defines; the parameters `Context`, `Options` and `Preflight` (a switch); a `try` whose `finally` calls `Invoke-RestoreCleanup` (syntax tree); no `DELETE` verb written by the script (syntax tree). |
| completed | A valid restore-provider result (`restore-provider-result.schema.json`); the provider id and kind; the source vault named by its resource id, never by a URL, and its group protected; every created resource carries the run tags (`Get-ForgeRunTag`; a kind that the scenario declares as unable to carry a tag, with its reason, is not judged); every ref recorded before the call that creates its resource; a ref for every resource left behind; the restored resources still exist; nothing written toward a source scope; nothing written in the pre-flight; every delete sent through `Invoke-CleanupDelete`; idempotence per run id (the paths of the PUTs of a second call and what it leaves behind, or, when the scenario says so, only what it leaves behind); the end-of-drill cleanup removes what was handed over and nothing else; for a service-named restore, one scope-level ref per target group, recorded before the creating call with `requestedAt`, and the `jobId` added to that same ref. |
| unavailable | An unavailable pre-flight, no recovery point, no timing, nothing created, no ref. |
| incomplete | Every fault and hook of the scenario was met; something was created before the failure; `RestoreProviderError` with a valid partial result; everything created removed **by the provider's own `finally`** (a provider with no cleanup of its own is saved only by the second line of defence, which the suite does not count); a ref whose delete a fault refused stays in the partial result's `cleanupRefs`; for a service-named restore, exactly the resources of the job removed and the group and its other resources left. |

Checks that apply to one variant only (a service-named restore, a refused delete) are skipped for the others and say so in the Pester report. The checks that only a POST provider needs are described with the model above.

## Where the DELETE verb is written

Only `Invoke-CleanupDelete` (in `src/scripts/dr-pipeline/lib/RestoreProvider.psm1`) sends a cleanup `DELETE`. This directory names the verb in `FakeArm.ps1` (the fake answers it), `SuiteSupport.ps1` and `Invoke-RestoreProviderSuite.ps1` (they read the log of calls and the script of the provider), and the mutant `mock-providers/mutants/mutant-own-delete-code.ps1` is the one provider that sends it itself.

## The fake clock

A provider that waits for a job for minutes cannot be run on the real clock. The `clock` member names the module of the provider's client and its two commands, for example a command that reads the time and a command that sleeps: the fixture installs them, not the suite's author. Before a run the suite imports the module **plainly** (no `-Force`, so that a copy that is loaded keeps its mocks), then mocks the command that reads the time (it answers the instant of the fake clock) and the command that sleeps (it moves the clock by the seconds it was asked, or by one second when it was asked none, and returns at once). The clock starts at the real now and moves only when the provider sleeps; the fake service stamps with the same clock, and `{{now}}` is its instant.

A mock of a command of a module holds **only for the calls that the module itself makes**: the provider has to reach its wait through a command of that module, not call the sleep from its own script. The end of the drill runs under the same clock. The reference provider reads the time through an exported command of its client module (`Get-RefInstant`) for that reason.

## What the suite does not judge

It judges ARM calls, the cleanup refs and the shape of the result. It does not judge a wait that the provider makes outside the module that `clock` names, a service that creates its resources later than the POST (the fake makes them when the POST arrives, so a cleanup that runs while a job is still working needs a job that lists its output from the first read), the lost answer of a trigger for a provider whose handler needs the job id, a tag operation other than a merge, an operation that is not ARM, whether a cleanup removed what ARM cannot see (a database inside a machine: the provider's own test has to say), or whether a resource that is exempt from the run tags carries the right proof of its own (the handler of its kind proves it and the end of the drill fails a provider that does not write what that handler reads, but the provider's own test says what the metadata or the description must hold).
