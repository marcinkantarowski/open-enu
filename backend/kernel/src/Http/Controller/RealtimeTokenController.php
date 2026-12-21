<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Http\Controller;

use OpenEnu\Kernel\Doctrine\ScopeContext;
use Symfony\Component\HttpFoundation\Cookie;
use Symfony\Component\HttpFoundation\JsonResponse;
use Symfony\Component\HttpKernel\Exception\AccessDeniedHttpException;
use Symfony\Component\Mercure\Jwt\Grant;
use Symfony\Component\Mercure\Jwt\LcobucciFactory;
use Symfony\Component\Mercure\ProtocolVersion;
use Symfony\Component\Routing\Attribute\Route;

/**
 * Issues the subscriber token the browser needs to open an SSE connection.
 *
 * `EventSource` cannot set headers, so the credential has to be a cookie - which
 * is why this endpoint exists rather than the frontend reusing its access token.
 *
 * The token's `subscribe` claim is restricted to the caller's own tenant topic.
 * A `["*"]` claim, which is the obvious thing to write, would let any
 * authenticated user receive every tenant's updates - a cross-tenant leak that
 * no query filter can see, because no query runs.
  *
 * Mercure protocol 1.0 (hub 1.1): an access token (`at+jwt`) whose grants sit in
 * `authorization_details`, issued by the API (`iss`) for this hub (`aud`), in
 * the `__Secure-mercure_access_token` cookie. The hub refuses a token from any
 * other issuer or for any other hub, even one signed with the right key.
 *
 * Until the hub's 0.x compatibility is switched off, the old
 * `mercureAuthorization` cookie (0.x token) is issued alongside, so a tab opened
 * before a release keeps its stream until it reloads. See
 * .ai/platform/specs/2026-12-21-mercure-protocol-1.md.
 */
final readonly class RealtimeTokenController
{
    public const COOKIE = '__Secure-mercure_access_token';
    public const LEGACY_COOKIE = 'mercureAuthorization';
    /** The kernel's name, not the project's: `make init` never renames the kernel. */
    public const CLIENT_ID = 'open-enu-app';

    public function __construct(
        private ScopeContext $scope,
        private string $mercureSecret,
        private bool $secureCookies,
        private string $apiUrl,
        private string $hubUrl,
    ) {
    }

    #[Route('/api/realtime/token', name: 'kernel_realtime_token', methods: ['POST'])]
    public function issue(): JsonResponse
    {
        $tenantId = $this->scope->tenantId()
            ?? throw new AccessDeniedHttpException('Realtime updates require a tenant scope.');

        // An empty signing secret produces tokens the hub accepts from anyone,
        // which is indistinguishable from working until someone tries it. Fail
        // at the first request instead.
        if ($this->mercureSecret === '') {
            throw new \RuntimeException('MERCURE_JWT_SECRET is empty; realtime tokens would be unsigned.');
        }

        $topic = sprintf('/tenants/%s/events', $tenantId);
        $expires = new \DateTimeImmutable('+1 hour');

        // This tenant's topics and nothing else. `:id` matches exactly one path
        // segment, so the pattern cannot reach beneath another tenant's path.
        $token = (new LcobucciFactory($this->mercureSecret, 'hmac.sha256', null, '', ProtocolVersion::V1))->create(
            [new Grant([Grant::ACTION_SUBSCRIBE], [
                'exact' => [$topic],
                'urlpattern' => [sprintf('/tenants/%s/progress/:id', $tenantId)],
            ])],
            [
                'iss' => $this->apiUrl,
                'aud' => $this->hubUrl,
                // The grant is the tenant's. No user identifier - it could be an
                // e-mail address - travels to the hub.
                'sub' => 'tenant:' . $tenantId,
                'client_id' => self::CLIENT_ID,
                'exp' => $expires,
            ],
        );

        // The same topics for a 0.x subscriber (`topic=`, URI template).
        $legacyToken = (new LcobucciFactory($this->mercureSecret, 'hmac.sha256', null, '', ProtocolVersion::Legacy))->create(
            [new Grant([Grant::ACTION_SUBSCRIBE], [$topic, sprintf('/tenants/%s/progress/{id}', $tenantId)])],
            ['exp' => $expires],
        );

        $response = new JsonResponse(['topic' => $topic]);
        $response->headers->setCookie($this->cookie(self::COOKIE, $token, $expires));
        $response->headers->setCookie($this->cookie(self::LEGACY_COOKIE, $legacyToken, $expires));

        return $response;
    }

    private function cookie(string $name, string $token, \DateTimeImmutable $expires): Cookie
    {
        return Cookie::create($name)
            ->withValue($token)
            ->withExpires($expires)
            // Scoped to the hub's path so it is not sent to the API on
            // every request.
            ->withPath('/.well-known/mercure')
            // Host-only, deliberately: no Domain attribute. The hub is served
            // from api.${DOMAIN}/.well-known/mercure, the host that sets this.
            // `Domain=.example.com` would also be sent to every host under
            // it - staging at *.stg.example.com included - handing a
            // production subscriber token to a different stack.
            ->withDomain(null)
            ->withSecure($this->secureCookies)
            ->withHttpOnly(true)
            ->withSameSite(Cookie::SAMESITE_STRICT);
    }
}
