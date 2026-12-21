# Mercure protocol 1.0 (hub 1.1)

## Why

Mercure 1.x is the hub's maintained line; 0.x gets no more fixes. Version 1.0 of the
protocol changes what a token looks like: an OAuth 2.0 access token (`typ: at+jwt`) with
`iss`, `aud`, `sub`, `client_id`, `jti`, and the grants in `authorization_details` instead
of a `mercure` claim. A subscriber names what it wants with `match=` instead of `topic=`,
and the subscriber cookie is called `__Secure-mercure_access_token`.

## Decisions

| Topic | Decision |
|---|---|
| Transport | Still a cookie (ADR-0006): `EventSource` cannot send a header. Same attributes as before - host-only on `api.${DOMAIN}`, `Path=/.well-known/mercure`, `Secure`, `HttpOnly`, `SameSite=Strict` - only the name changes |
| Subscriber token | Built by `symfony/mercure`'s `LcobucciFactory` (protocol 1.0), not by hand: `iss` = `DEFAULT_URI` (the API), `aud` = `MERCURE_PUBLIC_URL` (the hub), `sub` = `tenant:{tid}` (the grant is the tenant's; no user identifier, which could be an e-mail address, travels to the hub), `client_id` = `open-enu-app`, one hour |
| Grants | `/tenants/{tid}/events` exactly, and `/tenants/{tid}/progress/:id` as a URL pattern: `:id` matches one path segment, so nothing beneath another tenant's path |
| Publisher | `symfony/mercure-bundle` 0.5 → 0.7, `protocol_version: '1.0'`, claims `iss` = `DEFAULT_URI`, `sub` and `client_id` = `open-enu-backend` |
| Hub | `dunglas/mercure:v1.1` everywhere. `MERCURE_TRUSTED_ISSUERS` = the API, `resource_identifier` = the public hub URL: a token for another stack's hub or from another issuer is refused even with the right key |
| Transition | `protocol_version_compatibility 8` on the hub, and the old `mercureAuthorization` cookie (0.x token, `topic=` with a URI template) issued alongside, so a tab opened before the release keeps its stream until it reloads. Both go in a follow-up a week after every stack runs this |
| Deploy order | The hub must be 1.1 before an API that signs 1.0 tokens serves a request. `release.sh` pulls the hub image (with retries) right after the build, so `up` recreates hub and API together from images already on disk; a failed pull stops the release before the backup and the migrations, with the old stack running |

## Rejected

- **Bearer header through `fetch`** (as some sibling projects do): reopens ADR-0006 for no
  gain here - the hub is on the API's host, so the cookie already works and stays out of
  JavaScript's reach.
- **A `MERCURE_ISSUER` variable**: `DEFAULT_URI` already is the API's public URL, derived
  from `DOMAIN` by `make env`; a second variable meaning the same thing can disagree.

## Tests

- `PlatformEndpointsTest`: the 1.0 cookie carries an `at+jwt` with the caller's tenant only
  (exact + URL pattern), the right `iss`/`aud`/`sub`/`client_id`, and the same cookie attributes; the
  0.x cookie carries the same topics; no session, no cookie.
- Against the real hub, by hand before the release: a tenant hears only its own events, with
  either cookie; a forged, unsigned, foreign-issuer or expired token is refused; the
  subscriptions API is off in production.

## Changelog

- 2026-12-21: written; protocol 1.0 with 0.x compatibility.
- 2026-12-21: `client_id` is the controller's `CLIENT_ID` constant, and the test reads it from there - `make init` renames the test but never the kernel, so a project's copy of the test expected its own name.
