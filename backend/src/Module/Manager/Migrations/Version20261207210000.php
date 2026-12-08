<?php

declare(strict_types=1);

namespace App\Module\Manager\Migrations;

use Doctrine\DBAL\Schema\Schema;
use Doctrine\Migrations\AbstractMigration;
use OpenEnu\Kernel\Crypto\LookupRehash;

/**
 * Lookup hashes became keyed: a plain SHA-256
 * of an address is reversed by trying every one, so the hash gave back what the
 * encrypted column beside it protects. Every stored hash is recomputed with the
 * key, from the encrypted value. Idempotent - a hash is the same every time.
 */
final class Version20261207210000 extends AbstractMigration
{
    public function getDescription(): string
    {
        return 'Manager: keyed lookup hash of the operator\'s e-mail address';
    }

    public function up(Schema $schema): void
    {
        $done = LookupRehash::column($this->connection, 'platform_manager', 'email', 'email_hash');
        $this->write($done === null
            ? 'platform_manager.email_hash: the table or a column is not there, nothing to rehash'
            : sprintf('platform_manager.email_hash: %d rehashed, %d unreadable and left as they were', $done['rehashed'], $done['unreadable']));
    }

    public function down(Schema $schema): void
    {
        // The hashes are recomputed from the encrypted column; there is nothing to put back.
    }
}
