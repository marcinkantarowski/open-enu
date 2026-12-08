<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Doctrine;

use OpenEnu\Kernel\Contract\UnitCandidatesInterface;

/** A row that may have no unit yet and names the units it can land in. */
final class UnitCandidatesFixture implements UnitCandidatesInterface
{
    /** @param list<string> $candidates */
    public function __construct(private ?string $unit = null, private array $candidates = [])
    {
    }

    public function tenantId(): string
    {
        return 't1';
    }

    public function unitId(): ?string
    {
        return $this->unit;
    }

    public function unitCandidates(): array
    {
        return $this->candidates;
    }
}
