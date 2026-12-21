<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Storage\Crypto;

/**
 * One data key per owner (a tenant, or `global` for files written outside a
 * tenant), sealed by the master key.
 *
 * Destroying an owner's keys is what makes erasure provable: a file delete
 * cannot reach an old object version, a replica or a backup, and destroying the
 * key reaches all of them at once.
 */
interface FileKeyProviderInterface
{
    /**
     * The key new files of this owner are written with, created on first use.
     *
     * @return array{0: int, 1: string} key id, 32-byte key
     */
    public function currentKey(string $owner): array;

    /** @throws FileCryptoException when the owner has no such key, or it cannot be unsealed */
    public function keyById(string $owner, int $keyId): string;

    /** Crypto-shredding: every file of this owner becomes unreadable everywhere. */
    public function destroy(string $owner): void;
}
