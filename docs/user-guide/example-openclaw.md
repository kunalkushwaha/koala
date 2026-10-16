# Example: run OpenClaw

[User guide](README.md) > Example: run OpenClaw

> **Not tested on Koala.** This page is written from OpenClaw's own
> documentation and its image, as of 2026-10-16
> (`ghcr.io/openclaw/openclaw:latest`, OpenClaw 2026.10.4). It has not been
> run on Koala. Expect to adjust it: see
> [What may need changing](#what-may-need-changing).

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
  (`openclaw.json`), sessions, memory, installed skills and credentials.
  - It must persist as a directory, so it goes on a volume.
  - A new volume may not be writable by `node`. So the VM starts as root,
    gives that directory to `node`, then runs OpenClaw's own entrypoint as
    `node`.
- **The gateway refuses to start** until its configuration sets
  `gateway.mode` to `local`.
  - To be reached through a published port, it must listen on the VM's
    network (`--bind lan`), and then it requires a token.
  - The VM writes a first `openclaw.json` from your file if there is none,
    as OpenClaw's Kubernetes example does.
  - The token comes from a Koala [secret](secrets.md), as
    `OPENCLAW_GATEWAY_TOKEN`.
- **The model** is reached as a
  [custom provider](https://docs.openclaw.ai/concepts/model-providers/custom-providers):
  an OpenAI-compatible `baseUrl`, here the broker.

## 1. Store the model key on your Mac

```sh
koala policy create claw-openai --template openai --model gpt-4.1-mini
```

It asks for your model provider's API key, which stays on your Mac. For
another OpenAI-compatible provider, add `--origin`, as on the
[Hermes page](example-hermes.md#store-the-model-key-on-your-mac).

## 2. Make a gateway token

The Control UI asks for this token. Koala gives it to the VM, and never
shows it again, so keep a copy, for example in your password manager:

```sh
TOKEN=$(openssl rand -hex 24)
echo "$TOKEN"
printf '%s' "$TOKEN" | koala secret set claw-gateway-token --value-stdin
```

## 3. Write OpenClaw's first configuration

Save this as `openclaw-config.json`. It is OpenClaw's own configuration,
not Koala's:

```json
{"gateway": {"mode": "local", "bind": "lan", "port": 18789, "auth": {"mode": "token"},
             "controlUi": {"allowedOrigins": ["http://127.0.0.1:18789", "http://localhost:18789"]}},
 "models": {"mode": "merge",
            "providers": {"koala": {"baseUrl": "http://openai.broker.koala.internal/v1",
                                    "apiKey": "koala-brokered", "api": "openai-completions",
                                    "models": [{"id": "gpt-4.1-mini", "name": "gpt-4.1-mini", "input": ["text"],
                                                "contextWindow": 128000, "maxTokens": 8192}]}}},
 "agents": {"defaults": {"model": {"primary": "koala/gpt-4.1-mini"}}}}
```

- **The model** is the one the policy allows. For another model, change
  `id`, `name` and `primary`, and the model's limits (`contextWindow` and
  `maxTokens`).
- **`koala-brokered`** is a placeholder, not a key: the broker replaces it.
- **The token** is not in the file: `auth.mode: "token"` uses
  `OPENCLAW_GATEWAY_TOKEN`.
- **`allowedOrigins`** names the address of the Control UI on your Mac. If
  you publish another port than 18789, change it here too.

The VM copies this into `openclaw.json` on its first start only. After
that, the file is OpenClaw's, and OpenClaw's own commands change it.

## 4. Create the VM

```sh
koala volume create claw-state --size 4GiB --wait
koala create claw --image ghcr.io/openclaw/openclaw:latest --mode service \
  --cpus 2 --memory 2048 --disk 8192 --user root --workdir /app --entrypoint /bin/sh \
  --env HOME=/home/node --env OPENCLAW_STATE_DIR=/home/node/.openclaw \
  --env OPENCLAW_CONFIG_PATH=/home/node/.openclaw/openclaw.json --env OPENCLAW_DISABLE_BONJOUR=1 \
  --env "KOALA_OPENCLAW_CONFIG=$(cat openclaw-config.json)" \
  --no-internet --broker openai=claw-openai --publish 18789:18789 \
  --volume claw-state:/home/node/.openclaw --secret-env claw-gateway-token=OPENCLAW_GATEWAY_TOKEN \
  --wait -- -c 'set -e; chown node:node /home/node/.openclaw; if [ ! -s "$OPENCLAW_CONFIG_PATH" ]; then printf "%s\n" "$KOALA_OPENCLAW_CONFIG" > "$OPENCLAW_CONFIG_PATH"; chown node:node "$OPENCLAW_CONFIG_PATH"; chmod 600 "$OPENCLAW_CONFIG_PATH"; fi; exec setpriv --reuid=node --regid=node --init-groups -- tini -s -- node /app/docker-entrypoint.mjs node dist/index.js gateway --bind lan --port 18789'
koala start claw --wait
```

- **`koala create` prints what the VM can reach** before it creates it:
  only the broker grant, the published port, the volume and the secret.
  Not the internet, your Mac or your LAN.
- **The command after `--`** runs as root:
  1. It gives the volume to `node`.
  2. It writes the first `openclaw.json` from your file.
  3. As `node`, it runs OpenClaw's own entrypoint with the gateway on the
     VM's network.
- **The first start downloads the image,** about 1.3 GB.

Check the gateway from your Mac:

```sh
curl -s http://127.0.0.1:18789/healthz
```

## 5. Open the Control UI

Open `http://127.0.0.1:18789` and sign in with the token from step 2.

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
| The configuration keys, from OpenClaw's configuration reference for 2026.10 | `koala logs claw` shows OpenClaw's own errors. An invalid configuration exits with code 78. To start again from your file, remove the VM and the volume, and recreate them. |
| Requests to the model | The `openai` policy allows chat completions and the model list for the one model. If OpenClaw asks for more, the broker refuses with `"source":"koala-broker"`. `koala policy status` shows the counts, and `koala policy inspect claw-openai` what is allowed. |
| The devices commands | They may need the gateway token: add `--token TOKEN`. |

If you get it working, the changes you needed are worth reporting. They
let a tested built-in template follow, so that OpenClaw becomes `koala
create claw --template openclaw`, as [Hermes](templates.md) is.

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
