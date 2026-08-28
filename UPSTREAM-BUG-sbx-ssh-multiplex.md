# ssh exec channel hangs (no exit-status, no data) when it isn't the first channel on a ControlMaster connection

## Summary

An `ssh` exec session that pipes data via stdin (e.g. `tar -xzf -`) to a `*.sbx`
sandbox hangs silently — no `exit-status`, no data transferred, local `ssh`
never completes normally — whenever it is **not the first session channel**
opened on a given `ControlMaster` connection. The first channel on a fresh
master handles a multi-MB payload fine; a second channel reusing the same
master hangs even with no other channels involved.

This breaks Orca's relay-deploy step for every `sbx`-backed remote, because
that step always runs as the 2nd+ channel of one multiplexed connection
(stage-cleanup → stage-claim → upload), surfacing as:

```
Error invoking remote method 'ssh:connect': Error: system ssh relay upload
failed (exit 255): Connecting to sandbox "<name>"…
```

## Environment

- `sbx`/Docker Sandboxes version: `<fill in — sbx version>`
- OpenSSH: `OpenSSH_10.2p1 Ubuntu-2ubuntu3.5, OpenSSL 3.5.5 27 Jan 2026`
- Host OS: Ubuntu (laptop)
- Sandbox reached via `ssh <name>.sbx`, set up by `sbx setup ssh` (SSH auth
  through the local `sandboxd` socket, no port, no key — log shows
  `Authenticated to <name>.sbx (via proxy) using "none".`)

## Minimal repro (no Orca involved)

```bash
mkdir -p /tmp/probe && head -c 5000000 /dev/urandom > /tmp/probe/blob

# Channel 1 alone on a fresh master: works.
tar -czf - -C /tmp/probe . | ssh -v <name>.sbx \
  'mkdir -p /tmp/probe-test && tar -xzf - -C /tmp/probe-test'
# -> completes normally: "Transferred: sent 5007740, ... Exit status 0"

# Channel 2 reusing an existing master: hangs.
rm -f /tmp/cm
ssh -MNf -S /tmp/cm -o ControlPersist=300 <name>.sbx
ssh -S /tmp/cm <name>.sbx 'echo one'                 # channel 1 -- fine
tar -czf - -C /tmp/probe . | ssh -v -S /tmp/cm <name>.sbx \
  'mkdir -p /tmp/probe-test3 && tar -xzf - -C /tmp/probe-test3'
# -> channel opens ("Connecting to sandbox ...") then nothing further:
#    no "client_input_channel_req ... exit-status", no "Transferred:",
#    no "Exit status". ssh never returns/exits normally.
ssh -S /tmp/cm -O exit <name>.sbx
```

## Observed vs expected

- **Expected:** channel 2 completes the same way channel 1 does — data
  transferred, remote command's exit status reported, `ssh` exits 0.
- **Observed:** channel 2's `-v` trace stops dead right after
  `mux_client_request_session` / `Connecting to sandbox "<name>"…` — no
  further protocol activity is logged for that channel at all.

## Why this matters for Orca specifically

Orca's relay-deploy (`[ssh-relay] Uploading relay...`) opens one
`ControlMaster` connection and runs 3+ commands over it in sequence
(clean stale upload-stage slots → claim a slot → `tar -xzf -` the relay
bundle into it). The upload is never channel 1, so it always lands on the
broken path above, and the local `ssh` process exits 255 with no further
detail — which Orca surfaces as `system ssh relay upload failed (exit 255)`.

## What we've ruled out

- Not box contention (reproduces identically on two different, otherwise
  idle sandboxes).
- Not payload size specific to the relay bundle (reproduces with a plain
  5&nbsp;MB random blob).
- Not Orca-specific (reproduces with bare `ssh -S <control-path>`, no Orca
  process involved at all).
- Not about *whether* `ControlMaster` is used, but about **channel reuse**:
  a brand-new master's first channel is fine no matter the payload size.
