<?php

declare(strict_types=1);

namespace App\Module\Identity\Migrations;

use Doctrine\DBAL\Schema\Schema;
use Doctrine\Migrations\AbstractMigration;
use OpenEnu\Kernel\Crypto\LookupRehash;

/**
 * Lookup hashes became keyed (a plain SHA-256 of an address is reversed by trying
 * them all): every stored hash is recomputed from the encrypted value. Idempotent.
 */
final class Version20261207210000 extends AbstractMigration
{
    public function getDescription(): string
    {
        return 'Identity: keyed lookup hash of the e-mail address';
    }

    public function up(Schema $schema): void
    {
        $done = LookupRehash::column($this->connection, 'identity_user', 'email', 'email_hash');
        $this->write($done === null
            ? 'identity_user.email_hash: the table or a column is not there, nothing to rehash'
            : sprintf('identity_user.email_hash: %d rehashed, %d unreadable and left as they were', $done['rehashed'], $done['unreadable']));
    }

    public function down(Schema $schema): void
    {
    }
}
