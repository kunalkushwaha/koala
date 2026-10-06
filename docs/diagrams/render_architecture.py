"""Render the architecture overview SVG and keep the Mermaid sources in sync.

This is documentation tooling, not Koala runtime implementation; it uses no
third-party packages. Run from any directory:

  python3 docs/diagrams/render_architecture.py             # extract + render
  python3 docs/diagrams/render_architecture.py --check     # verify, write nothing
  python3 docs/diagrams/render_architecture.py --svg-only  # render the SVG only

docs/design.md is the source of the Mermaid diagrams. Each ```mermaid block
must directly follow a marker line naming its file in this directory:

  <!-- diagram: lifecycle.mmd -->

The default mode writes every marked block to its .mmd file and renders
architecture.svg. --check exits 1, listing every difference, when a block is
unmarked, a marker names an unknown file, a .mmd file differs from its block,
or architecture.svg differs from what this script renders. architecture.png
is a separate export (see README.md) and is not checked.
"""
from html import escape
from pathlib import Path
import math
import re
import sys

HERE = Path(__file__).resolve().parent
DESIGN = HERE.parent / "design.md"
SVG = HERE / "architecture.svg"
# design.md order; every name appears exactly once.
NAMES = [
    "architecture.mmd", "lifecycle.mmd", "lifecycle-recovery.mmd", "startup.mmd",
    "exec-attach.mmd", "full-exec.mmd", "network-policy.mmd", "host-broker.mmd",
]
FENCE = re.compile(r"^```mermaid\n(.*?)\n```$", re.S | re.M)
MARKED = re.compile(r"^<!-- diagram: ([a-z0-9-]+\.mmd) -->\n```mermaid\n(.*?)\n```$", re.S | re.M)


def extract(design_text):
    """Return ([(name, source)], [problems]) for the marked Mermaid blocks."""
    problems = []
    blocks = MARKED.findall(design_text)
    fences = FENCE.findall(design_text)
    if len(fences) != len(blocks):
        problems.append(f"design.md has {len(fences)} mermaid blocks but {len(blocks)} diagram markers")
    names = [name for name, _ in blocks]
    if names != NAMES:
        problems.append(f"design.md diagram markers {names} do not match {NAMES}")
    return blocks, problems


