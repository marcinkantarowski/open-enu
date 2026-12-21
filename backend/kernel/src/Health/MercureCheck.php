<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Health;

use Symfony\Contracts\HttpClient\HttpClientInterface;

/**
 * The realtime hub answers on the internal address the API publishes to - not
 * the public one, which a browser uses.
 *
 * Asked for nothing and with no credential, the hub itself refuses: 400 (no
 * `match`/`topic`) or 401 (no token, anonymous off). Either proves the Mercure
 * handler serves its path. A 404 is the web server without the hub behind that
 * path; 5xx or silence, a hub that is down. Hub 1.x dropped the `/healthz`
 * route 0.x had, and its readiness probe is on the admin port, which is
 * reachable only from inside its own container.
 */
final readonly class MercureCheck implements HealthCheckInterface
{
    public function __construct(private HttpClientInterface $http, private string $mercureUrl)
    {
    }

    public function name(): string
    {
        return 'mercure';
    }

    public function check(): void
    {
        $parts = parse_url($this->mercureUrl);
        if (!\is_array($parts) || !isset($parts['scheme'], $parts['host'])) {
            throw new \RuntimeException('MERCURE_URL is not a URL.');
        }

        $status = $this->http->request('GET', $this->mercureUrl, ['timeout' => 2, 'max_duration' => 3])->getStatusCode();
        if (!\in_array($status, [400, 401], true)) {
            throw new \RuntimeException(sprintf('the hub answered %d to an empty subscription (expected 400 or 401).', $status));
        }
    }
}
