# Reaching the runtime from a phone

Every option below changes one thing only: the address Orca advertises in its
pairing offer. The runtime always binds `0.0.0.0:6768` inside the sandbox;
`--pairing-address` never moves that.

**The pairing URL is the entire access control.** It carries a device token and
E2EE key material. Whichever path you pick, the endpoint is reachable by whoever
finds it — what stops them is not having paired. Treat the URL like a password:
never in chat, a ticket, a commit, or a proxy access log.

If the phone is on the same tailnet as the host, you do not need this file:
`make up && make pair-all` is the whole thing, and [GUIDE §5a](GUIDE.md) explains
why it publishes the port twice. What follows is for a phone that is *not* on
the tailnet.

## What the clients are

There is no separate "server UI" to install: the desktop app *is* the client,
and the headless runtime in the sandbox is what it connects to.

- **Orca desktop.** Pair it with the URL from `orca-pair`, or register the
  runtime permanently:
  `orca environment add --name sandbox --pairing-code 'orca://pair?code=...'`,
  then `orca environment list` / `environment show` / `environment rm`. The CLI
  calls these "remote Orca runtimes", which is exactly what a sandbox is.
- **Browser.** The readiness block also carries `pairing.webClientUrl`, and
  `orca-pair` prints it under the pairing URL — the same runtime, no install.
- **Phone.** The mobile app pairs by **scanning a QR**, which only exists in
  mobile scope. `make pair-all` issues both links with the right address for
  each; `make pair-mobile` / `make pair-desktop` flip the scope alone. See
  [GUIDE §5a](GUIDE.md) for what a flip costs and why it never disturbs a
  client that is already paired.
- **The sandbox's own CLI.** Every `orca` subcommand works from inside, so you
  can drive the fleet from a terminal Orca itself opened.

## Option A — Tailscale on the host (the path this kit assumes)

Upstream's own recommendation, and the shortest one: no tunnel process, nothing
exposed publicly, one address that serves the laptop and the phone alike.

```bash
tailscale ip -4          # on the host, e.g. 100.64.1.20
make up SANDBOX=box1     # hold the box up AND start the runtime -- first, always
make pair-all SANDBOX=box1
```

`pair-all` publishes the sandbox port on both `127.0.0.1` and the tailnet
address, then issues one link per client. The two publishes are not redundant:
the desktop runs on this host and cannot dial the host's own tailnet address —
Orca answers `host-unreachable` and refuses the link before it tries to connect.

The one thing to get right by hand, if you ever do this by hand: **publish on
the tailnet address, not on loopback.** A bare `--publish 6769:6768/tcp` binds
`127.0.0.1` and `::1`, which no phone can reach however good the tailnet is. A
MagicDNS name (`laptop.tailnet-name.ts.net:6769`) works in place of the IP and
survives an address change.

If the phone connects and the laptop does not, or vice versa, check `sbx ports
<sandbox>`: a stale loopback-only mapping is the usual cause.

Running `tailscaled` **inside** the sandbox is a different proposition: it wants
`/dev/net/tun`, and whether you get one is a property of your environment.
Userspace networking (`--tun=userspace-networking`) covers outbound, but inbound
to a local port needs `tailscale serve`. **Not tested here.**

## Option B — cloudflared on the host

For a phone off the tailnet, on someone else's network.

```bash
make tunnel                                    # throwaway *.trycloudflare.com URL
make tunnel URL=https://orca.you.dev           # a named tunnel you already run
```

`scripts/host-tunnel.sh` publishes the port, checks something answers on it,
starts cloudflared against `http://127.0.0.1:$HOST_PORT`, waits for a
**registered** connection (not just a URL), then runs `orca-pair --set` inside
the sandbox and prints the pairing URL. Orca normalises `https://` to `wss://`,
and Cloudflare proxies the WebSocket upgrade — the one capability a reverse
proxy in front of Orca needs.

**The tunnel client runs on the host, not in the sandbox**, and that is
structural rather than a missing allow rule. cloudflared's transport is raw TLS
to a Cloudflare edge IP, checked against a CA compiled into the binary; a
sandbox egress that terminates and re-signs TLS cannot satisfy it, measured as
`TLS handshake with edge error: EOF` on both 7844 and 443 with SRV discovery
bypassed via `--edge`. Allowing `*.argotunnel.com` does not change a pinned CA.
The kit used to ship an in-sandbox `orca-tunnel` for this; it was removed
because it cannot work on the default policy. Full measurement:
[AUDIT.md](AUDIT.md).

