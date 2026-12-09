# HTTP Basic in front of a legacy app

A legacy app that uses HTTP Basic usually already has a password file or a user
store, and nobody wants to rewrite its login. This demo puts the Praxis Policy
Engine (PPE) in front of such an app with the builtin `identity/basic` resolver
and walks it through three steps:

1. PPE checks the app's existing `.htpasswd` file.
2. The same users and the same hashes move into a YAML user file that can also
   carry roles and an expiry date.
3. The password check moves to an HTTP verification service.

At every step a browser gets a Basic password prompt, the app is told who is
calling, and the app never sees the password. The demo ends with a comparison
of the three directories, so you can pick the one to start with and know what
would make you move to the next.

> The gateway is the stock Praxis server at a pinned commit of `main`, which
> includes the host support Basic needs. It uses the published
> `praxis-policy` 0.8.0. See [Build](#build).

## How it works

```text
browser or curl ── Authorization: Basic YWxpY2U6...
  │                 X-Forwarded-For: <caller>   (trusted from loopback only)
  ▼
Praxis gateway (:8098), policy filter, one route per step
  /step1/...        identity/basic, htpasswd    out/htpasswd
  /step2/...        identity/basic, user_file   out/users.yaml   (roles, expiry)
  /step2/admin/...  the same user_file resolver, plus require(role.admin)
  /step3/...        identity/basic, http ─────▶ verification service (:9141)
                                               POST user_id + password
                                          ◀─── {"valid": true, "roles": [...]}
  any other path    no resolver: refused
  then, on every step:
    assert x-remote-user from subject.id, strip Authorization
  │
  ▼
legacy app (:9140)   reads x-remote-user, as an app behind Basic reads REMOTE_USER

A refusal goes back to the caller as 401 with WWW-Authenticate: Basic realm="legacy-app"
```

Each step is a route in [config/policy.yaml](config/policy.yaml) that names its
own resolver:

```yaml
routes:
  - http: { path_prefix: /step1 }
    authentication: [step1-htpasswd]
    authorization:
      pre_invocation:
        - "require(authenticated)"

  - http: { path_prefix: /step2 }
    authentication: [step2-users]
    authorization:
      pre_invocation:
        - "require(authenticated)"

  - http: { path_prefix: /step2/admin }
    authentication: [step2-users]
    authorization:
      pre_invocation:
        - "require(authenticated)"
        - "require(role.admin)"
```

The admin subtree names the same resolver as `/step2` because routes do not
inherit from each other. It is the same instance, so the two routes share one
file index and one failure limiter.

What the app is told, on every step:

```yaml
global:
  assertions:
    request:
      headers:
        - name: x-remote-user
          from: subject.id
      strip: [authorization]
```

Where each fact comes from:

| Fact | Trusted source | Not trusted |
|---|---|---|
| Who is calling (`x-remote-user`) | The username whose password the directory accepted | Any `x-remote-user` the caller sent, which the gateway replaces (see [Limits](#limits) for callers that bypass it) |
| Roles (step 2 and 3) | The user file record, or the verification service's answer | Anything in the request |
| Expiry (step 2) | The record's `expires_at` | The client |
| Which caller a failure counts against | The TCP peer, or the `X-Forwarded-For` hop a trusted proxy wrote | `X-Forwarded-For` from an untrusted peer |
| Which service checks step 3 passwords | The URL fixed in the policy | The request |

## Run it

```bash
./run-demo.sh          # all scenarios
./run-demo.sh 03 11    # the named ones
```

Needs a Rust toolchain through `rustup`, `curl`, `jq`, and Python 3, with
loopback ports 8098, 9140 and 9141 free. No Docker: the two mock services are
one standard-library Python script. Praxis refuses to run as root.

The script builds the gateway, starts the services, runs the scenarios and
stops everything. It exits non-zero if any claim fails. Both services record
what they receive, so a scenario checks what the app and the verification
service actually got, not only the status code. Every scenario starts a fresh
gateway on fresh copies of the files in `config/`, so scenarios can edit the
password file without touching the committed one.

To try the prompt in a browser, build once with `./run-demo.sh`, then start the
pieces by hand and open <http://127.0.0.1:8098/step1/>:

```bash
tools/services.sh start app && tools/services.sh start verify && tools/gateway.sh start
# ... sign in as alice / wonderland-7, then:
tools/gateway.sh stop; tools/services.sh stop app; tools/services.sh stop verify
```

## Scenarios

| # | Scenario | Result |
|---|---|---|
| 01 | No credential on each step; then Alice signs in claiming `x-remote-user: admin` | 401 with `WWW-Authenticate: Basic realm="legacy-app"` on all three steps. Alice gets 200 and the app sees `alice` and no `Authorization`. Paths outside the steps are refused and never reach the app |
| 02 | A wrong password for Alice, and an unknown user | The same 401 `auth.invalid_credentials` for both, so a client cannot tell which usernames exist |
| 03 | Bob is removed from the password file; Alice changes her password | Both keep their old access until the next reload (2s), then lose it. Alice's new password works after the reload |
| 04 | Alice signs in on step 1, then step 2 | The same password works on both: the hashes moved unchanged |
| 05 | Alice and Bob request `/step2/admin`; Bob then tries `/step2//admin`, `/step2/./admin` and `/step2/%61dmin` | Alice (role `admin`) gets 200. Bob gets 403 from the role rule, with no password prompt. The other spellings reach the app as written, which [Limits](#limits) explains |
| 06 | Carol, whose user file record has expired | 401 `auth.credential_expired` on step 2. The `.htpasswd` file never had her |
| 07 | Alice on step 3 | 200. The verification service got her username and a password; the app got neither the password nor `Authorization` |
| 08 | Alice is disabled at the verification service | Served from the cached answer until it expires (4s), then 401 |
| 09 | The verification service goes down | Bob, with no cached answer, gets 401 `auth.directory_unavailable` and never reaches the app. Alice is served from the cache until it expires, then refused |
| 10 | The password file is replaced with one that cannot load | The last good copy keeps serving past the reload interval, then every request gets 401 `auth.directory_unavailable` at the 6s staleness limit |
| 11 | Three wrong passwords for Alice from one address | That address gets 401 `auth.too_many_failures`, even with her correct password, and its guesses no longer reach the verification service. Alice from another address signs in normally |
| 12 | Every credential path above, replayed with `RUST_LOG=debug` | No password, guess or base64 credential appears in the gateway log, and the debug line naming the rejected user is present, so the search ran on a debug log |

The timings are short so the scenarios finish quickly: `refresh_secs: 2`,
`max_staleness_secs: 6`, `cache.ttl_secs: 4`, and a failure limit of 3 per
20s. A real deployment sizes each one for the revocation window it can accept.

## Choosing a directory

| | `htpasswd` (step 1) | `user_file` (step 2) | `http` (step 3) |
|---|---|---|---|
| A record carries | A username and a hash | A username, a hash, an optional `expires_at`, and any fields you name, such as roles | Whatever the service answers: a verdict, and roles, `expires_at` or other fields |
| Revocation takes effect | At the next reload, up to `refresh_secs` | At the next reload, up to `refresh_secs` | When the cached answer expires, up to `cache.ttl_secs`, or at once with no cache |
| When the directory is unavailable | The last good copy serves until `max_staleness_secs`, then every request is refused | The same | A request with no cached answer is refused. A cached one is served until its entry expires |
| Where passwords live | Hashes on the gateway host | Hashes on the gateway host | In the service. The gateway holds none, only short-lived cached answers keyed by HMAC |
| Pick it when | An existing `.htpasswd` is the source of truth and policy needs only the username | Policy needs roles or teams, or a credential must stop working on a date | A user store already exists, or passwords must not sit on the gateway host |

The `http` directory trusts the service's answer completely. A real service
must spend the same work on an unknown user as on a wrong password, or its
response time tells a caller which usernames exist, and it must apply its own
failure limit, since the gateway's is per process. The mock here does neither.

Every record in a file must share one cost profile, here bcrypt at cost 10, or
the file fails to load. Bcrypt costs about 40 ms a check at that cost, which is
the price of every sign-in on steps 1 and 2.

## Not the `basic_auth` filter

Praxis also has its own `basic_auth` filter. It is a different thing, and it is
deprecated in favor of what this demo shows:

| | Praxis `basic_auth` filter | PPE `identity/basic` (this demo) |
|---|---|---|
| Passwords | Listed in the Praxis config or an environment variable, in plaintext | Hashes in a directory file, or a verification service |
| Directory | None, or a KV store | `.htpasswd`, a user file, or an HTTP service, reloaded while running |
| What policy sees | A username | A username, plus roles, expiry or other fields from the record |
| Failure limit, expiry, staleness ceiling | No | Yes |
| Build | Experimental `basic-auth-filter` feature, off by default | Praxis's default build |

## What the host does

`identity/basic` verifies the credential and stops there. The policy engine
leaves six duties to the host. Here is where each is met in this demo:

| Duty | Where it is met | Shown by |
|---|---|---|
| Send the Basic challenge | The Praxis policy filter sends the `WWW-Authenticate` value the resolver supplies on a 401 | 01, 02, 06, 11 |
| Remove the credential before the app | `strip: [authorization]` under `global.assertions.request` | 01, 07 |
| Keep the password out of logs | Praxis's access-log and tracing filters refuse at config load to record `authorization`, and `identity/basic` never logs the password | 12 |
| Supply the client address | The policy filter passes the caller's address to the resolver, from the peer or a trusted proxy (`trusted_proxies` in [config/praxis.yaml](config/praxis.yaml)) | 11 |
| Require TLS | **Not met.** The demo listens on loopback in plaintext | [Limits](#limits) |
| Protect the link to the verification service | **Not met.** The mock is on loopback, with no authentication and no TLS | [Limits](#limits) |

A credential no Basic resolver accepts, such as a Bearer token on a step route,
is refused with `WWW-Authenticate: Bearer`, because no resolver supplied a
challenge for it.

## Credentials

| User | Password | Step 1 | Step 2 | Step 3 |
|---|---|---|---|---|
| `alice` | `wonderland-7` | yes | yes, role `admin` | yes, role `admin` |
| `bob` | `builder-42` | yes | yes, role `viewer` | yes, role `viewer` |
| `carol` | `expired-99` | no | expired | no |

The hashes in [config/htpasswd](config/htpasswd) and
[config/users.yaml](config/users.yaml) were minted with:

```bash
htpasswd -nbB -C 10 alice wonderland-7
htpasswd -nbB -C 10 bob builder-42
htpasswd -nbB -C 10 carol expired-99
htpasswd -nbB -C 10 alice looking-glass-8   # alice's new password in scenario 03
```

`-b` puts the password on the command line, which is fine for demo passwords
and wrong for real ones: drop it and `htpasswd` prompts instead.

## Build

[gateway/Cargo.toml](gateway/Cargo.toml) depends on the stock Praxis server at
a pinned commit of `main`. That commit renders the resolver's challenge and
passes the client address to it, and it depends on `praxis-policy` 0.8.0 from
crates.io, whose default features include `identity/basic`. No Praxis source is
changed and no engine crate is patched.

When a Praxis release includes this support, replace the git dependencies with
the published crate.

## Limits

- **Loopback and plaintext.** Basic sends a reusable password on every request.
  Outside a local demo, give the listener a `tls:` block.
- **The verification service link.** The mock takes the password over plain
  HTTP (`allow_cleartext: true`) with no service credential, and
  `praxis.yaml` sets `allow_private_idp: true`, which permits every private
  destination. A real service needs TLS, a `service_auth` secret, and a network
  that only the gateway can reach it from.
- **A trusted forwarded address.** `trusted_proxies` trusts loopback, so the
  scenarios can play several callers on one listener. In production, list only
  proxies that overwrite `X-Forwarded-For`; a client that can choose its own
  address can start a fresh failure budget on every request.
- **The app must be reachable only through the gateway.** The app trusts
  `x-remote-user`, and the gateway replaces that header only on requests that
  pass through it. A client that can reach the app directly can claim to be
  anyone. Bind the app to an interface only the gateway can reach, firewall it,
  or require mTLS from the gateway. The demo app listens on loopback, and the
  scenarios call it directly to read its receipts. If the app reads the
  username from a CGI or WSGI environment variable, check that an
  `x_remote_user` header cannot set the same variable.
- **Route prefixes match the path as written.** The policy engine compares
  `path_prefix` byte for byte, and this Praxis build does not normalize the
  request path first. So `/step2//admin`, `/step2/./admin` and `/step2/%61dmin`
  fall to the `/step2` route, which does not require the admin role, and reach
  the app unchanged (scenario 05). The mock app treats them as different
  paths. A real app that merges slashes or decodes `%61` would serve its admin
  pages to any signed-in user. Until the gateway normalizes paths, have the app
  check the role itself, or have it refuse paths that are not canonical.
- **Failure limit per process.** The counters live in the gateway's memory.
  Each replica keeps its own, a restart clears them, and one username guessed
  from many addresses is not bounded. An edge rate limiter covers that.
- **The mock verifier.** It compares plaintext passwords, answers unknown users
  instantly, and applies no failure limit of its own.
- **A pinned pre-release Praxis.** See [Build](#build).

## Files

| Path | What it is |
|---|---|
| `run-demo.sh` | Build, start, run the scenarios, stop |
| `config/policy.yaml` | The three resolvers, the routes, and what the app is told |
| `config/praxis.yaml` | Listener, filter chain, trusted proxies, upstream |
| `config/htpasswd` | Step 1's password file |
| `config/users.yaml` | Step 2's user file: the same hashes, with roles and an expiry |
| `gateway/` | The Praxis server at a pinned commit |
| `services/services.py` | Mock legacy app and verification service |
| `scenarios/` | 01-12 and their shared helpers |
| `tools/` | Start and stop the gateway and the services |
