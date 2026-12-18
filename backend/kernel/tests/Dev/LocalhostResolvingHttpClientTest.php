<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Dev;

use OpenEnu\Kernel\Dev\LocalhostResolvingHttpClient;
use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\TestCase;
use Symfony\Component\HttpClient\MockHttpClient;
use Symfony\Component\HttpClient\Response\MockResponse;

/**
 * Which requests get an address handed to curl, and which are left alone.
 *
 * The lookup is the test's own, so nothing here depends on the machine's
 * resolver: what is checked is the `resolve` option curl would receive.
 */
#[CoversClass(LocalhostResolvingHttpClient::class)]
final class LocalhostResolvingHttpClientTest extends TestCase
{
    /** @var array<string, mixed> */
    private array $sent = [];

    /** @var list<string> */
    private array $looked = [];

    public function testALocalhostNameIsResolvedThroughTheLookup(): void
    {
        $this->client(['api.shop.localhost' => '172.18.0.5'])->request('GET', 'https://api.shop.localhost/health');

        self::assertSame(['api.shop.localhost' => '172.18.0.5'], $this->sent['resolve']);
    }

    public function testTheHostNameIsMatchedWhateverItsCase(): void
    {
        $this->client(['webhook-echo.shop.localhost' => '172.18.0.7'])->request('POST', 'https://Webhook-Echo.Shop.LOCALHOST/');

        self::assertSame(['webhook-echo.shop.localhost' => '172.18.0.7'], $this->sent['resolve']);
    }

    public function testANameThatDoesNotResolveIsLeftToCurl(): void
    {
        $this->client([])->request('GET', 'https://api.shop.localhost/health');

        self::assertEmpty($this->sent['resolve'] ?? null);
    }

    public function testOtherNamesAreNeverLookedUp(): void
    {
        $client = $this->client(['api.shop.com' => '10.0.0.1', 'localhost' => '127.0.0.1']);
        $client->request('GET', 'https://api.shop.com/health');
        $client->request('GET', 'http://localhost/health');
        $client->request('GET', 'https://notlocalhost/health');

        self::assertSame([], $this->looked);
        self::assertEmpty($this->sent['resolve'] ?? null);
    }

    public function testAnAddressTheCallerGaveWins(): void
    {
        $this->client(['api.shop.localhost' => '172.18.0.5'])
            ->request('GET', 'https://api.shop.localhost/health', ['resolve' => ['api.shop.localhost' => '10.9.8.7']]);

        self::assertSame(['api.shop.localhost' => '10.9.8.7'], $this->sent['resolve']);
        self::assertSame([], $this->looked);
    }

    public function testWithOptionsKeepsTheLookup(): void
    {
        $this->client(['api.shop.localhost' => '172.18.0.5'])
            ->withOptions(['timeout' => 2])
            ->request('GET', 'https://api.shop.localhost/health');

        self::assertSame(['api.shop.localhost' => '172.18.0.5'], $this->sent['resolve']);
    }

    /**
     * @param array<string, string> $addresses what the lookup knows
     */
    private function client(array $addresses): LocalhostResolvingHttpClient
    {
        $inner = new MockHttpClient(function (string $method, string $url, array $options): MockResponse {
            $this->sent = $options;

            return new MockResponse('{}');
        });

        return new LocalhostResolvingHttpClient($inner, function (string $host) use ($addresses): ?string {
            $this->looked[] = $host;

            return $addresses[$host] ?? null;
        });
    }
}
