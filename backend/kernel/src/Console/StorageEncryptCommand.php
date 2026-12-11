<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Console;

use League\Flysystem\Filesystem;
use League\Flysystem\FilesystemOperator;
use League\Flysystem\Local\LocalFilesystemAdapter;
use League\Flysystem\StorageAttributes;
use OpenEnu\Kernel\Storage\Crypto\FileCipher;
use OpenEnu\Kernel\Storage\Crypto\FileKeyProviderInterface;
use OpenEnu\Kernel\Storage\FlysystemStorage;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;

/**
 * Brings the files on the local volume to the configured storage, encrypted.
 *
 * Each file under `tenants/` on the volume is encrypted with its tenant's key
 * if it is still plaintext, and written to the configured storage under the
 * same key - in place when that is the volume itself, uploaded when it is a
 * bucket. A file already there is left alone, so the command is safe to re-run
 * and costs nothing when there is nothing to do. The volume is never emptied by
 * it: once `app:storage:check` and the application read from the bucket, the
 * volume can go.
 *
 * Files are not database rows, so this is a deploy step and not a migration.
 */
#[AsCommand(name: 'app:storage:encrypt', description: 'Encrypt the files on the local volume and move them to the configured storage')]
final class StorageEncryptCommand extends Command
{
    public function __construct(
        private readonly FilesystemOperator $target,
        private readonly FileCipher $cipher,
        private readonly FileKeyProviderInterface $keys,
        private readonly string $localRoot,
        private readonly string $dsn,
    ) {
        parent::__construct();
    }

    protected function configure(): void
    {
        $this->addOption('dry-run', null, InputOption::VALUE_NONE, 'Count, write nothing');
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $dry = (bool) $input->getOption('dry-run');
        $inPlace = $this->dsn === '' || str_starts_with($this->dsn, 'local://');
        if (!is_dir($this->localRoot . '/tenants')) {
            $output->writeln('  nothing on the local volume');

            return Command::SUCCESS;
        }
        $source = new Filesystem(new LocalFilesystemAdapter($this->localRoot));

        $counts = ['encrypted' => 0, 'copied' => 0, 'already there' => 0];
        /** @var StorageAttributes $item */
        foreach ($source->listContents('tenants', true) as $item) {
            if (!$item->isFile()) {
                continue;
            }
            $path = $item->path();
            $in = $source->readStream($path);
            $plaintext = !FileCipher::isEncrypted((string) fread($in, 4));
            rewind($in);

            if ($inPlace ? !$plaintext : $this->target->fileExists($path)) {
                ++$counts['already there'];
                fclose($in);
                continue;
            }
            ++$counts[$plaintext ? 'encrypted' : 'copied'];
            if ($dry) {
                fclose($in);
                continue;
            }

            $out = fopen('php://temp', 'w+b') ?: throw new \RuntimeException('Cannot open a temp stream.');
            if ($plaintext) {
                [$keyId, $key] = $this->keys->currentKey(FlysystemStorage::owner($path));
                $this->cipher->encrypt($in, $out, $keyId, $key);
            } else {
                stream_copy_to_stream($in, $out);
            }
            fclose($in);
            rewind($out);
            $this->target->writeStream($path, $out, ['ContentType' => 'application/octet-stream']);
            fclose($out);
        }

        foreach ($counts as $what => $n) {
            $output->writeln(sprintf('  %-14s %d%s', $what, $n, $dry && $what !== 'already there' ? ' (dry run)' : ''));
        }
        if (!$inPlace && !$dry) {
            $output->writeln(sprintf('  the volume still holds its copies: %s', $this->localRoot));
        }

        return Command::SUCCESS;
    }
}
