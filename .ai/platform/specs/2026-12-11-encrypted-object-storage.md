# Encrypted file storage, S3, and backups between the nightly runs

## Why

Files uploaded by users (contracts, documents, attachments) lay on the server's volume in
plaintext, and the volume went into the backup as a tar. A project needs them in an S3
bucket, one per stage, unreadable to whoever holds the bucket, the bucket's old versions or a
backup - and erasable per tenant.

## Decisions

| Topic | Decision |
|---|---|
| Backend | `STORAGE_DSN`: `local://var/storage` or `s3://bucket[/prefix]`, chosen at runtime (`StorageAdapterFactory`). `league/flysystem-async-aws-s3`, path style, no aws-chunked bodies (S3-compatible stores) |
| Encryption | Always on, on every backend and in tests. Envelope: a random data key per owner (tenant id, or `global`) in `kernel_file_key`, sealed with libsodium secretbox by a key derived from `STORAGE_KEK`. Files: secretstream XChaCha20-Poly1305 in 64 KiB chunks, header `OEF` + version + key id |
| Which key | From the storage key's `tenants/{owner}/` prefix, not the ambient scope: a worker or `runUnscoped()` reads with the key the file was written with |
| Erasure | `DeleteTenantHandler` destroys the tenant's key rows in the same transaction. Old object versions and backups become unreadable at once |
| Downloads | Still through the signed route: an encrypted object cannot be handed to a browser. Decrypted to memory before the response starts, so a broken file is a 500, not a short 200 |
| Existing files | `make storage-encrypt` (encrypt in place, or upload to the bucket; idempotent). A plaintext object is refused with that command in the message - no silent fallback |
| Backup bucket | `BACKUP_S3_*` in `.env` become an rclone remote by environment variables; user without delete, lifecycle as retention |
| Files backup | Bucket to `<remote>/files/`, incremental, no age (already ciphertext) |
| Intraday | Hourly: new files; every 2 h: database dump to `<remote>/intraday/` (short lifecycle). WAL archiving (point in time) is the later step when the database grows |
| Kernel budget | 4500 → 5000 lines (`agents-budget.sh`): encryption at rest is a platform contract like `#[Encrypted]` columns |

## Not done

- Re-keying a tenant (new data key, re-encrypt) and rotating `STORAGE_KEK`: the key id in
  every object and `kek_fingerprint` on every row make both possible without a format change.
- HTTP range requests on downloads.
