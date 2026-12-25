# qvantera-venue-runner — local agent instructions

Workspace-wide rules: `../AGENTS.md`. Reference: `../docs/engineering/`. This file covers only
what is specific to this repository.

## What this repo owns

The venue runner: the venue egress of Qvantera, a product of its own that customers install on
their own hosts, and that the platform installs the same way for its hosted runners. It relays the
venue REST requests spot-gateway has signed, once each, and holds the venue WebSocket sockets
spot-gateway opens through it. Image `ghcr.io/quadrantcapital/venue-runner`.

| Path | Owns |
| --- | --- |
| `src/` | the runner |
| `src/lanes.ts` | the egress lanes: which addresses, what the venue sees from each, the platform's selection |
| `src/bus.ts` | the NATS login over WebSocket (token) or TCP (the platform's own hosted runner), and its renewal before the callout's user expires |
| `compose.yaml`, `.env.example`, `install.sh` | the customer install; copied into the image at `/app/install/` |
| `README.md` | written for a customer, not for this team |

## The boundary — the most important rule here

The runner is outside the platform's trust boundary: a customer runs it on a host the platform
does not control. So:

- **It never holds a venue secret.** What reaches it is a URL, headers carrying the API key, a body
  spot-gateway signed, and a socket's frames. Signing, adapters, rate limits and the breaker stay in
  spot-gateway — invariant 3 in `../AGENTS.md`.
- **It depends on the contract bindings only** — `@quadrantcapital/proto` and the frame codec
  `@quadrantcapital/wire`. Never on `db`, `messaging`, `observability` or anything from
  qvantera-trading or qvantera-venue: it is installed by people who are not this team, and the
  runner/v1 contract is the whole of what it shares with the platform.
- **It never decides where a request goes.** spot-gateway chooses the runner and the lane of every
  request and socket, and counts the venue's limits; the runner binds the lane it is told. The one
  bound is its operator's: `RUNNER_ALLOWED_HOSTS`, when set, refuses any other host unsent.
- **It never retries a request.** One that went out and was not answered is spot-gateway's to call
  ambiguous.
- It reaches the platform outbound only, as a NATS client over the platform's WebSocket listener.

## The login, and why it is renewed before it expires

A registered runner presents its token as the NATS password over the platform's WebSocket listener;
Control's auth callout answers with a user holding exactly that runner's subjects, its hello and its
inbox, for `session_ttl_sec`. The server ends the connection at that expiry, and a reply can only go
out on the connection its request came in on — so a request in flight at the cut would lose its
answer, and a lost create answer is an ambiguous order. `bus.ts` therefore logs in again at 70 % of
the login's life, subscribes the new connection, drains the old one's subscriptions and closes it
only once every request it delivered has been answered. `runner.token.nats.test.ts` holds a request
across the renewal against a real nats-server with a callout; it fails with the renewal switched off.
`bus.rollover.nats.test.ts` rolls the login over, and shuts the bus down, under concurrent requests;
it fails with `unsubscribe` in place of `drain`.

Every subscription is in one queue group, so while two connections overlap — or two processes run
with one token — each message reaches one of them, never both.

## No slop

The workspace rule applies: [`../AGENTS.md` § No slop](../AGENTS.md#no-slop). In short: no backlog key,
decision id or ClickUp id in code, comments, configuration, test names or this repository's documents (T1);
no comment that restates the code or outruns its reason (T2, T3); each fact once (T4); no check, catch,
fallback, wrapper or repeated validation without a failure you can name (C1–C5).

## Commands

`yarn build` · `yarn test` · `yarn typecheck` · `yarn lint` · `yarn audit:deps` · `yarn dev`

`scripts/gitleaks.sh history|staged|selftest` looks for secrets: CI's `test` job scans every commit, and the
pre-commit hook what is staged. Enable the hook once per clone: `git config core.hooksPath .githooks`. A
false positive is an inline `gitleaks:allow` comment, or for a commit already in history its fingerprint in
`.gitleaksignore` with the reason; `.gitleaks.toml` is not widened for it.

`*.nats.test.ts` start a throwaway `nats:2.15.2-alpine` with their own configuration
(`src/nats-harness.ts`) and skip only without Docker.

The key-material test stays with the transport that builds every runner-bound message:
qvantera-venue `apps/spot-gateway/src/runner-key-material.test.ts`. Nothing here could add a
secret to a message — the runner never has one — so that is where the property is held.

## Releases

`dev` builds the image once per tree (`:tree-*`, `:sha-*`, `:dev`); `main` promotes that build to
`:latest` and builds nothing, as in every qvantera repository. The version customers see is
`package.json`'s, reported in the runner's hello and heartbeat; raising the oldest version the
platform serves is a contract change (`runner_min_version` in qvantera-contracts).
