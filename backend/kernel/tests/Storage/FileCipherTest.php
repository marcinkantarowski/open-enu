<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Storage;

use OpenEnu\Kernel\Storage\Crypto\FileCipher;
use OpenEnu\Kernel\Storage\Crypto\FileCryptoException;
use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The file format. Sizes around the 64 KiB chunk boundary are where a
 * chunked format goes wrong, so they are tested by name.
 */
#[CoversClass(FileCipher::class)]
final class FileCipherTest extends TestCase
{
    /** @return iterable<string, array{int}> */
    public static function sizes(): iterable
    {
        yield 'empty' => [0];
        yield 'one byte' => [1];
        yield 'one chunk less one' => [65535];
        yield 'exactly one chunk' => [65536];
        yield 'one chunk and a byte' => [65537];
        yield 'three chunks and some' => [3 * 65536 + 1234];
    }

    #[DataProvider('sizes')]
    public function testItRoundTripsAndKnowsThePlaintextSize(int $size): void
    {
        $plain = random_bytes(max(1, $size));
        $plain = substr($plain, 0, $size);
        $key = sodium_crypto_secretstream_xchacha20poly1305_keygen();

        $cipher = $this->encrypt($plain, 7, $key);

        self::assertTrue(FileCipher::isEncrypted($cipher));
        self::assertSame($size, FileCipher::plaintextSize(\strlen($cipher)), 'size() must not need a download.');
        self::assertSame($plain, $this->decrypt($cipher, static fn (int $id): string => $id === 7 ? $key : throw new \LogicException("asked for key $id")));
    }

    public function testTheStoredBytesAreNotThePlaintext(): void
    {
        $key = sodium_crypto_secretstream_xchacha20poly1305_keygen();
        $cipher = $this->encrypt('%PDF-1.7 umowa ucznia', 1, $key);

        self::assertStringNotContainsString('umowa', $cipher);
        self::assertStringStartsWith('OEF', $cipher);
    }

    public function testAWrongKeyFailsInsteadOfReturningGarbage(): void
    {
        $cipher = $this->encrypt('secret', 1, sodium_crypto_secretstream_xchacha20poly1305_keygen());

        $this->expectException(FileCryptoException::class);
        $this->decrypt($cipher, static fn (): string => sodium_crypto_secretstream_xchacha20poly1305_keygen());
    }

    public function testATamperedByteFails(): void
    {
        $key = sodium_crypto_secretstream_xchacha20poly1305_keygen();
        $cipher = $this->encrypt(str_repeat('a', 1000), 1, $key);
        $cipher[100] = $cipher[100] === 'x' ? 'y' : 'x';

        $this->expectException(FileCryptoException::class);
        $this->decrypt($cipher, static fn (): string => $key);
    }

    public function testAFileCutAtAChunkBoundaryFailsRatherThanDecryptingShort(): void
    {
        $key = sodium_crypto_secretstream_xchacha20poly1305_keygen();
        $cipher = $this->encrypt(random_bytes(2 * 65536 + 10), 1, $key);
        $cut = substr($cipher, 0, FileCipher::HEADER_BYTES + 65536 + \SODIUM_CRYPTO_SECRETSTREAM_XCHACHA20POLY1305_ABYTES);

        $this->expectException(FileCryptoException::class);
        $this->expectExceptionMessage('truncated');
        $this->decrypt($cut, static fn (): string => $key);
    }

    public function testAPlaintextFileIsReportedAsSuch(): void
    {
        $this->expectException(FileCryptoException::class);
        $this->expectExceptionMessage('app:storage:encrypt');
        $this->decrypt('%PDF-1.7 a file stored before encryption', static fn (): string => 'unused');
    }

    private function encrypt(string $plain, int $keyId, string $key): string
    {
        $in = fopen('php://memory', 'w+b') ?: self::fail();
        fwrite($in, $plain);
        rewind($in);
        $out = fopen('php://memory', 'w+b') ?: self::fail();
        (new FileCipher())->encrypt($in, $out, $keyId, $key);
        rewind($out);

        return (string) stream_get_contents($out);
    }

    /** @param callable(int): string $keyFor */
    private function decrypt(string $cipher, callable $keyFor): string
    {
        $in = fopen('php://memory', 'w+b') ?: self::fail();
        fwrite($in, $cipher);
        rewind($in);
        $plain = '';
        (new FileCipher())->decrypt($in, $keyFor, static function (string $c) use (&$plain): void {
            $plain .= $c;
        });

        return $plain;
    }
}
