# Mobile: sandbox (SSH) session opens to an empty chat + endless spinner, while local sessions and the desktop work

## Summary

On the Android app paired to a desktop Orca over Tailscale, opening a session
whose workspace runs in a remote SSH sandbox shows an empty chat pane with a
loading spinner, forever. The same session opens and works normally **on the
desktop**, and a session running **locally** on the laptop opens fine **on the
same phone**. Network capture shows the desktop answering in full and the
phone ACKing every byte, while the session screen's normal 2s
reconciliation poll keeps running against a pane that never fills.

## Environment

- Desktop: Orca AppImage on Ubuntu (latest at time of writing), agent
  workspaces on remote sandboxes reached over SSH (Docker Sandboxes / `sbx`).
- Mobile: Orca Android app, latest; app was fully uninstalled and reinstalled
  during testing.
- Transport: paired over Tailscale, desktop listening on `0.0.0.0:6768`,
  phone connecting from its tailnet address.

## Steps to reproduce

1. Pair the Android app with a desktop Orca over Tailscale.
2. On the desktop, have a workspace whose agent session runs on a remote SSH
   sandbox ("Run on" = a remote box).
3. On the phone, open that session.

**Expected:** the chat transcript renders, as it does on the desktop.
**Actual:** empty chat pane, spinner never resolves. A newly created session
behaves the same.

## What narrows it down

| Case | Result |
| --- | --- |
| Same session, opened on the **desktop** | works normally |
| **Local** (non-sandbox) session, opened on the **phone** | works normally |
| **Sandbox/SSH** session, opened on the **phone** | empty + spinner |

So pairing, Tailscale reachability and the mobile client in general are all
healthy; the failure is specific to sandbox-backed sessions viewed from mobile.

## Network evidence (tcpdump on the desktop, `tailscale0`, port 6768)

Idle on the phone's home screen — only WebSocket ping/pong:

```
desktop -> phone  length 2
phone -> desktop  length 6
```

While the stuck session is open — the session screen's regular 2s poll
(`use-mobile-session-tabs-reconciliation.ts`, not a retry), plus an initial
~33KB burst from the desktop:

```
phone   -> desktop  length 400
desktop -> phone    length 1808
phone   -> desktop  ack (no data)
...repeats every ~2 seconds, identical sizes (the designed poll interval)
```

`0 packets dropped by kernel`; the phone ACKs everything the desktop sends.
The desktop is answering and the link is healthy; the poll is expected.
What is missing is terminal output: the mobile chat pane is a terminal fed by
`terminal.subscribe`, and it stays empty for sandbox-backed sessions only.

## Ruled out during investigation

- **Not a transport/address problem.** `ss -tnp` shows a live ESTAB from the
  phone's tailnet IP to `100.x:6768` the whole time.
- **Not stale pairing or E2EE key state.** The mobile app was uninstalled and
  reinstalled, the desktop keypair removed, and the devices re-paired: a
  brand-new connection reproduced the identical behaviour.
- **Not desktop/mobile version skew.** Both were updated to the newest builds.
- **Not a PTY reattach failure.** The desktop logs
  `pty.attach succeeded ... replay=true` for the relevant PTYs; no
  `PTY not found` / `SSH_SESSION_EXPIRED` occurs when the phone opens the
  session. Opening the session on the desktop first (so a live PTY exists)
  does not help either.
- **Not the SSH relay deploy itself.** Desktop→sandbox connections work; the
  relay deploys and starts successfully.

## Desktop log during the failure

Nothing is logged on stdout that corresponds to the phone opening the session —
every line is `ssh-relay` / PTY / unrelated subsystem chatter, even though
tcpdump proves request/response traffic is flowing at that moment. If there is
a debug/verbose flag that would log the mobile-facing request handling, say
which and I will attach that too.
