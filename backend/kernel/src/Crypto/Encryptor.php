<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Crypto;

/**
 * AES-256-GCM, with the tenant's derived key.
 *
 * GCM rather than CBC because it authenticates: ciphertext that has been
 * tampered with fails to decrypt instead of silently producing different
 * plaintext.
 *
 * Payload format `v1:iv:ciphertext:tag`, base64 per part. The version prefix is
 * what makes a future algorithm change survivable - old rows stay readable while
 * new ones are written differently, so rotation is a background job rather than
 * a migration window.
 */
final readonly class Encryptor
{
    private const string CIPHER = 'aes-256-gcm';
    private const string VERSION = 'v1';
    private const int IV_BYTES = 12;
    private const int TAG_BYTES = 16;
    private const string LOOKUP_INFO = 'open-enu:lookup:v1';

    public function __construct(private KeyProviderInterface $keys)
    {
    }

    public function encrypt(string $plaintext, ?string $tenantId): string
    {
        $iv = random_bytes(self::IV_BYTES);
        $tag = '';

        $ciphertext = openssl_encrypt(
            $plaintext,
            self::CIPHER,
            $this->keys->keyFor($tenantId),
            \OPENSSL_RAW_DATA,
            $iv,
            $tag,
            '',
            self::TAG_BYTES,
        );

        if ($ciphertext === false) {
            throw new \RuntimeException('Encryption failed: ' . openssl_error_string());
        }

        return implode(':', [
            self::VERSION,
            base64_encode($iv),
            base64_encode($ciphertext),
            base64_encode($tag),
        ]);
    }

    public function decrypt(string $payload, ?string $tenantId): string
    {
        $parts = explode(':', $payload, 4);
        if (\count($parts) !== 4 || $parts[0] !== self::VERSION) {
            throw new \RuntimeException(
                'Not a recognised encrypted payload. A plaintext value in an #[Encrypted] '
                . 'column usually means the column was added before the attribute - backfill it.',
            );
        }

        [, $iv, $ciphertext, $tag] = $parts;
        $iv = base64_decode($iv, true) ?: '';
        $tag = base64_decode($tag, true) ?: '';

        // OpenSSL verifies as many bytes of tag as it is handed and no more: a
        // one-byte tag is accepted for one forgery in 256, and GCM is a stream
        // cipher underneath, so whoever knows a plaintext can rewrite it. The
        // length is therefore part of the check, not a formality - a payload
        // that travels through a client is otherwise forgeable in minutes.
        $plaintext = \strlen($iv) === self::IV_BYTES && \strlen($tag) === self::TAG_BYTES
            ? openssl_decrypt(
                base64_decode($ciphertext, true) ?: '',
                self::CIPHER,
                $this->keys->keyFor($tenantId),
                \OPENSSL_RAW_DATA,
                $iv,
                $tag,
            )
            : false;

        if ($plaintext === false) {
            // Wrong key, wrong tenant, or tampering - GCM cannot tell you which,
            // which is the point.
            throw new \RuntimeException(
                'Decryption failed. Either the master key changed, or this row belongs to a '
                . 'different tenant than the current scope.',
            );
        }

        return $plaintext;
    }

    /**
     * Deterministic keyed hash for equality lookups on an encrypted column.
     *
     * Encrypted values differ every time they are written (random IV), so they
     * cannot be searched. A sibling `*_hash` column holds this instead, which is
     * how login finds a user by an encrypted email address.
     *
     * Keyed, because what gets hashed is rarely a secret with any entropy: a
     * national id is ten digits, an address is guessable. A plain SHA-256 of one
     * is reversed by trying them all, so a stolen table or backup would give
     * back every value the encrypted column beside it was protecting. With a
     * key derived from the master secret the hash says nothing to anyone who
     * holds the rows and not the key.
     *
     * Equality only: "these two rows hold the same value", which is exactly
     * what an index needs. Rows hashed before this was keyed are rehashed by
     * `LookupRehash`, from a migration.
     */
    public function hashForLookup(string $value): string
    {
        return hash_hmac('sha256', mb_strtolower(trim($value)), hash_hkdf('sha256', $this->keys->keyFor(null), 32, self::LOOKUP_INFO));
    }
}
