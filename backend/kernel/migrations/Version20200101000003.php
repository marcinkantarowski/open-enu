<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Migrations;

use Doctrine\DBAL\Schema\Schema;
use Doctrine\Migrations\AbstractMigration;

/**
 * File data keys: one random key per owner (a tenant, or `global`), sealed by
 * STORAGE_KEK, which never touches the database (DatabaseFileKeyProvider).
 *
 * `owner` is text and carries no foreign key: the kernel knows nothing of the
 * tenant table, and `global` is not a tenant. Deleting a tenant destroys its
 * rows from the Tenant module, in the same transaction.
 *
 * Idempotent; stamped in the past for the reason Version20200101000000 gives.
 */
final class Version20200101000003 extends AbstractMigration
{
    public function getDescription(): string
    {
        return 'Kernel: per-tenant data keys for encrypted file storage';
    }

    public function up(Schema $schema): void
    {
        $this->addSql(<<<'SQL'
            CREATE TABLE IF NOT EXISTS kernel_file_key (
                owner           VARCHAR(64)  NOT NULL,
                key_id          INT          NOT NULL,
                sealed          TEXT         NOT NULL,
                kek_fingerprint VARCHAR(16)  NOT NULL,
                created_at      TIMESTAMPTZ  NOT NULL DEFAULT now(),
                PRIMARY KEY (owner, key_id)
            )
            SQL);
    }

    public function down(Schema $schema): void
    {
        $this->addSql('DROP TABLE IF EXISTS kernel_file_key');
    }
}
