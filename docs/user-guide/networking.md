# Networking

[User guide](README.md) > Networking

**Learn by doing:** [Tutorial 6: Services and ports](tutorial-services.md).

Each VM has its own network stack. Koala checks every connection the guest
makes on the Mac side, so software in the VM cannot switch the rules off.

## The default: internet, and nothing local

Without a `network` section, a VM:

- **can** reach the internet over TCP and UDP;
- **cannot** reach your Mac (including `127.0.0.1` services), your LAN,
  private network ranges such as a VPN's, or other Koala VMs;
- publishes no ports.

![What a VM can reach: the internet by default, your Mac and LAN only with grants, other VMs never](images/networking.svg)

Internet means public addresses only. Addresses on your local networks and
VPNs are treated as local, even if they look public, and stay blocked.

To switch the internet off, add `--no-internet` when you create the VM:

```sh
koala create agent --image docker.io/library/alpine:3 --no-internet --wait
```

In a spec file, the same is:

```json
"network": {"internet": false, "allow": [], "publish": []}
```

Grants in `allow` still work when the internet is off. The VM can still
resolve the names of its granted host services.

## Reach a service on your Mac

Grant one address and specific ports. For example, a service listening on
your Mac at `127.0.0.1:8080`:

```sh
koala create agent --image docker.io/library/alpine:3 --no-internet --host-service 127.0.0.1:8080 --wait
```

In a spec file, the same is:

```json
"network": {"internet": false, "allow": [
  {"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [8080]}],
  "publish": []}
```

Inside the VM, use the name `host-1.koala.internal`:

```sh
koala exec agent -- /bin/sh -c 'wget -qO- http://host-1.koala.internal:8080/'
```

- Each distinct host address in a spec gets the next name, in order:
  `host-1.koala.internal`, `host-2.koala.internal`, and so on. `koala
  inspect --json VM` lists them under `network.aliases`.
- `address` is an IPv4 address such as `127.0.0.1`. `protocol` is `tcp` or
  `udp`. Up to 64 ports per grant.
- Only the granted ports work. Other ports on the Mac, the Mac's LAN
  address and the internet (when off) are refused.

