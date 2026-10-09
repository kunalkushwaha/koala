# Example: an agent VM with no credentials inside

This example shows how an agent can run in a Koala VM while its API credential
stays on your Mac. The VM gets no secret, no shared folder and no internet. It
reaches one host service, a small broker, which adds the credential on the host
and returns only a filtered result.

The pattern is described in [design.md](../design.md#agents-with-no-credentials-inside-the-vm).
The code is `koala-broker-example` (`Sources/KoalaBrokerExample`), and real-VM
evidence is in [S03A](../tasks/S03A.md) and [S03B](../tasks/S03B.md).

> **What this is, and is not.**
> - The broker is separate host software that you run and trust. It is not part
>   of Koala, is not in the release, and Koala does not start or manage it.
> - It is fixed to one demonstration protocol: two operations (`complete` and
>   `count`) against one upstream on a Unix socket. It is a reference for the
>   pattern, not a provider adapter or a general broker.
> - It does not make arbitrary agents, or agents that insist on holding real
>   credentials, safe. A guest can still use every operation its endpoint
>   allows, and results may themselves be sensitive.
> - A loopback endpoint does not authenticate the macOS user, so any process on
>   this Mac, including another user's, can connect to it. If you need
>   isolation between users, use private IPC or a host-side authentication
>   adapter instead.
> - A Koala-managed broker framework, provider adapters and direct GPU access
>   are deferred beyond v0.1.

## How it fits together

```text
host app ──(published 127.0.0.1 port)──▶ agent VM ──(host-service grant)──▶ broker endpoint
                                          secrets: []                        (one per VM)
                                          internet: off                          │ adds the Keychain
                                          shares: none                           ▼ credential here
                                                                              upstream API
```

- **One endpoint per VM.** Each VM gets its own broker listener on
  `127.0.0.1:PORT`. The listener, not anything in the request, decides which
  VM is calling and what it may do. Requests that name a VM, run, URL, header,
  model or provider are refused.
- **The credential stays on the host.** The broker reads it from the Keychain
  and adds it only to its own request to the upstream. It refuses any upstream
  response that echoes the credential (raw, base64 or hex). Guests get a fixed
  result shape, with no upstream headers.
- **Limits per endpoint:** request and response size (64 KiB), 4 calls in
  flight plus 8 queued, a 5 s request deadline, an 8 s upstream deadline, a
  rate limit and a token budget. Redirects are never followed.
- **Revocation.** Edit the config and send `SIGHUP`. A removed or changed
  endpoint stops accepting requests, its in-flight calls end with
  `503 revoked`, and its listener closes. `SIGTERM` revokes everything.
- **Audit.** One JSON line per request or revocation, with metadata only: no
  request or response content.

## Running it

1. **Store the credential** in your login keychain, trusted only to the broker
   binary:

   ```sh
   security add-generic-password -s my.broker -a default -w \
     -T /path/to/koala-broker-example
   ```

   `-w` with no value prompts for it, so it stays out of your shell history.

2. **Write a config** with mode `0600`, owned by you. Unknown fields are
   refused.

   ```json
   {"version": 1,
    "upstreamSocket": "/Users/me/.broker/upstream.sock",
    "credential": {"service": "my.broker", "account": "default"},
    "auditLog": "/Users/me/.broker/audit.jsonl",
    "endpoints": [{"name": "vm-agent", "vm": "agent", "run": "main", "port": 47001,
                   "operations": ["complete"], "ratePerMinute": 60, "tokenBudget": 100000}]}
   ```

3. **Start the broker:** `koala-broker-example /Users/me/.broker/config.json`.

4. **Give the VM exactly one grant**, to its own endpoint, with no secrets and
   the internet off:

   ```json
   "network": {"internet": false,
               "allow": [{"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [47001]}],
               "publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}]},
   "shares": [], "secrets": []
   ```

5. **From inside the VM**, call `http://host-1.koala.internal:47001/v1/invoke`
   with `POST`, `Content-Type: application/json`, a `Content-Length`, and the
   body `{"version": 1, "operation": "complete", "input": {"prompt": "…"}}`.

6. **From the host**, send tasks to the agent only through its published
   loopback port. The host app never needs Koala's manager socket.

## What the tests showed

On real lean VMs ([S03B](../tasks/S03B.md)):
- the agent completed upstream calls with `secrets: []`, no shares and the
  internet off;
- the credential appeared only on the broker's upstream connection. It was
  not in the agent's own network capture, the VM disks, logs, environment or
  results;
- forged identity fields, the other VM's endpoint or operation, the gateway,
  ungranted host ports, other VMs and the internet were all refused;
- revocation, a broker restart, a manager restart and an exhausted budget
  each behaved as described above.
