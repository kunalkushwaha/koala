# Keys on your Mac (the broker)

[User guide](README.md) > Keys on your Mac (the broker)

> **Not in `0.1.0-preview.5`.** The broker is built and tested, and arrives in
> a later preview release.

An AI agent usually needs an API key: for a model provider, GitHub or a cloud
service. A [secret](secrets.md) puts that key inside the VM, where anything
running there can read it and send it anywhere. With the **broker**, the key
stays on your Mac.

- The VM gets a **broker grant** instead of the key.
- Requests go to the broker on your Mac, which adds the key and sends them to
  the one service you allowed.
- A broker **policy** decides which requests are allowed, and how many.

A compromised agent can still use the access you granted, within your
limits, but it can't steal the key.

## How it fits together

- **`koala-broker`** runs on your Mac in the macOS App Sandbox. The Koala
  manager starts it when a VM first needs it. It has no listening port: each
  VM reaches it only through its own private channel.
- **A credential** is a key the broker stores in your login keychain. It
  never enters a VM. See `koala credential`.
- **A policy** is a JSON file. It names one service, which credential to add,
  the allowed requests, and limits. See `koala policy`.
- **A broker grant** in a VM's spec names a policy. Inside the VM the
  service is `http://NAME.broker.koala.internal/`. The traffic stays on your
  Mac, so plain HTTP is fine, and it works with `"internet": false`.

## Set it up

1. **Store the key for the broker.** It is read from a prompt, or from stdin,
   and never accepted as an argument:

   ```sh
   koala credential set openai-main
   ```

2. **Write a policy.** Start from a template in
   `share/koala/broker-templates/` in your Koala installation
   (`openai-compatible.json` or `anthropic.json`). Set its `name`,
   `upstream.origin` and `auth.credential`, and keep only the requests your
   agent needs:

   ```json
   {"version": 1, "name": "openai-main",
    "upstream": {"origin": "https://api.openai.com"},
    "auth": {"scheme": "bearer", "credential": "openai-main"},
    "rules": [{"method": "POST", "path": "/v1/chat/completions"},
              {"method": "GET", "path": "/v1/models"}],
    "requestHeaders": ["content-type", "accept"],
    "responseHeaders": ["content-type", "x-request-id"],
    "body": {"maxKiB": 4096, "contentTypes": ["application/json"]},
    "perVM": {"requestsPerMinute": 60, "concurrency": 4, "responseMiB": 64,
              "timeoutSeconds": 600, "idleSeconds": 120},
    "guestEnvironment": {"OPENAI_BASE_URL": "http://{grant}.broker.koala.internal/v1",
                         "OPENAI_API_KEY": "koala-brokered"}}
   ```

   ```sh
   koala policy validate -f openai-main.json
   koala policy add -f openai-main.json
   ```

3. **Grant it to the VM**, with no secrets and, if the agent needs nothing
   else, no internet:

   ```json
   "network": {"internet": false,
               "allow": [{"kind": "broker", "name": "openai", "policy": "openai-main"}],
               "publish": []},
   "secrets": []
   ```

4. **Use it from the VM.** The policy's `guestEnvironment` is set for every
   process in the VM, so OpenAI-compatible SDKs and agents that read
   `OPENAI_BASE_URL` work unchanged. The placeholder key is not secret:

   ```sh
   koala exec agent -- sh -c 'echo $OPENAI_BASE_URL'
   ```

Some agents also need their own settings. For a complete example, see
[Example: run the Hermes agent](example-hermes.md).

## What a policy controls

- **One service,** in `upstream.origin`. HTTPS only, except `http://` to a
  model server on your own Mac (`127.0.0.1`, `localhost`). The broker never
  follows redirects.
- **The key,** in `auth`: `bearer`, a named `header` (such as `x-api-key`),
  `basic`, or a `query` parameter, plus the credential's name.
- **Requests:**
  - `rules` lists the allowed method and path pairs. A `{name}` segment can
    be limited to listed values with `params`, and `query` lists the allowed
    query parameters. Everything else is refused.
  - `requestHeaders` lists the headers passed through. `Authorization`,
    cookies and forwarding headers never pass.
  - `body` limits the size and content types. `fieldAllow` can pin
    top-level JSON fields, for example the `model`, to listed values.
- **Responses:** only `responseHeaders` come back. A response that contains
  the key (as is, base64 or hex) is refused, including partway through a
  stream.
- **Limits** per VM, in `perVM`: requests per minute, concurrent requests,
  response size, and total and idle time. A grant can set lower `limits`,
  never higher.
- **Environment** for the VM, in `guestEnvironment`. `{grant}` is replaced by
  the grant's name.

## Day to day

```sh
koala policy list                 # policies, and whether they are disabled
koala policy status               # per-VM request counts (no content)
koala policy disable openai-main  # stop it at once; in-flight requests are cancelled
koala policy enable openai-main
koala policy add -f openai-main.json   # replace; applies at once
koala policy rm openai-main            # VMs lose access at once; their next start fails
koala credential rm openai-main
```

- **A disable holds** until you enable the policy again, including across
  manager and broker restarts.
- **A VM whose grant names a missing or disabled policy** doesn't start, and
  fails with `GRANT_REQUIRED`.
- **If the broker stops unexpectedly,** the manager restarts it. Running VMs
  keep their grants and don't need a restart, though requests during those
  few seconds fail.
- **The broker keeps an audit log** with metadata only: which VM, which
  rule, the status and timings, never request or response content.

## Limits and good practice

- **Grant the least you can:** only the paths the agent needs, with a pinned
  `model`, and low limits.
- **The broker protects the key, not the work.** Anything the agent sends in
  an allowed request reaches the service, and anything the service returns
  reaches the agent.
- **Another process on your Mac can't use a VM's channel,** because there is
  no port to connect to. Policies and keys belong to your macOS user.
- **After you upgrade Koala,** macOS may ask once whether the new
  `koala-broker` may use its keychain items. Allow it.
- **The app must let you set its API address**, as most AI SDKs and agents
  do (for example with `OPENAI_BASE_URL`). An app that insists on holding a
  real key can only use a [secret](secrets.md).
