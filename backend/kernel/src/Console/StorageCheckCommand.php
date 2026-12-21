<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Console;

use OpenEnu\Kernel\Storage\Crypto\DatabaseFileKeyProvider;
use OpenEnu\Kernel\Storage\StorageInterface;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Output\OutputInterface;

/**
 * Proves the configured storage works end to end: one small file written,
 * listed, read back, decrypted and deleted. Run it after setting STORAGE_DSN
 * and the S3 keys - a wrong key or region shows up here rather than on the
 * first upload a user makes.
 */
#[AsCommand(name: 'app:storage:check', description: 'Write, read back and delete one encrypted file on the configured storage')]
final class StorageCheckCommand extends Command
{
    public function __construct(
        private readonly StorageInterface $storage,
        private readonly DatabaseFileKeyProvider $keys,
        private readonly string $dsn,
    ) {
        parent::__construct();
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $output->writeln(sprintf('  storage     %s', $this->dsn === '' ? 'local://var/storage' : $this->dsn));
        $output->writeln(sprintf('  master key  %s (fingerprint, not a secret)', $this->keys->fingerprint()));

        $probe = 'storage-check ' . bin2hex(random_bytes(8));
        $key = $this->storage->write('storage-check', 'probe.txt', $probe, 'text/plain');
        try {
            $ok = $this->storage->exists($key)
                && $this->storage->read($key) === $probe
                && $this->storage->size($key) === \strlen($probe);
        } finally {
            $this->storage->delete($key);
        }

        if (!$ok) {
            $output->writeln('  <error>written, but what came back is not what went in</error>');

            return Command::FAILURE;
        }
        $output->writeln('  <info>✓ written encrypted, read back, decrypted and deleted</info>');

        return Command::SUCCESS;
    }
}
