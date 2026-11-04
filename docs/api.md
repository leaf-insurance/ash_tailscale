# HTTP APIs

Use your existing Phoenix API routes; LiveView is not involved. Keep the same
[private Unix socket + Serve boundary](deployment.md). Each HTTP request gets a
fresh actor from Serve assertions. Tagged clients do not supply the human identity
AshTailscale requires.

## Phoenix pipelines

Phoenix's generated `:api` pipeline only uses `plug :accepts, ["json"]`. It does
not fetch sessions, authenticate requests or enable CSRF protection. `:accepts`
negotiates the response format; it does **not** restrict request content types.

Keep normal Phoenix session/CSRF protection for HTML, LiveView and session-based
JSON routes. A separate, sessionless API need not require cookies or CSRF tokens,
but must address the cross-site request risk below.

## Sessionless JSON requests

Unlike a bearer token supplied explicitly by a client, Tailscale identity is
supplied automatically by Serve—even for requests triggered by another website.
Removing cookies therefore does not remove the CSRF risk.

Before exposing a tokenless API, enforce these rules in your application's plugs:

- Require `Content-Type: application/json` for state-changing requests; accept
  GraphQL operations via POST only. Reject form, multipart, plain-text and missing
  content types before execution; never allow mutations through GET.
- If an `Origin` header is present, require an exact trusted origin, including
  scheme and port. Reject `null` and untrusted origins. CLI clients may omit it.
- Do not enable wildcard or untrusted CORS origins. Cross-origin browser JSON
  requests require preflight approval; do not grant it to untrusted sites, even
  without cookies. LiveView socket origin checks do not protect HTTP routes.

These guards are application responsibilities, **not features of
`AshTailscale.Plug`**. Otherwise, retain Phoenix's standard CSRF protection.

## Try the example

[`examples/api.ex`](https://github.com/leaf-insurance/ash_tailscale/blob/main/examples/api.ex)
adds `POST /api/reports` to the existing example launcher. Its separate Phoenix
`:api` pipeline uses `:accepts`, the example request guard, then `AshTailscale.Plug`;
no session fetch, CSRF token or CORS middleware. Browser routes stay unchanged.

From this repository, with dependencies installed, use a **dedicated development
Serve setup** and the [write-capability grant](deployment.md#2-grant-and-serve).
The Serve command changes this node's configuration:

```sh
export TS_HOST="your-server.your-tailnet.ts.net"
export TS_SOCKET_PATH="$(mktemp -d)/phoenix.sock"
export SECRET_KEY_BASE="$(openssl rand -hex 64)"
sudo tailscale serve --bg --accept-app-caps=example.com/cap/reports "unix:$TS_SOCKET_PATH"
(umask 077; MIX_ENV=test mix run examples/serve.exs)
```

From an untagged, user-owned client, in another terminal:

```sh
curl --fail-with-body "https://your-server.your-tailnet.ts.net/api/reports" \
  -H 'Content-Type: application/json' \
  --data '{"title":"API submission"}'
```

Success returns HTTP 201 with `id`, `title` and the authenticated `login`. Missing
identity returns 401; missing write permission returns 403. The report uses the
existing disposable example resource, not persistent storage. Serve stays
configured after stopping the launcher; manage that separately.

## Authenticate and authorize

After those request protections, add `plug AshTailscale.Plug` to the API pipeline.
It does not require a session or validate CSRF tokens. Pass its actor to Ash:

```elixir
Ash.read(MyApp.Reports.Report, actor: Ash.PlugHelpers.get_actor(conn))
```

For AshGraphql, propagate that actor through its documented actor/context
integration so generated actions run with your resource policies, including
[`AshTailscale.CapabilityCheck`](live_view.md#3-authorize-ash-actions). Assigning an
actor to the connection alone does not authorize operations.

The JSON example has local Unix/TCP HTTP tests, not real Serve/browser validation.
AshGraphql integration remains untested. GraphQL subscriptions need their own
socket authentication and permission-lifetime handling; LiveView's integration
does not cover them.
