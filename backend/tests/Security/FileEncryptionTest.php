<?php

declare(strict_types=1);

namespace App\Tests\Security;

use Doctrine\DBAL\Connection;
use OpenEnu\Kernel\Doctrine\ScopeContext;
use OpenEnu\Kernel\Storage\Crypto\DatabaseFileKeyProvider;
use OpenEnu\Kernel\Storage\Crypto\FileCryptoException;
use OpenEnu\Kernel\Storage\StorageInterface;
use Symfony\Bundle\FrameworkBundle\Test\KernelTestCase;

/**
 * Stored files, against the real container and the real database: the data
 * keys live in `kernel_file_key` sealed by STORAGE_KEK, a dump of that table
 * opens nothing without the master key, and destroying an owner's rows is
 * erasure.
 */
final class FileEncryptionTest extends KernelTestCase
{
    private const string OWNER = 'file-encryption-test';

    private Connection $db;

    protected function setUp(): void
    {
        self::bootKernel();
        $this->db = self::getContainer()->get(Connection::class);
        $this->db->executeStatement('DELETE FROM kernel_file_key WHERE owner LIKE ?', [self::OWNER . '%']);
    }

    protected function tearDown(): void
    {
        $this->db->executeStatement('DELETE FROM kernel_file_key WHERE owner LIKE ?', [self::OWNER . '%']);
        parent::tearDown();
    }

    public function testAnOwnerGetsOneKeyStoredSealed(): void
    {
        $keys = self::getContainer()->get(DatabaseFileKeyProvider::class);

        [$id, $key] = $keys->currentKey(self::OWNER);
        [$again, $same] = $keys->currentKey(self::OWNER);
        $keys->reset();

        self::assertSame([1, $key], [$again, $same]);
        self::assertSame($key, $keys->keyById(self::OWNER, $id), 'Read back from the row, not the cache.');

        $row = $this->db->fetchAssociative('SELECT sealed, kek_fingerprint FROM kernel_file_key WHERE owner = ?', [self::OWNER]);
        self::assertIsArray($row);
        self::assertStringNotContainsString(base64_encode($key), (string) $row['sealed']);
        self::assertSame($keys->fingerprint(), $row['kek_fingerprint']);
    }

    public function testTheTableAloneOpensNothingWithoutTheMasterKey(): void
    {
        self::getContainer()->get(DatabaseFileKeyProvider::class)->currentKey(self::OWNER);

        $other = new DatabaseFileKeyProvider($this->db, 'a-different-master-key-of-at-least-32-chars');

        $this->expectException(FileCryptoException::class);
        $this->expectExceptionMessage('Wrong STORAGE_KEK');
        $other->keyById(self::OWNER, 1);
    }

    public function testDestroyingTheKeysIsErasure(): void
    {
        $keys = self::getContainer()->get(DatabaseFileKeyProvider::class);
        $keys->currentKey(self::OWNER);

        $keys->destroy(self::OWNER);

        $this->expectException(FileCryptoException::class);
        $keys->keyById(self::OWNER, 1);
    }

    public function testTheWiredStorageEncryptsWithTheTenantsKey(): void
    {
        $container = self::getContainer();
        $tenant = self::OWNER . '-t';
        $container->get(ScopeContext::class)->enterTenant($tenant);
        $storage = $container->get(StorageInterface::class);

        $key = $storage->write('documents', 'umowa.pdf', '%PDF-1.7 umowa', 'application/pdf');
        try {
            $onDisk = (string) file_get_contents($container->getParameter('open_enu.storage.root') . '/' . $key);

            self::assertStringStartsWith('OEF', $onDisk);
            self::assertSame('%PDF-1.7 umowa', $storage->read($key));
            self::assertSame(1, (int) $this->db->fetchOne('SELECT count(*) FROM kernel_file_key WHERE owner = ?', [$tenant]));
        } finally {
            $storage->delete($key);
            $container->get(ScopeContext::class)->reset();
        }
    }
}
