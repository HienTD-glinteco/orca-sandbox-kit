# Reaching the runtime from a phone, over the internet

All three options below change one thing only: the address Orca advertises in
its pairing offer. The runtime always binds `0.0.0.0:6768` inside the sandbox;
`--pairing-address` never moves that.

**The pairing URL is the entire access control.** It carries a device token and
E2EE key material. Whichever path you pick, the endpoint is reachable by whoever
finds it — what stops them is not having paired. Treat the URL like a password:
never in chat, a ticket, a commit, or a proxy access log.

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
- **Phone.** The mobile app pairs by **scanning a QR**, and the runtime only
  produces one when it was started with `--mobile-pairing`. The default offer is
  scoped `runtime`: it carries `pairing.webClientUrl` and **no QR**, which is why
  the web client reports that scanning is not supported. Switch scope:

  ```bash
  make pair-mobile      # prints the QR to scan
  make pair-desktop     # switch back
  ```

  Switching scope **restarts the runtime**, because `--mobile-pairing` is a
  serve-time flag — expect up to two minutes for the clean shutdown. Asking for
  the scope you are already serving costs nothing: it prints
  `already serving mobile pairing -- no restart needed`. And `make pair` never
  restarts anything; it just reads the current offer.

  Verified on v1.4.187: with `--mobile-pairing` the readiness block reports
  `pairing.scope: "mobile"` and gains `pairing.qr`; without it, `scope:
  "runtime"` and no `qr`. Mobile scope has no web-client URL, so the two are
  alternatives, not both at once.
- **The sandbox's own CLI.** Every `orca` subcommand works from inside, so you
  can drive the fleet from a terminal Orca itself opened. `orca worktree ps`,
  `orca terminal send`, the whole `orchestration` group.

## The finding that decides this: put the tunnel on the host

A tunnel client run **inside** the sandbox does not work, and the reason is
structural rather than a missing allow rule. Measured here:

1. `cloudflared tunnel --url ...` inside the sandbox **does** get a public URL —
   registration is ordinary HTTPS through the sandbox proxy and succeeds.
2. The tunnel's own transport is different: raw TLS to a Cloudflare edge IP on
   7844 (or 443), with the edge certificate verified against a CA compiled into
   `cloudflared`.
3. That handshake is terminated: `TLS handshake with edge error: EOF`, on both
   ports, with SRV discovery bypassed via an explicit `--edge`. An egress path
   that terminates and re-signs TLS cannot satisfy a pinned CA — allowing
   `*.argotunnel.com` would not change it.
4. Separately, edge discovery needs an SRV record (`_v2-origintunneld._tcp.
   argotunnel.com`) that the sandbox resolver does not answer — a second,
   independent blocker.

So the tunnel belongs on the **host**, where egress is unrestricted. That also
keeps the shape you already chose: the sandbox stays a closed box, and the only
thing crossing the boundary is one published port.

## Option A — cloudflared on the host (verified path)

```bash
scripts/host-tunnel.sh                        # throwaway *.trycloudflare.com URL
scripts/host-tunnel.sh https://orca.you.dev   # a named tunnel you already run
```

The script publishes 6768, checks something answers on it, starts cloudflared
against `http://127.0.0.1:6768`, waits for a **registered** connection (not just
a URL), then runs `orca-pair --set` inside the sandbox and prints the pairing
URL. Orca normalises `https://` to `wss://`, and Cloudflare proxies the
WebSocket upgrade — the one capability a reverse proxy in front of Orca needs.

A `quick` URL is public for as long as it lives. For anything beyond a debugging
session, use a named tunnel with Cloudflare Access in front of the hostname.

### Putting Cloudflare Access in front of it

Two dialogs ask for different things and it is easy to fill in the wrong one.

**Tunnel → Public Hostname → Service** is where an origin goes:

| Field | Value | Why |
| --- | --- | --- |
| Type | **HTTP** | measured: the runtime answers plain `HTTP/1.1 200` on 6768 and has no TLS of its own. TLS is Cloudflare↔client only |
| URL | `localhost:6768` | cloudflared runs on the **host**, and `sbx ports --publish 6768:6768` puts the sandbox port on the host's loopback. The sandbox's own IP is not reachable from cloudflared |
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
Orca desktop/mobile client cannot complete an interactive SSO redirect. Cloudflare's
answer for non-browser clients is a service token sent as
`CF-Access-Client-Id` / `CF-Access-Client-Secret` headers, with the policy
action set to **Service Auth** — but the Orca CLI exposes no way to attach
custom headers to a paired environment, so there is no obvious place to put
them. Three ways out, in the order I would try them:

1. **WARP + an Allow policy scoped to your enrolled devices.** Identity travels
   at the network layer, so the native client needs no headers and the whole
   hostname stays protected. This is the option that actually guards the
   WebSocket.
2. **Access on the hostname, browser client only.** Use
   `pairing.webClientUrl` from a browser and accept that the native app will not
   connect.
3. **No Access, pairing only.** Which is where you started: the pairing URL
   carries the device token and the E2EE key, so the channel is still
   end-to-end encrypted and unpaired callers get nothing. Access would have
   added a second gate in front of it, not the only one.

