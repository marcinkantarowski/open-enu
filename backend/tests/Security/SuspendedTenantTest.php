<?php

declare(strict_types=1);

namespace App\Tests\Security;

use App\Module\ApiKey\Entity\ApiKey;
use App\Module\Tenant\Contract\TenantProvisionerInterface;
use App\Tests\Support\ApiTestCase;

/**
 * Suspending an organisation closes it: the
 * operator's switch set a status that no request ever read, so members kept
 * signing in and keys kept working. A session and a key, before and after.
 */
final class SuspendedTenantTest extends ApiTestCase
{
    protected function fixtures(): array
    {
        return [ApiKey::class];
    }

    public function testASuspendedOrganisationIsClosedToItsPeopleAndItsKeysAndOpensAgain(): void
    {
        $tenant = $this->givenATenant();
        $this->givenIAmSignedIn();
        $this->get('/api/profile');
        self::assertResponseIsSuccessful();
        $session = $this->client->getServerParameter('HTTP_AUTHORIZATION');
        $key = 'Bearer ' . $this->givenAnApiKey(['unit.view']);

        $provisioner = self::getContainer()->get(TenantProvisionerInterface::class);
        \assert($provisioner instanceof TenantProvisionerInterface);
        $provisioner->suspend($tenant);

        $this->get('/api/profile');
        self::assertResponseStatusCodeSame(403);
        self::assertStringContainsString('suspended', (string) $this->client->getResponse()->getContent());
        $this->client->setServerParameter('HTTP_AUTHORIZATION', $key);
        $this->get('/api/units');
        self::assertResponseStatusCodeSame(403, 'a key of a suspended organisation opens nothing');

        $provisioner->activate($tenant);
        $this->get('/api/units');
        self::assertResponseIsSuccessful();
        $this->client->setServerParameter('HTTP_AUTHORIZATION', $session);
        $this->get('/api/profile');
        self::assertResponseIsSuccessful();
    }
}