def render_svg():
    parts = ['''<svg xmlns="http://www.w3.org/2000/svg" width="1500" height="1300" viewBox="0 0 1500 1300" role="img" aria-labelledby="title desc">
<title id="title">Koala architecture</title>
<desc id="desc">The koala CLI talks to a per-user koala-manager, run by a launchd LaunchAgent, over a private Unix socket. The manager keeps state, pulls images through a sandboxed extractor, reads secrets and registry logins from the login keychain, and spawns, for each running VM, a sandboxed Swift worker and a dedicated Go network helper. The worker runs an ARM64 Linux guest; full-profile executions run through a guest broker in systemd's namespaces. Guest traffic leaves only through the helper's policy. A developer host service is a pattern reached through a host-service grant. GPU services are future work.</desc>
<rect width="1500" height="1300" fill="#f7f9fc"/>
<style>
 text { font-family: -apple-system, BlinkMacSystemFont, 'Helvetica Neue', Helvetica, Arial, sans-serif; }
 .title { font-size:34px; font-weight:700; fill:#172c43; }
 .subtitle { font-size:17px; fill:#52677b; }
 .heading { font-size:21px; font-weight:650; fill:#17304b; }
 .body { font-size:15px; fill:#465d72; }
 .small { font-size:14px; fill:#52677b; }
 .eyebrow { font-size:13px; font-weight:700; letter-spacing:1.5px; fill:#476889; }
 .label { font-size:14px; fill:#334f6b; }
</style>''']

    def text(x, y, value, cls="body", anchor="start"):
        parts.append(f'<text x="{x}" y="{y}" class="{cls}" text-anchor="{anchor}">{escape(value)}</text>')

    def box(x, y, w, h, title, lines=(), fill="#ffffff", stroke="#cfdae5", dash=False):
        dash_attr = ' stroke-dasharray="7 5"' if dash else ""
        parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="14" fill="{fill}" stroke="{stroke}" stroke-width="1.5"{dash_attr}/>')
        text(x + 20, y + 32, title, "heading")
        for n, line in enumerate(lines):
            text(x + 20, y + 57 + n * 22, line)

    def arrow(points, labels=(), data=False, both=False, dashed=False):
        color = "#00897b" if data else "#49647f"
        dash = ' stroke-dasharray="7 6"' if dashed else ""
        coords = " ".join(f"{x},{y}" for x, y in points)
        parts.append(f'<polyline points="{coords}" fill="none" stroke="{color}" stroke-width="2.2" stroke-linejoin="round"{dash}/>')

        def head(previous, tip):
            dx, dy = tip[0] - previous[0], tip[1] - previous[1]
            size = math.hypot(dx, dy)
            ux, uy = dx / size, dy / size
            bx, by = tip[0] - 11 * ux, tip[1] - 11 * uy
            vertices = [tip, (bx - 4.5 * uy, by + 4.5 * ux), (bx + 4.5 * uy, by - 4.5 * ux)]
            value = " ".join(f"{x:.1f},{y:.1f}" for x, y in vertices)
            parts.append(f'<polygon points="{value}" fill="{color}"/>')
        head(points[-2], points[-1])
        if both:
            head(points[1], points[0])
        for x, y, value in labels:
            text(x, y, value, "label")

    text(60, 48, "KOALA  /  v0.1 AS BUILT", "eyebrow")
    text(60, 94, "A separate Linux VM for each developer environment", "title")
    text(60, 124, "macOS 26+ · Apple silicon · Swift CLI, manager and worker · Go network helper · host-enforced policy", "subtitle")

    # Boundaries first. Their labels sit where no connector passes.
    parts.append('<rect x="60" y="600" width="990" height="610" rx="22" fill="#edf3fb" stroke="#bacde2" stroke-width="1.8"/>')
    text(85, 1196, "REPEATED FOR EACH RUNNING VM", "eyebrow")
    parts.append('<rect x="95" y="860" width="920" height="310" rx="18" fill="#e8f6f1" stroke="#49a792" stroke-width="2"/>')
    text(200, 892, "VM TRUST BOUNDARY  /  UNTRUSTED ARM64 LINUX GUEST", "eyebrow")

    # Connectors are routed through empty gutters.
    arrow([(187, 236), (187, 262), (470, 262), (470, 300)], [(200, 255, "Runs on demand")])
    arrow([(540, 236), (540, 300)], [(552, 278, "HTTP + WebSocket, private socket")])
    arrow([(595, 198), (620, 198)])
    arrow([(1027, 236), (1027, 270), (900, 270), (900, 300)], dashed=True)
    arrow([(1320, 236), (1320, 280), (940, 280), (940, 300)], [(1332, 262, "Pulls over TLS")])
    arrow([(440, 360), (390, 360)], both=True)
    arrow([(960, 360), (1010, 360)], both=True)
    arrow([(960, 400), (985, 400), (985, 520), (1010, 520)])
    arrow([(225, 420), (225, 680)], [(237, 545, "Per-run disk clones,"), (237, 565, "volumes")])
    arrow([(470, 420), (470, 680)], [(482, 525, "Spawns in sandbox;"), (482, 545, "run sockets; secrets"), (482, 565, "on a private pipe")])
    arrow([(800, 420), (800, 680)], [(812, 545, "Spawns per run;"), (812, 565, "fixed policy")])
    arrow([(160, 810), (160, 925)], [(172, 845, "vsock control, I/O, secrets")], both=True)
    arrow([(960, 810), (960, 925)], [(830, 845, "Virtio-net frames")], data=True, both=True)
    arrow([(1005, 745), (1110, 745)], [(1012, 733, "Checked flows")], data=True, both=True)
    arrow([(1285, 810), (1285, 865)], [(1297, 843, "Host-service grant")], data=True)

    box(60, 160, 255, 76, "launchd", ["LaunchAgent dev.koala.manager"])
    box(340, 160, 255, 76, "koala CLI", ["Swift · interactive and CI"])
    box(620, 160, 255, 76, "koala-transfer", ["Host file I/O for cp"])
    box(900, 160, 255, 76, "Future SDKs", ["Same versioned local API"], fill="#fffaf0", stroke="#d9bf85", dash=True)
    box(1180, 160, 280, 76, "OCI registries", ["Public and private"])
    box(60, 300, 330, 120, "Durable store", ["SQLite state · disks · volumes", "Images · runtime bundles", "Logs and audit events"])
    box(440, 300, 520, 120, "koala-manager  /  Swift manager", ["API · state · admission · image pulls", "Resolves secrets; supervises workers and helpers", "Never runs guest code on macOS"], fill="#e6efff", stroke="#91b2e0")
    box(1010, 300, 450, 120, "Login keychain", ["Named secrets and registry logins", "Calls bounded; approval prompt is retryable"])
    box(1010, 460, 450, 110, "koala-image-extractor", ["App Sandbox · no network or Keychain", "Writes only preopened outputs"])
    box(95, 680, 410, 130, "Worker  /  koala-manager worker", ["One VZVirtualMachine · Seatbelt profile", "Disk clones and granted VirtioFS shares", "Secrets delivered before ready"])
    box(595, 680, 410, 130, "koala-net  /  Go + gVisor", ["One dedicated helper per VM (F07)", "Policy fixed at start", "Egress suspended when routes are uncertain"])
    box(1110, 680, 350, 130, "Authorized destinations", ["Internet by default", "Host services and LAN need grants", "Published ports: loopback default"], stroke="#73b9ab")
    box(120, 925, 260, 112, "Guest agent", ["vminitd; host-initiated", "Lean: init · full: systemd unit"], stroke="#a0cbbf")
    box(425, 925, 260, 112, "koala-host-exec", ["Full profile broker (W01D)", "Execs in systemd namespaces"], stroke="#a0cbbf")
    box(730, 925, 260, 112, "Workload", ["Lean OCI or systemd + Docker", "Secrets: tmpfs file or env"], stroke="#a0cbbf")
    arrow([(380, 981), (425, 981)], [(388, 970, "Full")])
    arrow([(685, 981), (730, 981)])
    arrow([(250, 1037), (250, 1070), (860, 1070), (860, 1037)], [(330, 1092, "Lean: the agent starts the exec wrapper directly")])
    text(120, 1140, "Own kernel · per-run clone of the base image · private writable disk · explicit volumes and shares", "small")
    box(1110, 865, 350, 126, "Developer host service", ["A pattern, not a Koala component", "Keeps its credentials on macOS", "Reached only through a grant"], stroke="#73b9ab")
    box(1110, 1030, 350, 100, "Future GPU host service", ["Explicit per-VM capability grants"], fill="#fffaf0", stroke="#d9bf85", dash=True)

    arrow([(65, 1250), (107, 1250)])
    text(121, 1255, "Control / resource flow", "small")
    arrow([(340, 1250), (382, 1250)], data=True)
    text(396, 1255, "Guest network / data flow", "small")
    arrow([(675, 1250), (717, 1250)], dashed=True)
    text(731, 1255, "Deferred capability", "small")
    text(1460, 1255, "Architecture overview · 2026-10-06", "small", anchor="end")
    text(1460, 1278, "Measured (W09B3): warm start --wait median 1.86 s lean, 5.97 s full", "small", anchor="end")

    parts.append("</svg>")
    return "\n".join(parts) + "\n"


