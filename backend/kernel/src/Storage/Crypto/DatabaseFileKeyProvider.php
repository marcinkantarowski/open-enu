<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Storage\Crypto;

use Doctrine\DBAL\Connection;
use Symfony\Contracts\Service\ResetInterface;

/**
 * Envelope encryption: a random data key per owner, stored in
 * `kernel_file_key` sealed by the master key (STORAGE_KEK), which never touches
 * the database.
 *
 * A database dump alone opens nothing, and neither does a bucket dump: it takes
 * both plus the master key. That is what lets erasure be a DELETE of one row.
 *
 * Written through DBAL inside whatever transaction is open. The first write of
 * a new owner inserts its key with ON CONFLICT DO NOTHING and reads back the
 * winner, so two first uploads racing end up on one key. A transaction that
 * rolls back takes its key with it, and the object it wrote becomes an
 * unreadable orphan - which is what the owning row's rollback made it anyway.
 */
final class DatabaseFileKeyProvider implements FileKeyProviderInterface, ResetInterface
{
    private const string INFO = 'open-enu:file-kek:v1';

    /** @var array<string, string> "owner:id" => key */
    private array $cache = [];

    public function __construct(
        private readonly Connection $db,
        #[\SensitiveParameter] private readonly string $masterSecret,
    ) {
    }

    public function currentKey(string $owner): array
    {
        $row = $this->latest($owner);
        if ($row === null) {
            $this->db->executeStatement(
                'INSERT INTO kernel_file_key (owner, key_id, sealed, kek_fingerprint) VALUES (?, 1, ?, ?) ON CONFLICT DO NOTHING',
                [$owner, $this->seal(sodium_crypto_secretstream_xchacha20poly1305_keygen()), $this->fingerprint()],
            );
            $row = $this->latest($owner) ?? throw new FileCryptoException(sprintf('Could not create a file key for %s.', $owner));
        }

        $id = (int) $row['key_id'];

        return [$id, $this->cache["$owner:$id"] ??= $this->unseal($row, $owner)];
    }

    public function keyById(string $owner, int $keyId): string
    {
        if (isset($this->cache["$owner:$keyId"])) {
            return $this->cache["$owner:$keyId"];
        }

        /** @var array{key_id: int|string, sealed: string, kek_fingerprint: string}|false $row */
        $row = $this->db->fetchAssociative(
            'SELECT key_id, sealed, kek_fingerprint FROM kernel_file_key WHERE owner = ? AND key_id = ?',
            [$owner, $keyId],
        );
        if ($row === false) {
            throw new FileCryptoException(sprintf(
                'No file key %d for %s. Its keys were destroyed (the tenant was deleted), or this database is not the one the file was written against.',
                $keyId,
                $owner,
            ));
        }

        return $this->cache["$owner:$keyId"] = $this->unseal($row, $owner);
    }

    public function destroy(string $owner): void
    {
        $this->db->executeStatement('DELETE FROM kernel_file_key WHERE owner = ?', [$owner]);
        $this->cache = array_filter($this->cache, static fn (string $k): bool => !str_starts_with($k, "$owner:"), \ARRAY_FILTER_USE_KEY);
    }

    public function reset(): void
    {
        $this->cache = [];
    }

    /** A short, non-secret name for the master key: which one sealed a row. */
    public function fingerprint(): string
    {
        return substr(hash('sha256', $this->kek()), 0, 16);
    }

    /** @return array{key_id: int|string, sealed: string, kek_fingerprint: string}|null */
    private function latest(string $owner): ?array
    {
        /** @var array{key_id: int|string, sealed: string, kek_fingerprint: string}|false $row */
        $row = $this->db->fetchAssociative(
            'SELECT key_id, sealed, kek_fingerprint FROM kernel_file_key WHERE owner = ? ORDER BY key_id DESC LIMIT 1',
            [$owner],
        );

        return $row === false ? null : $row;
    }

    private function seal(string $key): string
    {
        $nonce = random_bytes(\SODIUM_CRYPTO_SECRETBOX_NONCEBYTES);

        return base64_encode($nonce . sodium_crypto_secretbox($key, $nonce, $this->kek()));
    }

    /** @param array{key_id: int|string, sealed: string, kek_fingerprint: string} $row */
    private function unseal(array $row, string $owner): string
    {
        $raw = base64_decode($row['sealed'], true) ?: '';
        $key = sodium_crypto_secretbox_open(
            substr($raw, \SODIUM_CRYPTO_SECRETBOX_NONCEBYTES),
            substr($raw, 0, \SODIUM_CRYPTO_SECRETBOX_NONCEBYTES),
            $this->kek(),
        );
        if ($key === false) {
            throw new FileCryptoException(sprintf(
                'File key %s of %s was sealed under master key %s, and this environment has %s. Wrong STORAGE_KEK - fix the key, delete nothing.',
                $row['key_id'],
                $owner,
                $row['kek_fingerprint'],
                $this->fingerprint(),
            ));
        }

        return $key;
    }

    private function kek(): string
    {
        if (\strlen($this->masterSecret) < 32) {
            throw new FileCryptoException('STORAGE_KEK is missing or shorter than 32 characters. Files cannot be written or read without it; `make env` generates one.');
        }

        return hash_hkdf('sha256', $this->masterSecret, \SODIUM_CRYPTO_SECRETBOX_KEYBYTES, self::INFO);
    }
}
