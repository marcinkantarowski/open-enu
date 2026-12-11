<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Storage;

use League\Flysystem\Filesystem;
use League\Flysystem\Local\LocalFilesystemAdapter;
use OpenEnu\Kernel\Storage\Crypto\FileCipher;
use OpenEnu\Kernel\Storage\Crypto\FileCryptoException;
use OpenEnu\Kernel\Storage\Crypto\FileKeyProviderInterface;
use OpenEnu\Kernel\Storage\FlysystemStorage;
use OpenEnu\Kernel\Storage\UrlSignerInterface;
use OpenEnu\Kernel\Tests\Support\BuildsScopeContext;
use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\TestCase;

/**
 * What a module sees is plaintext; what the backend holds is ciphertext under
 * the key of the tenant in the path. Against a real local adapter, because what
 * lands on the disk is the point.
 */
#[CoversClass(FlysystemStorage::class)]
final class FlysystemStorageTest extends TestCase
{
    use BuildsScopeContext;

    private string $root;
    private InMemoryFileKeys $keys;

    protected function setUp(): void
    {
        $this->root = sys_get_temp_dir() . '/oe-storage-' . bin2hex(random_bytes(4));
        $this->keys = new InMemoryFileKeys();
    }

    protected function tearDown(): void
    {
        exec('rm -rf ' . escapeshellarg($this->root));
    }

    public function testAModuleReadsPlaintextAndTheDiskHoldsCiphertext(): void
    {
        $storage = $this->storage('tenant-a');
        $key = $storage->write('documents', 'umowa.pdf', '%PDF-1.7 umowa', 'application/pdf');

        self::assertStringStartsWith('tenants/tenant-a/documents/', $key);
        $onDisk = (string) file_get_contents($this->root . '/' . $key);
        self::assertStringStartsWith('OEF', $onDisk);
        self::assertStringNotContainsString('umowa', $onDisk);

        self::assertSame('%PDF-1.7 umowa', $storage->read($key));
        self::assertSame('%PDF-1.7 umowa', stream_get_contents($storage->readStream($key)));
        self::assertSame(\strlen('%PDF-1.7 umowa'), $storage->size($key));
    }

    public function testAStreamIsEncryptedToo(): void
    {
        $storage = $this->storage(null);
        $in = fopen('php://memory', 'w+b') ?: self::fail();
        fwrite($in, str_repeat('x', 200_000));
        rewind($in);

        $key = $storage->write('exports', 'big.csv', $in, 'text/csv');

        self::assertStringStartsWith('tenants/global/', $key);
        self::assertSame(200_000, $storage->size($key));
        self::assertSame(str_repeat('x', 200_000), $storage->read($key));
    }

    public function testEachTenantHasItsOwnKeyAndTheKeyFollowsThePathNotTheScope(): void
    {
        $a = $this->storage('tenant-a')->write('documents', 'a.txt', 'of A', 'text/plain');

        // Read under another tenant's scope - a worker, or runUnscoped(): the
        // path decides the key, so the file still opens with the key it was
        // written with. Access control is the owning record's job.
        self::assertSame('of A', $this->storage('tenant-b')->read($a));
        self::assertSame(['tenant-a'], $this->keys->owners());
    }

    public function testDestroyingATenantsKeysMakesItsFilesUnreadable(): void
    {
        $storage = $this->storage('tenant-a');
        $key = $storage->write('documents', 'a.txt', 'of A', 'text/plain');

        $this->keys->destroy('tenant-a');

        $this->expectException(FileCryptoException::class);
        $storage->read($key);
    }

    private function storage(?string $tenant): FlysystemStorage
    {
        return new FlysystemStorage(
            new Filesystem(new LocalFilesystemAdapter($this->root)),
            $this->scopeContext($tenant),
            $this->createStub(UrlSignerInterface::class),
            new FileCipher(),
            $this->keys,
        );
    }
}

/** Real keys, held in memory: the rules under test are the cipher's and the path's. */
final class InMemoryFileKeys implements FileKeyProviderInterface
{
    /** @var array<string, array<int, string>> */
    private array $keys = [];

    public function currentKey(string $owner): array
    {
        $this->keys[$owner] ??= [1 => sodium_crypto_secretstream_xchacha20poly1305_keygen()];

        return [1, $this->keys[$owner][1]];
    }

    public function keyById(string $owner, int $keyId): string
    {
        return $this->keys[$owner][$keyId] ?? throw new FileCryptoException("No file key $keyId for $owner.");
    }

    public function destroy(string $owner): void
    {
        unset($this->keys[$owner]);
    }

    /** @return list<string> */
    public function owners(): array
    {
        return array_keys($this->keys);
    }
}
