<?php

declare(strict_types=1);

namespace App\Tests\Functional;

use App\Tests\Support\ApiTestCase;
use OpenEnu\Kernel\Http\Controller\RealtimeTokenController;

/**
 * The endpoints the KERNEL owns, which belong to no module.
 *
 * App-level for that reason: putting them inside whichever module happened to
 * need them first would make them look like that module's, and the next person
 * would move them when the module moved.
 */
final class PlatformEndpointsTest extends ApiTestCase
{
    protected function fixtures(): array
    {
        return [];
    }

    public function testTheShallowHealthCheckAnswersWithoutTouchingTheDatabase(): void
    {
        $this->get('/health');

        self::assertResponseIsSuccessful();
        $body = $this->json();
        // Content, not just a status code: a crashed process usually still
        // returns *something*, and a 200 has hidden a fatal error here before.
        // See [[status-codes-alone-are-not-a-health-check]].
        self::assertSame('ok', $body['status']);
        self::assertNotEmpty($body['kernel'], 'The version is what makes a health page tell you WHICH build answered.');
    }

    public function testTheDeepCheckProvesEveryDependencyAndSaysWhichItProved(): void
    {
        $this->get('/health/deep');

        self::assertResponseIsSuccessful();
        $body = $this->json();
        self::assertSame('ok', $body['status']);
        self::assertSame([], $body['failed']);
        // What the deploy gate trusts: each dependency by name, each verified.
        // An empty list once answered "ok" here having checked nothing at all.
        foreach (['database', 'redis', 'mercure', 'jwt'] as $name) {
            self::assertTrue($body['checks'][$name]['ok'] ?? false, $name . ' is checked, and usable');
        }
        // Public endpoint: a verdict and a time, never the reason.
        self::assertSame(['ok', 'ms'], array_keys($body['checks']['database']));
    }

    public function testHealthIsReachableWithoutCredentials(): void
    {
        // Deliberately unauthenticated: Traefik and the container healthcheck
        // poll it, and neither can hold a credential.
        $this->get('/health');
        self::assertResponseIsSuccessful();
    }

    public function testARealtimeTokenSubscribesToTheCallersTenantAndNothingElse(): void
    {
        $tenantId = $this->givenATenant();
        $this->givenIAmSignedIn();

        $this->post('/api/realtime/token');

        self::assertResponseIsSuccessful();
        self::assertSame('/tenants/' . $tenantId . '/events', $this->json()['topic']);

        $cookie = $this->cookie('__Secure-mercure_access_token');
        self::assertNotNull($cookie, 'EventSource cannot set headers, so the credential has to be a cookie.');

        // The grant itself, not just the advertised topic. A `*` grant is the
        // obvious thing to write and would hand every authenticated user every
        // tenant's updates - a leak no query filter can see, because no query runs.
        // Mercure protocol 1.0: an access token whose grants are in
        // `authorization_details`; `:id` matches exactly one path segment.
        [$header, $claims] = $this->token($cookie->getValue());
        self::assertSame('at+jwt', $header['typ']);
        self::assertSame([[
            'type' => 'https://mercure.rocks/authorization-detail',
            'actions' => ['subscribe'],
            'topics' => [
                ['match' => '/tenants/' . $tenantId . '/events'],
                ['match' => '/tenants/' . $tenantId . '/progress/:id', 'match_type' => 'urlpattern'],
            ],
        ]], $claims['authorization_details']);
        self::assertArrayNotHasKey('mercure', $claims);

        // Issued by this API for this hub: the hub trusts nothing else
        // (MERCURE_TRUSTED_ISSUERS, resource_identifier).
        self::assertSame($_SERVER['DEFAULT_URI'] ?? $_ENV['DEFAULT_URI'], $claims['iss']);
        self::assertSame($_SERVER['MERCURE_PUBLIC_URL'] ?? $_ENV['MERCURE_PUBLIC_URL'], $claims['aud']);
        // The tenant, not the user: an e-mail address must not travel to the hub.
        self::assertSame('tenant:' . $tenantId, $claims['sub']);
        self::assertSame(RealtimeTokenController::CLIENT_ID, $claims['client_id']);
        self::assertGreaterThan(time(), $claims['exp']);

        $this->assertHubCookie($cookie);

        // Until the hub's 0.x compatibility is switched off: the same topics for
        // a tab opened before the release, which still subscribes with `topic=`.
        $legacy = $this->cookie('mercureAuthorization');
        self::assertNotNull($legacy);
        [, $legacyClaims] = $this->token($legacy->getValue());
        self::assertSame([
            '/tenants/' . $tenantId . '/events',
            '/tenants/' . $tenantId . '/progress/{id}',
        ], $legacyClaims['mercure']['subscribe']);
        self::assertArrayNotHasKey('publish', $legacyClaims['mercure']);
        $this->assertHubCookie($legacy);
    }

    private function assertHubCookie(\Symfony\Component\HttpFoundation\Cookie $cookie): void
    {
        // Scoped to the hub's path, so it is not attached to every API request.
        self::assertSame('/.well-known/mercure', $cookie->getPath());

        // Host-only. A Domain attribute sends the token to every host beneath
        // it - with staging at stg.example.com, production's subscriber token
        // would reach the staging stack.
        self::assertNull($cookie->getDomain(), 'the realtime cookie must not cross hosts');
        self::assertTrue($cookie->isHttpOnly());
        self::assertTrue($cookie->isSecure(), 'a __Secure- cookie is dropped by browsers unless Secure');
        self::assertSame('strict', $cookie->getSameSite());
    }

    public function testARealtimeTokenIsRefusedWithoutASession(): void
    {
        $this->post('/api/realtime/token');

        // No tenant, no topic. Issuing one anyway is how a subscriber ends up
        // listening to a channel nobody checked they belong to.
        self::assertResponseStatusCodeSame(401);
    }

    private function cookie(string $name): ?\Symfony\Component\HttpFoundation\Cookie
    {
        foreach ($this->client->getResponse()->headers->getCookies() as $cookie) {
            if ($cookie->getName() === $name) {
                return $cookie;
            }
        }

        return null;
    }

    /** @return array{0: array<string, mixed>, 1: array<string, mixed>} header and claims */
    private function token(?string $jwt): array
    {
        self::assertIsString($jwt);
        $parts = explode('.', $jwt);
        self::assertCount(3, $parts, 'A Mercure token is a signed JWT.');

        $decode = static function (string $part): array {
            $json = base64_decode(strtr($part, '-_', '+/'), true);
            self::assertIsString($json);

            /** @var array<string, mixed> $decoded */
            $decoded = json_decode($json, true, 512, \JSON_THROW_ON_ERROR);

            return $decoded;
        };

        return [$decode($parts[0]), $decode($parts[1])];
    }
}
