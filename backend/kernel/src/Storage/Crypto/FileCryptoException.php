<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Storage\Crypto;

/**
 * A stored file that cannot be opened: not encrypted, cut short, tampered with,
 * or sealed with a key this environment does not hold. The message says which.
 */
final class FileCryptoException extends \RuntimeException
{
}
