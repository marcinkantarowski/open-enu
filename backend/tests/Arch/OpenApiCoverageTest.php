<?php

declare(strict_types=1);

namespace App\Tests\Arch;

use Symfony\Bundle\FrameworkBundle\Test\KernelTestCase;
use Symfony\Component\Routing\RouterInterface;

/**
 * Every route under `/api/` is in the spec (ADR-0012).
 *
 * The spec is what the frontend's types, an MCP client and an agent read; a
 * route missing from it does not exist for any of them. `openapi-check` only
 * proves the committed file matches what nelmio dumps - not that nelmio was
 * asked about every route. Its `path_patterns` once read `^/api(?!/doc)`: meant
 * to skip a doc page that lives at `/doc.json`, it dropped every `/api/doc…`
 * route a project added (`/api/documents`, `/api/doctors`), and every check
 * stayed green.
 *
 * Reads the committed spec rather than dumping one: `openapi-check` already
 * fails when the two differ.
 */
final class OpenApiCoverageTest extends KernelTestCase
{
    public function testEveryApiRouteIsInTheSpec(): void
    {
        self::bootKernel();
        $router = self::getContainer()->get('router');
        \assert($router instanceof RouterInterface);

        $spec = json_decode((string) file_get_contents(\dirname(__DIR__, 2) . '/openapi.json'), true, flags: \JSON_THROW_ON_ERROR);
        \assert(\is_array($spec) && \is_array($spec['paths'] ?? null));

        $missing = [];
        foreach ($router->getRouteCollection() as $name => $route) {
            if (str_starts_with($route->getPath(), '/api/') && !\array_key_exists($route->getPath(), $spec['paths'])) {
                $missing[] = $name . ' ' . $route->getPath();
            }
        }
        sort($missing);

        self::assertSame([], $missing, 'Routes absent from backend/openapi.json - check `path_patterns` in config/packages/nelmio_api_doc.yaml, then `make openapi`.');
    }
}
