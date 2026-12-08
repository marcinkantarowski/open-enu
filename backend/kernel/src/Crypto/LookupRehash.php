<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Crypto;

use Doctrine\DBAL\Connection;

/**
 * Recomputes a `*_hash` lookup column from the encrypted column beside it.
 *
 * For migrations: `Encryptor::hashForLookup()` became keyed, so every hash
 * written before that names nobody any more - login would find no account and
 * a duplicate check no duplicate. A migration has no container, so the
 * encryptor is built here from the same environment variable the application
 * reads; the result is the same key or the application would not boot either.
 *
 * Recomputing is idempotent by construction: the hash of a value is the same
 * however many times it is taken.
 */
final class LookupRehash
{
    /**
     * @param string|null $tenantColumn the column holding the tenant whose key encrypted `$encrypted`; null for the global key
     *
     * @return array{rehashed: int, unreadable: int}|null null when the table or a column is not there yet
     */
    public static function column(Connection $db, string $table, string $encrypted, string $hash, ?string $tenantColumn = null, string $id = 'id'): ?array
    {
        $schema = $db->createSchemaManager();
        if (!$schema->tablesExist([$table])) {
            return null;
        }
        $columns = array_map(static fn ($column): string => strtolower($column->getName()), array_values($schema->listTableColumns($table)));
        if (array_diff(array_filter([$encrypted, $hash, $tenantColumn, $id]), $columns) !== []) {
            return null;
        }

        $encryptor = self::encryptor();
        $select = sprintf('SELECT %s AS id, %s AS secret%s FROM %s WHERE %s IS NOT NULL', $id, $encrypted, $tenantColumn !== null ? ', ' . $tenantColumn . ' AS tenant' : '', $table, $encrypted);
        $done = ['rehashed' => 0, 'unreadable' => 0];

        foreach ($db->fetchAllAssociative($select) as $row) {
            try {
                $plain = $encryptor->decrypt((string) $row['secret'], $tenantColumn !== null ? (string) $row['tenant'] : null);
            } catch (\RuntimeException) {
                // A row this key cannot read was unreachable by its hash already;
                // leaving it is no worse, and one bad row must not stop the rest.
                ++$done['unreadable'];

                continue;
            }
            $db->executeStatement(sprintf('UPDATE %s SET %s = :hash WHERE %s = :id', $table, $hash, $id), ['hash' => $encryptor->hashForLookup($plain), 'id' => $row['id']]);
            ++$done['rehashed'];
        }

        return $done;
    }

    public static function encryptor(): Encryptor
    {
        $key = $_SERVER['APP_ENCRYPTION_KEY'] ?? $_ENV['APP_ENCRYPTION_KEY'] ?? getenv('APP_ENCRYPTION_KEY');
        if (!\is_string($key) || $key === '') {
            // Not a condition to skip on: the application hashes with this key
            // from its first request, so carrying on without rehashing would
            // lock every account out. Stopping the deploy is the safe outcome.
            throw new \RuntimeException('APP_ENCRYPTION_KEY is not in the environment, so lookup hashes cannot be recomputed.');
        }

        return new Encryptor(new DerivedKeyProvider($key));
    }
}
