# Architecture diagrams

These diagrams describe v0.1 as built. Each claim is traced to the code or a
Complete task record in [D01](../tasks/D01.md).

- `architecture.svg`: standalone overview suitable for opening in a browser or design tool.
- `architecture.png`: raster export of the same overview.
- `architecture.mmd`: detailed process/component Mermaid diagram.
- `lifecycle.mmd`: VM lifecycle, normal path.
- `lifecycle-recovery.mmd`: VM lifecycle, failures, recovery and job cleanup.
- `startup.mmd`: start sequence, from the request to a ready guest.
- `exec-attach.mmd`: execution creation, attach/reconnect, cancellation and result.
- `full-exec.mmd`: full-profile execution through the guest broker into systemd's namespaces.
- `network-policy.mmd`: host-side policy enforcement in the network helper.
- `host-broker.mmd`: the developer host-service pattern, with credentials kept on the host.

The Mermaid definitions are maintained in [the design](../design.md). Each block
there follows a `<!-- diagram: NAME.mmd -->` marker naming its file here.

- `python3 docs/diagrams/render_architecture.py` re-extracts the `.mmd` files
  from the design and rebuilds `architecture.svg`.
- `python3 docs/diagrams/render_architecture.py --check` writes nothing and
  exits 1 if any `.mmd` file, marker or the SVG has drifted.
- `--svg-only` rebuilds only the SVG.

The SVG is a simplified overview of the same architecture; the detailed Mermaid
diagram shows additional resource connections.

The PNG is not checked by the script. Re-export it after changing the SVG, with
built-in macOS tools:

```sh
sips -s format png -Z 1800 docs/diagrams/architecture.svg --out docs/diagrams/architecture.png
```

## Security walkthrough

How a VM is started and confined, in startup order, for the README's
"How a VM is confined" section. These files are maintained by hand and are
not covered by the render scripts.

- `koala-security.html`: the animated walkthrough. Self-contained (no network
  requests); open it in a browser. It plays once, and the arrow keys step
  through it. Each step follows the [startup sequence](../design.md#startup-sequence).
- `koala-security.svg`: the settled frame of the same diagram as a standalone
  SVG, with the stylesheet embedded; the README embeds it.
- `koala-security.png`: raster export of the SVG, 1800 px wide. The SVG uses
  CSS variables, which `sips` does not apply, so export it with a browser
  screenshot instead.

## User guide diagrams

`render_user_guide.py` draws the user guide's SVG diagrams into
`docs/user-guide/images/` ([D05](../tasks/D05.md)): `overview.svg`,
`profiles.svg`, `vm-states.svg`, `networking.svg` and `storage.svg`.

- `python3 docs/diagrams/render_user_guide.py` writes them.
- `python3 docs/diagrams/render_user_guide.py --check` exits 1 if any has
  drifted from the renderer.

These files are design artifacts, not runtime components.

## Linux host diagrams

`render_linux.py` draws the Linux host's diagrams ([L09I](../tasks/L09I.md)),
in the user guide's style (it reuses `render_user_guide.py`'s canvas):

- `linux-architecture.svg`: the processes on a Linux host, and each VM's
  namespaces ([linux-host.md](../linux-host.md#as-built-2026-10-24)).
- `linux-confinement.svg`: what confines each process.
- `../user-guide/images/linux-networking.svg`: a VM's network path.
- `../user-guide/images/linux-install.svg`: the package, then each user's
  install.

- `python3 docs/diagrams/render_linux.py` writes them.
- `python3 docs/diagrams/render_linux.py --check` exits 1 if any has drifted.

## The website's animated diagrams (D17)

`site/` holds the sources of the four scenes on the website's home page,
made with the animated-diagrams kit:
- `site-two-hosts.html`
- `site-template.html`
- `site-broker.html`
- `site-tested.html`

Each is a kit template with Koala's content. To change one, edit its source,
then build the paste-in fragment with the kit and replace the copy in
`homebrew-koala`'s `src/diagrams/`:

```sh
node <kit>/scripts/build.mjs docs/diagrams/site/NAME.html --fragment -o OUT/NAME.html
node <kit>/scripts/verify.mjs OUT-STANDALONE.html --shots SHOTS   # then read the screenshots
```

Every label must still match the guide, as [D17](../tasks/D17.md) records.

