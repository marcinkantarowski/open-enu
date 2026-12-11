<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Storage;

use League\Flysystem\FilesystemOperator;
use OpenEnu\Kernel\Doctrine\ScopeContext;
use OpenEnu\Kernel\Storage\Crypto\FileCipher;
use OpenEnu\Kernel\Storage\Crypto\FileCryptoException;
use OpenEnu\Kernel\Storage\Crypto\FileKeyProviderInterface;
use Symfony\Component\Uid\Ulid;

/**
 * Flysystem-backed storage with tenant-scoped keys.
 *
 * Keys are `tenants/{tenant}/{module}/{ulid}.{ext}`:
 *   • the tenant segment makes cross-tenant access a path traversal rather than
 *     an off-by-one, and a whole tenant's files deletable as one prefix;
 *   • the ULID means an uploaded filename never becomes a path, so `../../` and
 *     collisions are both impossible;
 *   • the original filename lives on the owning record, where it belongs.
 *
 * Every file is encrypted on the way in and decrypted on the way out, with the
 * key of the tenant named in its path (FileCipher, FileKeyProviderInterface).
 * The backend - a local volume or an S3 bucket - only ever holds ciphertext.
 * The owner comes from the key rather than from the ambient scope, so a worker
 * or a `runUnscoped()` caller reads a file with the key it was written with.
 */
final readonly class FlysystemStorage implements StorageInterface
{
    public function __construct(
        private FilesystemOperator $filesystem,
        private ScopeContext $scope,
        private UrlSignerInterface $signer,
        private FileCipher $cipher,
        private FileKeyProviderInterface $keys,
    ) {
    }

    public function write(string $module, string $filename, mixed $contents, string $contentType): string
    {
        $key = $this->buildKey($module, $filename);

        if (\is_string($contents)) {
            $source = fopen('php://memory', 'w+b') ?: throw new \RuntimeException('Cannot open a memory stream.');
            fwrite($source, $contents);
            rewind($source);
        } elseif (\is_resource($contents)) {
            $source = $contents;
        } else {
            throw new \InvalidArgumentException(sprintf(
                'Contents must be a string or a stream resource, %s given.',
                get_debug_type($contents),
            ));
        }

        // php://temp may spill to disk past 2 MB - it holds ciphertext only.
        $encrypted = fopen('php://temp', 'w+b') ?: throw new \RuntimeException('Cannot open a temp stream.');
        [$keyId, $fileKey] = $this->keys->currentKey(self::owner($key));
        $this->cipher->encrypt($source, $encrypted, $keyId, $fileKey);
        rewind($encrypted);
        // The stored object is ciphertext, whatever $contentType says; the
        // real type is the owning record's to keep, like the filename.
        $this->filesystem->writeStream($key, $encrypted, ['ContentType' => 'application/octet-stream']);
        fclose($encrypted);

        return $key;
    }

    public function read(string $key): string
    {
        $plain = '';
        $this->decrypt($key, static function (string $chunk) use (&$plain): void {
            $plain .= $chunk;
        });

        return $plain;
    }

    /**
     * Decrypted whole into memory before it is returned, so a file that cannot
     * be opened fails here - while a controller can still answer 404 or 500 -
     * and not halfway through a 200. php://memory rather than php://temp: temp
     * spills to disk, and plaintext on disk is what this class exists to avoid.
     * Bounded by STORAGE_MAX_UPLOAD_MB.
     */
    public function readStream(string $key): mixed
    {
        $plain = fopen('php://memory', 'w+b') ?: throw new \RuntimeException('Cannot open a memory stream.');
        $this->decrypt($key, static function (string $chunk) use ($plain): void {
            fwrite($plain, $chunk);
        });
        rewind($plain);

        return $plain;
    }

    public function delete(string $key): void
    {
        $this->filesystem->delete($key);
    }

    public function exists(string $key): bool
    {
        return $this->filesystem->fileExists($key);
    }

    public function size(string $key): int
    {
        return FileCipher::plaintextSize($this->filesystem->fileSize($key));
    }

    public function temporaryUrl(string $key, int $ttlSeconds = 300): string
    {
        return $this->signer->sign($key, $ttlSeconds);
    }

    /** @param callable(string): void $sink */
    private function decrypt(string $key, callable $sink): void
    {
        $owner = self::owner($key);
        $source = $this->filesystem->readStream($key);
        try {
            $this->cipher->decrypt($source, fn (int $id): string => $this->keys->keyById($owner, $id), $sink);
        } finally {
            fclose($source);
        }
    }

    /** `tenants/{owner}/...` - the tenant id, or `global`. */
    public static function owner(string $key): string
    {
        if (preg_match('#^tenants/([A-Za-z0-9_-]+)/#', $key, $m) !== 1) {
            throw new FileCryptoException(sprintf('"%s" is not a storage key this kernel wrote: no tenants/{owner}/ prefix.', $key));
        }

        return $m[1];
    }

    private function buildKey(string $module, string $filename): string
    {
        $extension = strtolower(pathinfo($filename, \PATHINFO_EXTENSION));
        $extension = preg_match('/^[a-z0-9]{1,8}$/', $extension) === 1 ? '.' . $extension : '';

        return sprintf(
            'tenants/%s/%s/%s%s',
            $this->scope->tenantId() ?? 'global',
            preg_replace('/[^a-z0-9_-]/i', '', $module) ?? 'unknown',
            (new Ulid())->toBase32(),
            $extension,
        );
    }
}
