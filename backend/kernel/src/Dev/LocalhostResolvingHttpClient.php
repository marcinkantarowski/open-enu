<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Dev;

use Symfony\Component\HttpClient\DecoratorTrait;
use Symfony\Contracts\HttpClient\HttpClientInterface;
use Symfony\Contracts\HttpClient\ResponseInterface;
use Symfony\Contracts\Service\ResetInterface;

/**
 * Lets the API call the stack's own *.localhost names in development.
 *
 * The dev domain is <slug>.localhost (RFC 6761). curl - and so PHP's curl and
 * this HttpClient - sends every *.localhost name to its own loopback without
 * asking DNS. Inside a container that is the container itself, so
 * https://api.<domain> (app:mcp:serve) or https://webhook-echo.<domain> (a
 * webhook endpoint) reaches nothing: the edge answers those names through
 * Docker network aliases (scripts/dev/edge.sh), and only a resolver that asks
 * Docker's DNS sees them. getaddrinfo does ask, so the address is looked up
 * that way and handed to curl with `resolve` - the request keeps its host
 * name, its TLS name and its certificate check.
 *
 * Registered in dev and test only (OpenEnuKernelExtension). A name that does
 * not resolve - no edge, a stopped container - is left to curl, which fails as
 * it would have.
 */
final class LocalhostResolvingHttpClient implements HttpClientInterface, ResetInterface
{
    use DecoratorTrait;

    /** @var \Closure(string): ?string */
    private \Closure $lookup;

    /**
     * @param (\Closure(string): ?string)|null $lookup host name to IP address, null when it does not resolve
     */
    public function __construct(HttpClientInterface $client, ?\Closure $lookup = null)
    {
        $this->client = $client;
        $this->lookup = $lookup ?? static function (string $host): ?string {
            $ip = gethostbyname($host);

            return $ip === $host ? null : $ip;
        };
    }

    /**
     * @param array<string, mixed> $options
     */
    public function request(string $method, string $url, array $options = []): ResponseInterface
    {
        $host = parse_url($url, \PHP_URL_HOST);

        if (\is_string($host) && str_ends_with($host = strtolower($host), '.localhost')) {
            $resolve = \is_array($options['resolve'] ?? null) ? $options['resolve'] : [];

            if (!isset($resolve[$host]) && null !== $ip = ($this->lookup)($host)) {
                $resolve[$host] = $ip;
                $options['resolve'] = $resolve;
            }
        }

        return $this->client->request($method, $url, $options);
    }
}