A `quick` URL is public for as long as it lives. For anything beyond a debugging
session, use a named tunnel with Cloudflare Access in front of the hostname.

### Putting Cloudflare Access in front of it

Two dialogs ask for different things and it is easy to fill in the wrong one.

**Tunnel → Public Hostname → Service** is where an origin goes:

| Field | Value | Why |
| --- | --- | --- |
| Type | **HTTP** | measured: the runtime answers plain `HTTP/1.1 200` and has no TLS of its own. TLS is Cloudflare↔client only |
| URL | `localhost:<host-port>` | cloudflared runs on the **host**, and `sbx ports --publish` puts the sandbox port on the host's loopback. The sandbox's own IP is not reachable from cloudflared |
| Path | leave empty | the web client is `/web-index.html` and the WebSocket upgrade is on `/`; both are the same origin |

**Access → Application** asks for the **public** hostname (`orca.example.com`) —
no internal address anywhere in that form.

Also turn on **WebSockets** for the zone (Network → WebSockets). The control
channel is a WS upgrade on `/`, verified here: `HTTP/1.1 101 Switching
Protocols`. Without it you get a working web page and a client that never
connects.

Then point the runtime at the public name. It normalises the scheme itself —
verified:

```bash
sbx exec orca -- orca-pair --set https://orca.example.com
# advertisedEndpoint becomes wss://orca.example.com, pairing.available true
```

**The part that will bite you: Access is built for browsers.** An
unauthenticated request is redirected to the identity-provider login, and the
Orca desktop/mobile client cannot complete an interactive SSO redirect.
Cloudflare's answer for non-browser clients is a service token sent as
`CF-Access-Client-Id` / `CF-Access-Client-Secret` headers with the policy action
set to **Service Auth** — but the Orca CLI exposes no way to attach custom
headers to a paired environment. Three ways out, in the order I would try them:

1. **WARP + an Allow policy scoped to your enrolled devices.** Identity travels
   at the network layer, so the native client needs no headers and the whole
   hostname stays protected. The only option that actually guards the WebSocket
   *and* lets the native client through — and the only one **not verified here**.
2. **Access on the hostname, browser client only.** Use `pairing.webClientUrl`
   from a browser and accept that the native app will not connect.
3. **No Access, pairing only.** Where you started: the pairing URL carries the
   device token and the E2EE key, so the channel is still end-to-end encrypted
   and unpaired callers get nothing. Access would have been a second gate in
   front of that, not the only one.

**Confirmed in practice.** A quick tunnel with no Access in front of it pairs
and connects. The same setup behind a named tunnel with Cloudflare Access fails
on authentication — which is the prediction above, not a misconfiguration to
hunt down. Pick one of the three rather than trying to make the native client
pass a policy it has no way to satisfy.

## Option C — Orca Relay (built-in, unproven headless)

Orca ships a hosted relay for exactly this case, which is why the mobile app
works for people who never configure a tunnel. From the binary, for the record:
director `https://relay.onorca.dev`, cells are HTTPS subdomains of it, relay
token from `https://login.onorca.dev/v1/desktop/auth/relay-token`, overridable
with `ORCA_RELAY_URL` / `ORCA_CLOUD_API_URL`.

The catch: minting a relay token needs an **Orca Cloud sign-in**, and the
headless CLI has no sign-in command — it appears to be a desktop-GUI flow. The
kit allows the domains so the path is not blocked, but **this was not verified**.

Worth one experiment before you build anything: pair the sandbox from the Orca
desktop app, then try the phone off Wi-Fi. If it connects, relay is doing the
work and you need neither A nor B.

## Which to pick

| | where it runs | infra needed | exposure | verified |
| --- | --- | --- | --- | --- |
| A: Tailscale | host | a tailnet | private | **yes — the path `make pair-all` builds** |
| B: cloudflared | host | none (quick) / a domain (named) | public URL, pairing-gated | tunnel mechanics yes; Access only in the negative |
| B': Tailscale | sandbox | tailnet + `/dev/net/tun` | private | no |
| C: Orca Relay | sandbox | none | Orca's relay | no — needs a cloud sign-in |

## Checking it worked

```bash
make status SANDBOX=box1              # runtime up? what is it advertising?
sbx exec box1 -- orca-pair            # the current offer, unchanged
```

If it never connects, the advertised address does not route to the published
port — that is the only failure this layer has. Work through
[GUIDE §5](GUIDE.md) before suspecting Orca.
