<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Contract;

/**
 * A unit-scoped row that may have no unit YET, and names the units it can
 * land in - an application not routed to a branch, a case before it is
 * assigned (ADR-0025).
 *
 * The scope filter shows such a row to a caller narrowed to some units when
 * either its unit is one of theirs, or it has no unit and one of its
 * candidates is: `unit_id IN (...) OR (unit_id IS NULL AND unit_candidates ∩ (...))`.
 * UnitWriteGuard lets the same caller write it. Once the row has a unit the
 * candidates no longer matter.
 *
 * The entity must carry a `unit_candidates` jsonb column holding a list of
 * unit ids (empty when there are none - the row is then the whole tenant's,
 * as for UnitScopedInterface), kept by the module that owns it.
 */
interface UnitCandidatesInterface extends UnitScopedInterface
{
    /** @return list<string> */
    public function unitCandidates(): array;
}
