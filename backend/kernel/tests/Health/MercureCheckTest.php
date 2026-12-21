<?php

declare(strict_types=1);

namespace OpenEnu\Kernel\Tests\Health;

use OpenEnu\Kernel\Health\MercureCheck;
use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;
use Symfony\Component\HttpClient\MockHttpClient;
use Symfony\Component\HttpClient\Response\MockResponse;

/**
 * What the hub's answer to an empty subscription says about it. The answers
 * are the ones hubs 0.24 and 1.1 give; the release health gate depends on
 * reading them right.
 */
#[CoversClass(MercureCheck::class)]
final class MercureCheckTest extends TestCase
{
    /** @return iterable<string, array{int}> */
    public static function hubAnswers(): iterable
    {
        yield 'no match/topic parameter (anonymous on, as in development)' => [400];
        yield 'no token (anonymous off, as in production)' => [401];
    }

    #[DataProvider('hubAnswers')]
    public function testTheHubRefusingAnEmptySubscriptionIsHealthy(int $status): void
    {
        $asked = null;
        $http = new MockHttpClient(static function (string $method, string $url) use (&$asked, $status): MockResponse {
            $asked = $method . ' ' . $url;

            return new MockResponse('', ['http_code' => $status]);
        });

        (new MercureCheck($http, 'http://mercure/.well-known/mercure'))->check();

        self::assertSame('GET http://mercure/.well-known/mercure', $asked, 'the hub path itself, on the internal address');
    }

    /** @return iterable<string, array{int}> */
    public static function unhealthyAnswers(): iterable
    {
        yield 'the web server without the hub behind the path' => [404];
        yield 'a hub that is down behind a proxy' => [502];
        // A 200 on the bare path would be something that is not a hub - a hub
        // never streams without a subscription.
        yield 'not a hub' => [200];
    }

    #[DataProvider('unhealthyAnswers')]
    public function testAnythingElseIsNot(int $status): void
    {
        $http = new MockHttpClient(new MockResponse('', ['http_code' => $status]));

        $this->expectException(\RuntimeException::class);
        $this->expectExceptionMessage((string) $status);
        (new MercureCheck($http, 'http://mercure/.well-known/mercure'))->check();
    }

    public function testAnUnusableUrlIsSaidSo(): void
    {
        $this->expectExceptionMessage('MERCURE_URL is not a URL.');
        (new MercureCheck(new MockHttpClient(), 'mercure'))->check();
    }
}
