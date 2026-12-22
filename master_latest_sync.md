# Latest master sync

- Master commit `fa4ec18f5647fafaa75709f6d9c6fc12eb1d5988`
- Previous audited master commit `e7967480bbf88cdfa227030739e30b50f2e293a0`
- LUI base for full recheck `800bedfd9b8d24e7c2307657e04fbcca031c9546`
- Audit date 2026-12-22

| Master change | LUI sync |
| --- | --- |
| #14082 | Replay shared DB batches with one live transaction ID without repeating delete expansion or history updates. |
| #14214 | Use the configured journal format in the shared DB. Exclude journals from exact ordinary-page title matches in both DB implementations. Keep native day and UUID lookup. |
| #14054 | Check the choice block UUID in the shared property builder. |
| #14103, #14106, #14997 | Document existing push configuration and failed transaction recovery. Do not port the old renderer indicator. |
| `20e16238b7` | Look up property cardinality outside the touched entity set when validating imports. Cover a class import in the native transaction-scope regression. |
| `d61c2880c1` | Skip the Base UI checkbox DOM fix. LUI does not use the Shui confirm dialog. |
| `3acd4b6f1c` | Keep existing deterministic graph IDs, bounded snapshot pages and journal-prefix checksums. Pin staging receipts even without an attempt, reject invalid receipts, resume interrupted unpublished uploads and prevent double compression. Keep strict final checksum validation: the native uploader sends a receipt. |
| `7f6168ce1d` | Return current readiness on retry, retire deleted reservations and preserve omitted profile fields. Apply D1 migration 0012 before deploying the Worker. |
| `329f10fc32` | Verify legacy checksums on a current mismatch instead of scanning every cold graph. The native client already posts mismatch reports. Keep eager validation for missing or malformed checksums and encryption mode changes. |
| `d3d52af0a6` | Already handled in the native replay paths: skip deterministic template defaults without dropping later edits. |
| `419e8ac375` | The web and native cloud indicators already use a 7 px right inset. |
| `8f9472dc8f`, `fa4ec18f56` | Existing worker pauses denied transfers per graph and credential, then resumes deferred titles and missing assets on reconnect. |

## Verification

- DB sync: 306 tests passed. Applied migrations 0001–0012 to disposable SQLite and checked backfill and deletion triggers.
- Native: export, search, both sync suites and 140 endpoint, property and exporter tests passed.
- Rechecked #15261, previously ported through `7b80180ba1`. A temporary native worker run with 100,000 objects under five class levels returned 20 initial choices in 0.9 ms. Exact multiword queries for Object 99999, 7999 and 45678 each ranked the target first in 6.8–7.9 ms. These are single-run in-memory worker timings, not browser or UI latency.
