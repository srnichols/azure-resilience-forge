# Observed-shape fixtures of the pre-flight tests

These four JSON files are hand-written. They hold invented values and follow the shape of the answers that the restore pre-flight (`src/scripts/dr-pipeline/lib/RestorePreflight.psm1`) reads:

| File | What it is |
| --- | --- |
| `vault/vault.json` | A Recovery Services vault as Azure Resource Manager returns it: the id, the location, the public network access and the private endpoint connections that the pre-flight reads. |
| `quota/compute-usages.json` | The compute usages of one region: the regional vCPU counter `cores` and the family counters `standardBSFamily` and `standardDSv5Family` (and three counters that the quota check never reads). |
| `roles/permissions-vault.json` | The permissions of the caller at a vault, for an identity that holds every action. |
| `read-outcome.json` | What the reads of the pre-flight need to know about the environment: whether the permissions read works at a resource (`permissionsReadOnResource`) and the names of the vCPU counters that the quota check takes (`vcpuQuotaNames`). |

The tests read these files through `Get-ObservedFixtureText` (`tests/stage-framework/fixtures/rbac/RbacTestSupport.ps1`), bend a copy of each one (they change the id, the location, the public access or a counter) and hand it to the fake of ARM. The checks count on the counter names above and on the members that the tests change, and on nothing else.

The shapes are observed-shape: they follow what was seen once in a live answer, and no recording is published here. Recorded answers are published only with the live validation.

Built and tested offline, not yet validated live.