def main(argv):
    mode = argv[1] if len(argv) > 1 else ""
    if mode not in ("", "--check", "--svg-only") or len(argv) > 2:
        print(__doc__)
        return 2
    svg = render_svg()
    if mode == "--svg-only":
        SVG.write_text(svg)
        print("Rendered architecture.svg")
        return 0
    blocks, problems = extract(DESIGN.read_text())
    if mode == "--check":
        for name, source in blocks:
            path = HERE / name
            if name in NAMES and (not path.exists() or path.read_text() != source + "\n"):
                problems.append(f"{name} differs from its design.md block")
        for path in sorted(HERE.glob("*.mmd")):
            if path.name not in NAMES:
                problems.append(f"{path.name} is not a known diagram")
        if not SVG.exists() or SVG.read_text() != svg:
            problems.append("architecture.svg differs from the rendered overview")
        for problem in problems:
            print(f"drift: {problem}")
        if not problems:
            print(f"OK: {len(blocks)} diagrams match design.md; architecture.svg is current")
        return 1 if problems else 0
    if problems:
        for problem in problems:
            print(f"error: {problem}")
        return 1
    for name, source in blocks:
        (HERE / name).write_text(source + "\n")
    SVG.write_text(svg)
    print(f"Rendered architecture.svg and extracted {len(blocks)} Mermaid sources")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
