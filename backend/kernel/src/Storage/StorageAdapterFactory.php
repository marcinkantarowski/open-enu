<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Storage;

use AsyncAws\S3\S3Client;
use League\Flysystem\AsyncAwsS3\AsyncAwsS3Adapter;
use League\Flysystem\FilesystemAdapter;
use League\Flysystem\Local\LocalFilesystemAdapter;

/**
 * Picks the storage backend from STORAGE_DSN, at runtime.
 *
 *   local://var/storage    the local volume (dev, and the default)
 *   s3://bucket[/prefix]   an S3-compatible bucket; endpoint, region and keys
 *                          from STORAGE_S3_*
 *
 * No module knows which one is running. Both hold ciphertext only: encryption
 * sits above this, in FlysystemStorage.
 */
final class StorageAdapterFactory
{
    public static function create(
        string $dsn,
        string $localRoot,
        string $endpoint,
        string $region,
        string $accessKey,
        #[\SensitiveParameter] string $secretKey,
    ): FilesystemAdapter {
        if ($dsn === '' || str_starts_with($dsn, 'local://')) {
            return new LocalFilesystemAdapter($localRoot);
        }

        if (!str_starts_with($dsn, 's3://')) {
            throw new \InvalidArgumentException(sprintf('STORAGE_DSN "%s" is neither local:// nor s3://bucket.', $dsn));
        }

        $path = trim(substr($dsn, 5), '/');
        [$bucket, $prefix] = array_pad(explode('/', $path, 2), 2, '');
        $missing = array_keys(array_filter([
            'bucket in STORAGE_DSN' => $bucket,
            'STORAGE_S3_ENDPOINT' => $endpoint,
            'STORAGE_S3_REGION' => $region,
            'STORAGE_S3_ACCESS_KEY' => $accessKey,
            'STORAGE_S3_SECRET_KEY' => $secretKey,
        ], static fn (string $v): bool => $v === ''));
        if ($missing !== []) {
            throw new \InvalidArgumentException('S3 storage is selected, but these are empty: ' . implode(', ', $missing) . '.');
        }

        return new AsyncAwsS3Adapter(new S3Client([
            'endpoint' => $endpoint,
            'region' => $region,
            'accessKeyId' => $accessKey,
            'accessKeySecret' => $secretKey,
            // S3-compatible stores (OVH, MinIO) answer on the path style and do
            // not all accept aws-chunked uploads.
            'pathStyleEndpoint' => 'true',
            'sendChunkedBody' => 'false',
        ]), $bucket, $prefix);
    }
}
