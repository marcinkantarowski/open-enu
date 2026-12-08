<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Doctrine;

use Doctrine\ORM\EntityManagerInterface;
use Doctrine\ORM\Event\PrePersistEventArgs;
use OpenEnu\Kernel\Doctrine\UnitWriteGuard;
use OpenEnu\Kernel\Tests\Support\BuildsScopeContext;
use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\TestCase;
use Symfony\Component\HttpKernel\Exception\AccessDeniedHttpException;

/**
 * The write side of the unit filter (ADR-0025): a caller narrowed to units
 * writes only into them - and a row with no unit yet only when it may land in
 * one of them (UnitCandidatesInterface).
 */
#[CoversClass(UnitWriteGuard::class)]
final class UnitWriteGuardTest extends TestCase
{
    use BuildsScopeContext;

    private function persist(object $entity, string ...$units): void
    {
        $scope = $this->scopeContext();
        $scope->enterUnits('t1', array_values($units));
        (new UnitWriteGuard($scope))->prePersist(new PrePersistEventArgs($entity, $this->createMock(EntityManagerInterface::class)));
    }

    public function testARowInAUnitOfTheCallersIsWritten(): void
    {
        $this->persist(new UnitScopedFixture('u1'), 'u1');
        $this->persist(new UnitCandidatesFixture('u1', ['u2']), 'u1');
        $this->addToAssertionCount(2);
    }

    public function testARowWithNoUnitYetIsWrittenFromAUnitItMayLandIn(): void
    {
        $this->persist(new UnitCandidatesFixture(null, ['u1', 'u2']), 'u2');
        $this->addToAssertionCount(1);
    }

    /** @return iterable<string, array{object}> */
    public static function outside(): iterable
    {
        yield 'another unit' => [new UnitScopedFixture('u2')];
        yield 'the whole tenant\'s row' => [new UnitScopedFixture(null)];
        yield 'no unit, candidates elsewhere' => [new UnitCandidatesFixture(null, ['u2', 'u3'])];
        yield 'no unit, no candidates' => [new UnitCandidatesFixture(null, [])];
        // Candidates stop counting once the row has a unit.
        yield 'a unit elsewhere, a candidate here' => [new UnitCandidatesFixture('u2', ['u1'])];
    }

    #[\PHPUnit\Framework\Attributes\DataProvider('outside')]
    public function testARowOutsideTheCallersUnitsIsRefused(object $entity): void
    {
        $this->expectException(AccessDeniedHttpException::class);
        $this->persist($entity, 'u1');
    }
}