**Confirmed in practice.** A quick tunnel with no Access in front of it pairs
and connects. The same setup behind a named tunnel with Cloudflare Access fails
on authentication — which is the prediction above, not a misconfiguration to
hunt down: Access is a browser identity gate and the Orca client cannot complete
its redirect. Pick one of the three options above rather than trying to make the
native client pass an Access policy it has no way to satisfy.

Still not verified here: WARP + a device-scoped Allow policy, which is option 1
and the only one that both protects the WebSocket and lets the native client
through. The origin, protocol, port, WebSocket upgrade and advertised-address
handling are measured; the WARP path is from Cloudflare's documented model.

## Option B — Tailscale on the host

Upstream's own recommendation is a Tailscale address, and if your laptop and
phone are already on the same tailnet this is the shortest path — no tunnel
process at all, nothing exposed publicly, and one address that works from both.

The one thing to get right: **publish on the tailnet address, not on loopback.**
A bare `--publish 6768:6768/tcp` binds `127.0.0.1` (and `::1`), which your phone
cannot reach however good the tailnet is.

```bash
tailscale ip -4                       # on the host, e.g. 100.64.1.20
make ports HOST_IP=100.64.1.20        # binds the tailnet address
make address ADDR=100.64.1.20:6768    # what both clients dial
make pair                             # desktop / laptop browser
make pair-mobile                      # QR for the phone
```

The laptop reaches its own tailnet IP fine, so the same address serves both —
you do not need a second publish for local use. A MagicDNS name
(`laptop.tailnet-name.ts.net:6768`) works in place of the IP and survives an
address change.

If the phone connects and the laptop does not, or vice versa, check `sbx ports
orca`: an old loopback-only mapping left in place is the usual cause.

Running `tailscaled` **inside** the sandbox is a different proposition: it wants
`/dev/net/tun`, and whether you get one is a property of your environment.
Userspace networking (`--tun=userspace-networking`) covers outbound but inbound
to a local port needs `tailscale serve`. **Not tested here** — check TUN
availability before building anything on it.

## Option C — Orca Relay (built-in, unproven headless)

Orca ships a hosted relay for exactly this case: when a phone cannot reach the
runtime directly, it connects through a relay cell. That is why the mobile app
works for people who never configure a tunnel.

From the binary, for the record:

- director `https://relay.onorca.dev`; cells are HTTPS subdomains of it
- relay token from `https://login.onorca.dev/v1/desktop/auth/relay-token`
- overridable with `ORCA_RELAY_URL` / `ORCA_CLOUD_API_URL`
- region chosen by latency probes, cached 24h; the phone dials the exact cell
  URL carried in the pairing payload

The catch: minting a relay token needs an **Orca Cloud sign-in**, and the
headless CLI has no sign-in command — `orca --help` offers `account add` for
managed Claude/Codex accounts and nothing for cloud auth. It appears to be a
desktop-GUI flow. The kit allows the domains so the path is not blocked, but
**this was not verified**.

Worth one experiment before you build anything: pair the sandbox from the Orca
desktop app, then try the phone off Wi-Fi. If it connects, relay is doing the
work and you need neither A nor B.

## In-sandbox `orca-tunnel`, and when it is still useful

The kit still ships `orca-tunnel` (`quick` / `named` / `status` / `stop`). It is
the right tool if your sandbox has a permissive egress policy — one that passes
TCP through without interception. On an intercepting policy it now fails loudly
with the diagnosis instead of leaving the pairing address pointing at a URL that
resolves and answers nothing:

```
orca-tunnel: got URL https://... -- waiting for the tunnel to register ...
orca-tunnel: the tunnel never registered a connection.
  Edge discovery needs an SRV record this resolver will not answer.
  Retry with: CLOUDFLARED_EDGE=$(dig +short A region1.v2.argotunnel.com | head -1):7844
```

`CLOUDFLARED_EDGE` skips SRV discovery; `CLOUDFLARED_PROTOCOL` defaults to
`http2` because cloudflared otherwise prefers QUIC on UDP/7844, which a proxied
egress will not pass either.

## Which to pick

| | where it runs | infra needed | exposure | verified |
| --- | --- | --- | --- | --- |
| A: cloudflared | host | none (quick) / a domain (named) | public URL, pairing-gated | tunnel mechanics yes; your host's run is the last mile |
| B: Tailscale | host | a tailnet | private | standard, not exercised here |
| B': Tailscale | sandbox | tailnet + `/dev/net/tun` | private | no |
| C: Orca Relay | sandbox | none | Orca's relay | no — needs cloud sign-in |
| in-sandbox cloudflared | sandbox | permissive egress | public URL | **fails on an intercepting proxy** |

## Checking it worked

```bash
sbx exec orca -- orca-pair --status | jq .advertisedEndpoint
sbx exec orca -- orca-pair          # the URL to scan on the phone
```

If the phone shows the host but stays grey for a few seconds before connecting,
that is a known mobile-client behaviour on the relay path, not your setup — see
Orca's `docs/mobile-relay-ux-findings.md`. If it never connects, the advertised
address does not route to the bound port; that is the only failure this layer
has.
