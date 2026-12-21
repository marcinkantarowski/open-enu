<?php

declare(strict_types=1);

namespace App\Module\Tenant\Security;

use App\Module\Tenant\Contract\TenantReaderInterface;
use OpenEnu\Kernel\Doctrine\ScopeContext;
use OpenEnu\Kernel\Security\Impersonation;
use Symfony\Component\EventDispatcher\Attribute\AsEventListener;
use Symfony\Component\HttpKernel\Event\RequestEvent;
use Symfony\Component\HttpKernel\Exception\AccessDeniedHttpException;
use Symfony\Component\HttpKernel\KernelEvents;

/**
 * A suspended organisation is closed to its own people and its own keys.
 *
 * Suspending one set a status that no request ever read: members kept signing
 * in and API keys kept working. This reads it, once the request knows whose it
 * is - priority 5, after the firewall (8) has let a key enter its tenant and
 * Identity's ScopeListener (6) a session.
 *
 * An operator looking as a member still gets in - support has to see what it
 * suspended - and the operator realm never has a tenant in scope here at all.
 * The open web (`/api/public/`) is not a tenant's session either; what a
 * suspended organisation's public pages answer is theirs to decide.
 */
final readonly class SuspendedTenantGate
{
    public function __construct(private ScopeContext $scope, private TenantReaderInterface $tenants)
    {
    }

    #[AsEventListener(event: KernelEvents::REQUEST, priority: 5)]
    public function __invoke(RequestEvent $event): void
    {
        $tenantId = $event->isMainRequest() ? $this->scope->tenantId() : null;
        if ($tenantId === null || Impersonation::fromRequest($event->getRequest()) !== null) {
            return;
        }
        if (($this->tenants->describe($tenantId)['status'] ?? null) === 'suspended') {
            throw new AccessDeniedHttpException('This organisation is suspended.');
        }
    }
}
