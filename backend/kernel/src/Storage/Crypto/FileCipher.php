<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Storage\Crypto;

/**
 * Encrypts and decrypts stored files, chunk by chunk.
 *
 * Every object is encrypted with its owner's key before it leaves the process,
 * so a leaked bucket credential, a bucket dump, an old object version or a copy
 * in a backup is ciphertext and nothing else. Where the key comes from is the
 * FileKeyProviderInterface's business; this class only knows bytes.
 *
 * What it does NOT defend against: a compromised API container, which holds the
 * master key, or a bug that hands one tenant's file to another - the
 * application decrypts for whoever it believes is authorised.
 *
 * Object layout:
 *
 *     bytes 0-2     magic "OEF"
 *     byte  3       format version
 *     bytes 4-7     key id, uint32 big endian
 *     bytes 8-31    secretstream header (24 bytes)
 *     bytes 32-     ciphertext chunks, 64 KiB of plaintext each
 *
 * The key id travels with the object, so an owner can be re-keyed without
 * rewriting everything it owns first. The last chunk carries TAG_FINAL, so a
 * truncated object fails loudly instead of decrypting to a short file.
 */
final class FileCipher
{
    public const string MAGIC = 'OEF';
    public const int VERSION = 1;
    public const int HEADER_BYTES = 3 + 1 + 4 + \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_HEADERBYTES;

    /** Plaintext bytes per chunk; a ciphertext chunk is this plus ABYTES. */
    private const int CHUNK = 64 * 1024;

    /**
     * @param resource $source      read to the end, not rewound or closed
     * @param resource $destination written to, not rewound or closed
     */
    public function encrypt(mixed $source, mixed $destination, int $keyId, string $key): void
    {
        [$state, $header] = sodium_crypto_secretstream_xchacha20poly1305_init_push($key);
        self::write($destination, self::MAGIC . pack('C', self::VERSION) . pack('N', $keyId) . $header);

        $buffer = self::readExactly($source, self::CHUNK);
        while (true) {
            $next = self::readExactly($source, self::CHUNK);
            $final = $next === '';
            self::write($destination, sodium_crypto_secretstream_xchacha20poly1305_push(
                $state,
                $buffer,
                '',
                $final ? \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_TAG_FINAL : \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_TAG_MESSAGE,
            ));
            if ($final) {
                return;
            }
            $buffer = $next;
        }
    }

    /**
     * Decrypt $source, handing each plaintext chunk to $sink.
     *
     * Everything that can fail before the first byte - format, key, header - is
     * checked before $sink is called once, so a caller that buffers can still
     * choose a status code.
     *
     * @param resource                     $source
     * @param callable(int): string        $keyFor key id -> key
     * @param callable(string): void       $sink
     *
     * @throws FileCryptoException
     */
    public function decrypt(mixed $source, callable $keyFor, callable $sink): void
    {
        $head = self::readExactly($source, self::HEADER_BYTES);
        if (!self::isEncrypted($head)) {
            throw new FileCryptoException('Not an encrypted file (no OEF header). A file written before encryption was switched on: run app:storage:encrypt.');
        }
        if (\strlen($head) < self::HEADER_BYTES) {
            throw new FileCryptoException('Encrypted file is truncated inside its header.');
        }

        /** @var array{1: int} $id */
        $id = unpack('N', substr($head, 4, 4));
        $state = sodium_crypto_secretstream_xchacha20poly1305_init_pull(substr($head, 8), $keyFor($id[1]));

        $chunkBytes = self::CHUNK + \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_ABYTES;
        $final = false;
        while (($chunk = self::readExactly($source, $chunkBytes)) !== '') {
            if ($final) {
                throw new FileCryptoException('Encrypted file has data after its final chunk.');
            }
            $result = sodium_crypto_secretstream_xchacha20poly1305_pull($state, $chunk);
            if ($result === false) {
                throw new FileCryptoException('Encrypted file failed authentication: corrupt, cut short, or tampered with.');
            }
            [$plain, $tag] = $result;
            $final = $tag === \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_TAG_FINAL;
            $sink($plain);
        }
        if (!$final) {
            throw new FileCryptoException('Encrypted file is truncated: the final chunk never came.');
        }
    }

    /** Whether the first bytes of an object are this format's. */
    public static function isEncrypted(string $head): bool
    {
        return str_starts_with($head, self::MAGIC . pack('C', self::VERSION));
    }

    /**
     * The plaintext length from the stored length: a fixed header plus one tag
     * per chunk, all chunks but the last full. Arithmetic, not a download.
     */
    public static function plaintextSize(int $cipherSize): int
    {
        $tag = \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_ABYTES;
        $body = $cipherSize - self::HEADER_BYTES;
        $chunk = self::CHUNK + $tag;
        $full = intdiv($body, $chunk);
        $rest = $body % $chunk;

        if ($body < $tag || ($rest !== 0 && $rest < $tag)) {
            throw new FileCryptoException(sprintf('A stored length of %d bytes cannot be an encrypted file.', $cipherSize));
        }

        return $full * self::CHUNK + ($rest === 0 ? 0 : $rest - $tag);
    }

    /** @param resource $stream */
    private static function readExactly(mixed $stream, int $length): string
    {
        $data = '';
        while (\strlen($data) < $length && !feof($stream)) {
            $part = fread($stream, max(1, $length - \strlen($data)));
            if ($part === false) {
                throw new FileCryptoException('Reading the file failed mid-stream.');
            }
            if ($part === '') {
                // A non-blocking or network stream can return nothing without
                // being at EOF yet; feof() decides on the next turn.
                continue;
            }
            $data .= $part;
        }

        return $data;
    }

    /** @param resource $stream */
    private static function write(mixed $stream, string $data): void
    {
        for ($written = 0; $written < \strlen($data); $written += $n) {
            $n = fwrite($stream, substr($data, $written));
            if ($n === false || $n === 0) {
                throw new FileCryptoException('Writing the encrypted file failed.');
            }
        }
    }
}
