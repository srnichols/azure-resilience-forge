# Ledger receipt fixtures

The files `learn-receipt-p256.json` and `learn-receipt-p384-claims.json` copy the two JSON examples in Microsoft Learn, **Azure confidential ledger write transaction receipts**, sections "Write transaction receipt content" and "Write transaction receipt content with application claims".

- Source: https://learn.microsoft.com/en-us/azure/confidential-ledger/write-transaction-receipts
- Retrieved: 2026-12-01
- Microsoft Learn page date: 2026-10-19
- Attribution: Microsoft Learn documentation; the examples are used as verification vectors.

The first node certificate uses P-256. The second uses P-384 and includes one `LedgerEntry` application claim. Learn does not publish the service identity certificate with these examples, so the receipt unit tests exercise the leaf, Merkle root, node signature, node id, and claims-digest steps on them. The endorsement step is exercised with certificates generated in memory by the tests.
