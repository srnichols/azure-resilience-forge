# Reply fixtures of the core-security scan modules

These JSON files are the answers that the unit tests of four scan modules (backup threat verdict, defender posture, defender storage scan and
defender threat intelligence) hand to a fake `az`. Folder `wrapper` holds the error that the query wrapper reads for a missing table.

They are hand-written. Each file has the shape of the answer that the Azure service gives (Azure Resource Manager, Azure Resource Graph,
Log Analytics and the malware scan API of Defender for Storage) and holds invented values: the names, ids and hosts are placeholders such as
`<guid-1>`, `<name-2>` and `<host-3>`, and the counts and times are made up. They are not recordings of a live service, and this repository
carries no recording of one. A test that needs the recording of a live read (the outcome file of a read, the answers of a workspace that lacks
a table) skips with a reason when the recording is absent.

How the tests use them:

- A test binds the placeholders it needs (the subscription and the resource group of the test context) and plays the answers one after the
  other: the first read, the next read, the final read.
- A case that needs another answer changes a member in memory (a count, a status, an id) or reads a file of a sibling folder (for example
  `../defender-storage-scan`), whose names start with `synthetic-` or end in `.synthetic.json`.
- The names `live` and `recorded` in the test code say that a file has the shape of a real answer. They do not say that the answer was recorded.

The scan modules are built and tested offline and are not yet validated live.
