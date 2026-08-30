# pi sandbox template

A standalone Docker Sandboxes (`sbx`) template with [`pi`](https://pi.dev)
(`@earendil-works/pi-coding-agent`) as the default agent.

This is independent of the Orca runtime in [`../orca/`](../orca/Dockerfile)
-- it doesn't touch, require, or compose with it. Docker has no official
`docker/sandbox-templates:pi` base variant, so this extends `shell` (no
agent pre-installed) and auto-launches `pi` from an interactive shell.

## Build

```console
$ docker build -t <you>/pi-sandbox-template:v1 -f template/pi/Dockerfile template/pi/
```

Use the Docker-in-Docker base if you need `dockerd` inside the sandbox:

```console
$ docker build -t <you>/pi-sandbox-template:v1 \
    --build-arg BASE_TEMPLATE=docker/sandbox-templates:shell-docker \
    -f template/pi/Dockerfile template/pi/
```

## Load or push

Locally, without a registry:

```console
$ docker image save <you>/pi-sandbox-template:v1 -o pi-template.tar
$ sbx template load pi-template.tar
$ rm pi-template.tar
```

Or push straight to a registry for teammates:

```console
$ docker build -t <you>/pi-sandbox-template:v1 -f template/pi/Dockerfile template/pi/ --push
```

## Run

The agent positional argument must be `shell`, because this template extends
the `shell` base variant:

```console
$ sbx run --template <you>/pi-sandbox-template:v1 shell [WORKSPACE]
```

`pi` launches automatically in the sandbox's entrypoint shell -- the one
`sbx run` attaches to. Quitting `pi` returns you to a plain bash prompt (it
won't relaunch on the same shell).

Any *other* shell opened into the same sandbox -- `sbx exec -it <box> --
bash`, a paired client's "open terminal" action, etc. -- stays a plain
shell automatically; the auto-launch only fires for the entrypoint's own
shell (detected by its parent being the sandbox's init process), not for
one opened separately. To skip the auto-launch on the entrypoint shell
itself too, set `PI_SANDBOX_SKIP_AUTOLAUNCH=1` before it starts (e.g.
`sbx run --template ... -e PI_SANDBOX_SKIP_AUTOLAUNCH=1 shell`).

## Update an already-running sandbox

`sbx template load`/`--push` only affects sandboxes created *after* the
reload -- an existing sandbox keeps running on whatever image it was
created from, and `sbx stop`/`sbx run` on the same name just restarts that
same container. Picking up a new template normally means recreating the
sandbox:

```console
$ sbx stop <name>
$ sbx rm <name>
$ sbx run --template <you>/pi-sandbox-template:v1 --name <name> shell
```

For a change to just `pi-autolaunch.sh` (the auto-launch logic, not the
Node/`pi` install itself), you can skip recreating and hot-patch the file
directly into the running sandbox instead -- `.bashrc` sources it fresh on
every new shell:

```console
$ sbx cp template/pi/pi-autolaunch.sh <name>:/home/agent/.pi-autolaunch.sh
```

## Credentials

Don't bake API keys into the image -- `sbx template save`/`docker build`
capture the whole filesystem, and anyone you share the template with gets
your key too. Use `sbx secret set` so the host-side proxy injects it at
request time instead:

```console
$ sbx secret set anthropic --sandbox <name> -t "$ANTHROPIC_API_KEY"
```

`pi` supports 30+ providers -- swap `anthropic` for whichever `sbx secret
set` targets your provider (known services: `anthropic`, `cursor`, `droid`,
`github`, `google`, `groq`, `mistral`, `nebius`, `openai`, `openrouter`,
`xai`), or set the raw API key env var (`ANTHROPIC_API_KEY`,
`OPENAI_API_KEY`, ...) directly with `sbx run -e VAR=value`.

### A provider not in that list -- e.g. OpenCode Go

For a provider `sbx secret set` doesn't know about, use `sbx secret
set-custom` instead -- it works standalone (no kit required): it maps an
env var + placeholder to a host, and the proxy swaps the placeholder for
the real key on outbound requests to that host, so the real key still
never enters the sandbox. Per
[pi's provider table](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/providers.md),
both OpenCode Zen and OpenCode Go read the same `OPENCODE_API_KEY`
env var (they differ by the `opencode/<model>` vs `opencode-go/<model>`
model id you pick in `pi`):

```console
$ sbx secret set-custom --host opencode.ai --env OPENCODE_API_KEY --value "$OPENCODE_GO_API_KEY"
$ sbx policy allow network opencode.ai
```

Then in `pi`, select a Go-tier model, e.g. `/model opencode-go/kimi-k3`.

## Network policy

Allow the API host(s) for whichever provider(s) `pi` talks to, e.g.:

```console
$ sbx policy allow network api.anthropic.com
```

`pi.dev` (install/update) and `registry.npmjs.org` (npm-based updates) cover
pi's own infrastructure. Beyond that, only allow the host(s) for the
provider(s) you actually use -- verified against
[pi's provider source](https://github.com/earendil-works/pi/tree/main/packages/ai/src/providers):

| Provider | Host(s) |
| --- | --- |
| Anthropic (API key) | `api.anthropic.com` |
| Anthropic (Claude Pro/Max subscription login) | + `claude.ai`, `platform.claude.com` |
| OpenAI (API key) | `api.openai.com` |
| OpenAI Codex (ChatGPT Plus/Pro subscription) | `chatgpt.com`, `auth.openai.com`, `api.openai.com` |
| GitHub Copilot | `github.com`, `api.individual.githubcopilot.com` |
| xAI (API key) | `api.x.ai` |
| xAI (X subscription login) | + `auth.x.ai` |
| OpenRouter | `openrouter.ai` |
| Google Gemini | `generativelanguage.googleapis.com` |
| Mistral | `api.mistral.ai` |
| Groq | `api.groq.com` |
| OpenCode Zen/Go | `opencode.ai` |
| DeepSeek | `api.deepseek.com` |
| Cerebras | `api.cerebras.ai` |
| Together AI | `api.together.ai` |
| Fireworks | `api.fireworks.ai` |
| NVIDIA NIM | `integrate.api.nvidia.com` |

For a provider not listed here, watch `sbx policy log` while using it and
allow whatever host gets blocked -- pi supports 30+ providers and the rest
weren't individually verified against source for this table.
