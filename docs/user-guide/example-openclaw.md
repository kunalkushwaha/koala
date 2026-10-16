# Example: run OpenClaw

[User guide](README.md) > Example: run OpenClaw

> **Not tested on Koala.** This page is written from OpenClaw's own
> documentation and its image, as of 2026-10-16
> (`ghcr.io/openclaw/openclaw:latest`, OpenClaw 2026.10.4). It has not been
> run on Koala. Expect to adjust it: see
> [What may need changing](#what-may-need-changing).
>
> **Not in 0.1.0-preview.8.** It uses [VM templates](templates.md), which
> come with the next release.

[OpenClaw](https://openclaw.ai) is a personal AI assistant. Its gateway
connects a model to chat apps and runs tools. This page runs the gateway
in a Koala service VM:
- with no internet access;
- with its model key on your Mac, reached through the [broker](broker.md);
- with its state on a volume;
- with its Control UI on your Mac's `127.0.0.1`.

The agent's tools run inside the VM, so they reach only what the VM is
granted.

## What OpenClaw's image needs

From [OpenClaw's Docker guide](https://docs.openclaw.ai/install/docker) and
its image:

- **The image** is `ghcr.io/openclaw/openclaw`, for `linux/arm64` too. It
  runs OpenClaw as the user `node` (uid 1000), from `/app`.
- **Everything it keeps** is in `/home/node/.openclaw`: its configuration
  (`openclaw.json`), sessions, memory, installed skills and credentials. It
  must persist as a directory, so it goes on a volume. A new volume may not
  be writable by `node`, so the VM starts as root, gives that directory to
  `node`, then runs OpenClaw's own entrypoint as `node`.
- **The gateway refuses to start** until its configuration sets
  `gateway.mode` to `local`. To be reached through a published port, it
  must listen on the VM's network (`--bind lan`), and then it requires a
  token. The template writes a first `openclaw.json` if there is none, as
  OpenClaw's Kubernetes example does, and passes the token from a Koala
  [secret](secrets.md) as `OPENCLAW_GATEWAY_TOKEN`.
- **The model** is reached as a
  [custom provider](https://docs.openclaw.ai/concepts/model-providers/custom-providers):
  an OpenAI-compatible `baseUrl`, here the broker.

## 1. Make a gateway token

The Control UI asks for this token. Koala gives it to the VM, and never
shows it again, so keep a copy, for example in your password manager:

```sh
TOKEN=$(openssl rand -hex 24)
echo "$TOKEN"
printf '%s' "$TOKEN" | koala secret set claw-gateway-token --value-stdin
```

The template expects the secret `VM-gateway-token`, here for a VM named
`claw`.

## 2. Save the template

Save this as `openclaw.json`:

```json
{"format": 1, "name": "openclaw", "version": 1,
 "description": "The OpenClaw gateway, with its model key on your Mac and no internet (not tested on Koala)",
 "parameters": {
   "model": {"description": "The model's name at your provider", "default": "gpt-4.1-mini"},
   "origin": {"description": "Your provider, if not OpenAI: one with the same API under /v1",
              "default": "https://api.openai.com"},
   "credential": {"description": "The stored key to use; koala asks for it if it is missing",
                  "default": "{{vm}}-openai"},
   "token-secret": {"description": "The Koala secret with the gateway's token", "default": "{{vm}}-gateway-token"},
   "image": {"description": "The OpenClaw image", "default": "ghcr.io/openclaw/openclaw:latest"},
   "port": {"description": "The port on your Mac for the Control UI", "type": "integer", "default": 18789}},
 "policies": [{"name": "{{vm}}-openai", "template": "openai", "credential": "{{credential}}",
               "origin": "{{origin}}", "models": ["{{model}}"]}],
 "volumes": [{"name": "{{vm}}-state", "size": "4GiB"}],
 "vm": {"mode": "service", "profile": "lean",
        "image": {"kind": "oci", "reference": "{{image}}", "platform": "linux/arm64"},
        "resources": {"vcpus": 2, "memoryMiB": 2048, "diskMiB": 8192},
        "process": {"user": "root", "workingDirectory": "/app", "entrypoint": ["/bin/sh"],
                    "arguments": ["-c", "set -e; chown node:node /home/node/.openclaw; [ -s \"$OPENCLAW_CONFIG_PATH\" ] || setpriv --reuid=node --regid=node --init-groups -- node -e 'require(\"fs\").writeFileSync(process.env.OPENCLAW_CONFIG_PATH, process.env.KOALA_OPENCLAW_CONFIG + \"\\n\")'; exec setpriv --reuid=node --regid=node --init-groups -- tini -s -- node /app/docker-entrypoint.mjs node dist/index.js gateway --bind lan --port 18789"],
                    "environment": {
                      "HOME": "/home/node",
                      "OPENCLAW_STATE_DIR": "/home/node/.openclaw",
                      "OPENCLAW_CONFIG_PATH": "/home/node/.openclaw/openclaw.json",
                      "OPENCLAW_DISABLE_BONJOUR": "1",
                      "KOALA_OPENCLAW_CONFIG": "{\"gateway\": {\"mode\": \"local\", \"bind\": \"lan\", \"port\": 18789, \"auth\": {\"mode\": \"token\"}, \"controlUi\": {\"allowedOrigins\": [\"http://127.0.0.1:{{port}}\", \"http://localhost:{{port}}\"]}}, \"models\": {\"mode\": \"merge\", \"providers\": {\"koala\": {\"baseUrl\": \"http://openai.broker.koala.internal/v1\", \"apiKey\": \"koala-brokered\", \"api\": \"openai-completions\", \"models\": [{\"id\": \"{{model}}\", \"name\": \"{{model}}\", \"input\": [\"text\"], \"contextWindow\": 128000, \"maxTokens\": 8192}]}}}, \"agents\": {\"defaults\": {\"model\": {\"primary\": \"koala/{{model}}\"}}}}"}},
        "network": {"internet": false,
                    "allow": [{"kind": "broker", "name": "openai", "policy": "{{vm}}-openai"}],
                    "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": "{{port}}",
                                 "guestPort": 18789}]},
        "volumes": [{"name": "{{vm}}-state", "destination": "/home/node/.openclaw", "readOnly": false}],
        "secrets": [{"name": "{{token-secret}}", "mode": "environment", "variable": "OPENCLAW_GATEWAY_TOKEN"}]},
 "setup": {"ready": {"command": ["node", "-e", "fetch('http://127.0.0.1:18789/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"],
                     "timeoutSeconds": 600}},
 "notes": ["The Control UI: http://127.0.0.1:{{port}} (sign in with your gateway token)",
           "Approve your browser: koala exec --user node {{vm}} -- openclaw devices list, then devices approve ID",
           "The gateway's output: koala logs {{vm}}",
           "This template is not tested on Koala; see the OpenClaw example in the Koala user guide if a step fails."]}
```

The first `openclaw.json` the VM writes, shown readably:

```json5
{gateway: {mode: "local", bind: "lan", port: 18789, auth: {mode: "token"},
           controlUi: {allowedOrigins: ["http://127.0.0.1:18789", "http://localhost:18789"]}},
 models: {mode: "merge",
          providers: {koala: {baseUrl: "http://openai.broker.koala.internal/v1", apiKey: "koala-brokered",
                              api: "openai-completions",
                              models: [{id: "gpt-4.1-mini", name: "gpt-4.1-mini", input: ["text"],
                                        contextWindow: 128000, maxTokens: 8192}]}}},
 agents: {defaults: {model: {primary: "koala/gpt-4.1-mini"}}}}
```

- **`koala-brokered`** is a placeholder, not a key: the broker replaces it.
- **The token** is not in the file: `auth.mode: "token"` uses
  `OPENCLAW_GATEWAY_TOKEN`.
- **Once written,** the file is OpenClaw's: later starts leave it as it is,
  and OpenClaw's own commands change it.

## 3. Create the VM

See what the template makes, then make it:

```sh
koala template inspect ./openclaw.json
koala create claw --template ./openclaw.json --set model=gpt-4.1-mini
```

- **It shows the plan and asks** before it changes anything. It asks for
  your model provider's API key, which stays on your Mac.
- **It creates and starts the VM,** then waits until the gateway's
  `/healthz` answers. The first start downloads the image, about 1.3 GB.
- **The VM reaches** only the broker grant: not the internet, your Mac or
  your LAN. The plan lists all of this.
- **Another model or OpenAI-compatible provider:** use `--set model=…` and
  `--set origin=…`, as for [Hermes](example-hermes.md).

## 4. Open the Control UI

Open `http://127.0.0.1:18789` and sign in with the token from step 1.

OpenClaw treats a browser that arrives through a published port as remote,
so it asks for the device to be approved. Approve it from the VM:

```sh
koala exec --user node claw -- openclaw devices list
koala exec --user node claw -- openclaw devices approve REQUEST_ID
```

`--user node` runs OpenClaw's command as the user that owns its state.

## Chat apps

OpenClaw's chat channels, such as Telegram, Discord and Slack, connect to
their services directly, so the VM needs internet access and the channel's
own token. To give it those:

1. Store the channel's token as a secret, for example
   `koala secret set claw-telegram-token`.
2. Stop the VM, and run `koala edit claw`:
   - set `"internet"` to `true`, and keep the broker grant if the model
     should still use it;
   - add the token to `"secrets"`, for Telegram's default account as
     `{"name": "claw-telegram-token", "mode": "environment", "variable":
     "TELEGRAM_BOT_TOKEN"}`.
3. Start the VM, and set the channel up as
   [OpenClaw's channel pages](https://docs.openclaw.ai/gateway/config-channels)
   describe.

With internet on, the agent can send anything it reads anywhere.

## What may need changing

Nothing on this page has run on Koala. These are the parts most likely to
need work, and where to look:

| Part | What to check |
| --- | --- |
| The start: `setpriv`, `tini` and `/app/docker-entrypoint.mjs`, from the image as documented | `koala logs claw`. If the gateway exits at once, the VM stops; `koala inspect claw` says why. |
| The volume's owner | If OpenClaw can't write `/home/node/.openclaw`, check with `koala exec claw -- ls -ld /home/node/.openclaw`. |
| The configuration keys, from OpenClaw's configuration reference for 2026.10 | `koala logs claw` shows OpenClaw's own errors. An invalid configuration exits with code 78. |
| Requests to the model | The `openai` policy allows chat completions and the model list for the one model. If OpenClaw asks for more, the broker refuses with `"source":"koala-broker"`. `koala policy status` shows the counts, and `koala policy inspect claw-openai` what is allowed. |
| The devices commands | They may need the gateway token: add `--token TOKEN`. |
| The model entry's `contextWindow` and `maxTokens` | They are the model's limits, written for `gpt-4.1-mini`; change them for another model. |
| `ready` | It uses Node's `fetch` inside the VM. If OpenClaw is slow to start, raise `timeoutSeconds`. |

If you get it working, the changes you needed are worth reporting, so that
a tested template can follow.

## Keys and what the agent can reach

- **With the broker,** the model key never enters the VM. OpenClaw can use
  it only for the requests the policy allows, within its limits.
- **The gateway token** is in the VM, as `OPENCLAW_GATEWAY_TOKEN`. Anyone
  with it can use the Control UI, which is published on `127.0.0.1` only.
- **Everything OpenClaw keeps** stays on the `claw-state` volume, and
  remains after the VM is deleted, including any OAuth tokens it stores.
  `koala volume rm claw-state` removes it.
- Leave OpenClaw's own sandbox off: it needs Docker, which a lean VM does
  not have. The VM is the sandbox.

Sources: OpenClaw's [Docker install](https://docs.openclaw.ai/install/docker),
[gateway](https://docs.openclaw.ai/cli/gateway/running),
[gateway configuration](https://docs.openclaw.ai/gateway/config-gateway),
[custom providers](https://docs.openclaw.ai/concepts/model-providers/custom-providers),
[network exposure](https://docs.openclaw.ai/gateway/security/network-exposure)
and [VM runtime](https://docs.openclaw.ai/install/docker-vm-runtime) pages,
and the [Dockerfile](https://github.com/openclaw/openclaw/blob/main/Dockerfile)
and [Kubernetes manifests](https://github.com/openclaw/openclaw/tree/main/scripts/k8s/manifests)
in its repository.