<!-- source-only -->
This is tested end to end in the
[agent journey](../journeys.md#agent-workload-with-a-host-service-and-a-secret-w09b4-scriptstest-w09b4sh).
<!-- /source-only -->

## Reach a machine on your LAN

```json
"allow": [{"kind": "lan", "cidr": "192.168.1.20/32", "protocol": "tcp", "ports": [443]}]
```

- `cidr` is an IPv4 network written without host bits, `/8` or narrower.
  Prefer a single host (`/32`).
- Loopback and other protected ranges cannot be granted.
- LAN grants create no `host-N` name: use the address.

<!-- source-only -->LAN grants are covered by Koala's network tests, but not by a CLI journey.<!-- /source-only -->

## Reach a few hosts, and nothing else

With the internet off, a **domain grant** lets a VM reach a host by name
over **TLS** (HTTPS): a package index, a docs site, an API with no key.

```sh
koala create dev --image docker.io/library/alpine:3 --no-internet \
  --domain pypi.org --domain '*.pythonhosted.org' --wait
```

In a VM definition:

```json
"network": {"internet": false, "publish": [], "allow": [
  {"kind": "domain", "name": "pypi.org", "ports": [443]},
  {"kind": "domain", "name": "*.pythonhosted.org", "ports": [443]}
]}
```

- `--domain NAME[:PORT[,PORT...]]`: the port is 443 unless you give one.
- **TLS only:** plain HTTP is refused, even to a granted host. Koala checks
  the name a connection carries, and only TLS keeps every request on the
  connection to that name.
- `*.example.com` covers any subdomain (`a.example.com`, `a.b.example.com`),
  but not `example.com` itself. Grant both if you need both.
- **A public suffix is refused:** `*.co.uk`, `co.uk` or `*.github.io` would
  grant every site under it, so `koala create` refuses it. So is a wildcard
  with one under it: `*.amazonaws.com` covers `s3.amazonaws.com`, and so every
  customer's bucket. Grant the host itself, such as `user.github.io` or
  `bucket.s3.amazonaws.com`. Koala uses the
  [public suffix list](https://publicsuffix.org/), both its sections.
- A domain grant needs the internet off. With the internet on it would do
  nothing, so Koala refuses it.
- The plan and `koala inspect` show each one as `domain pypi.org:443/tcp`.

**What Koala checks,** in the network helper on your Mac, for every
connection:
1. **DNS:** the VM can look up only granted names. An answer that points at
   your LAN or your Mac is dropped.
2. **The address:** the VM can connect only to an address a granted name
   resolved to. A hard-coded IP address is refused.
3. **The name in the connection:** the server name the client sends at
   the start of TLS. It must be a granted name, and the one that resolved
   to this address. So another site that shares an address with a granted
   one (on a CDN, say) stays out.

**What a domain grant doesn't do:**
- **A granted service can still carry data out.** If you grant
  `github.com`, an agent can push anything it reads to any repository.
  Grant the hosts the agent needs, and no more.
- **Encrypted Client Hello** hides the real server name, so the
  connection is refused unless the provider's shared front-end name is
  granted. Most command-line tools don't use it.
- **HTTP/3 (QUIC)** is UDP and isn't granted. Clients fall back to HTTPS
  over TCP.
- **A name hidden inside TLS** (domain fronting) can't be seen. Most CDNs
  refuse it themselves.
- **Lookups are kept for 10 minutes:** a program that looks a name up
  once, then connects to it much later, is refused. Looking it up again
  works.

## Publish a port

Publishing lets programs on your Mac reach a port in the VM.

With `create` flags:

```sh
koala create box --image docker.io/library/alpine:3 --publish 8080:8080 --wait   # 127.0.0.1:8080 -> guest 8080
koala create box2 --image docker.io/library/alpine:3 --publish 0:8080 --wait     # the Mac picks a free port
koala create box3 --image docker.io/library/alpine:3 --publish 5353:53/udp --wait
```

In a spec file:

```json
"publish": [{"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 0, "guestPort": 8080}]
```

- **Ports listen on `127.0.0.1` by default:** only programs on your Mac can
  connect. `::1` listens on the IPv6 loopback.
- **To expose a port to your LAN**, name another address. With flags,
  `--publish 0.0.0.0:8080:8080` does this. In a file, the entry must also say
  `"scope": "lan"`:

  ```json
  {"protocol": "tcp", "hostAddress": "0.0.0.0", "hostPort": 8080, "guestPort": 8080, "scope": "lan"}
  ```

- `hostPort` 0 lets the Mac choose a free port. `koala inspect VM` shows
  the port actually bound, while the VM runs:

  ```text
  published  127.0.0.1:52144 -> 8080/tcp (loopback)
  ```

  While the VM is not running, the line ends with `not listening`.

- If the port is already in use on the Mac, the start fails and nothing is
  left listening.
- Publishing a port does not give the VM any outbound access.

## Change a VM's network

Network settings change only while the VM is stopped: export, edit,
`update`, start. See [change a VM](vms.md#change-a-vm-koala-update). To
revoke access immediately, stop the VM.

## After a manager restart

If the manager restarts (or crashes) while a VM runs, the VM keeps running,
and the restarted manager rebuilds its network within about 10 seconds:

- **What comes back,** with the same rules: internet access, host services,
  broker grants and published ports.
- **Connections that were open** at the time of the restart are lost, and
  apps must open new ones.
- **Published ports keep their host port.**
- **Throughout,** `exec`, `cp`, `logs` and `stats` keep working.

If the network can't be rebuilt, for example because another program took
one of the VM's host ports in the meantime:
- `koala list` shows the VM `Degraded`;
- its network stays cut off, and its published ports are closed;
- `koala stop VM --wait` then `koala start VM --wait` restores it.

## Wi-Fi, VPN and sleep

Koala follows changes to your Mac's network (Wi-Fi on or off, VPNs, route
changes) and re-checks the rules. Connections that become disallowed are
closed. Across a sleep, published ports pause and answer again after wake.
This was tested on a real Mac with route, VPN, Wi-Fi and sleep changes
([S01C3](../tasks/S01C3.md), [W09B5](../tasks/W09B5.md)).

## Not available in v0.1

- Connections between VMs, and grants naming another VM.
- Changing a running VM's network.
- IPv6 connections from the guest.
