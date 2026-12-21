<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Doctrine;

use OpenEnu\Kernel\Contract\UnitScopedInterface;

/** A row in one unit, or the whole tenant's (null) - for the scope filter and the write guard. */
final class UnitScopedFixture implements UnitScopedInterface
{
    public function __construct(private ?string $unit = 'u1')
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
}
