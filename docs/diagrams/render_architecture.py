"""Render the architecture overview as a standalone SVG; no third-party packages.

This is documentation tooling, not Koala runtime implementation.
Run from any directory with: python3 docs/diagrams/render_architecture.py
"""
from html import escape
from pathlib import Path
import re
import math

HERE = Path(__file__).resolve().parent
DESIGN = HERE.parent / "design.md"
names = ["architecture.mmd", "lifecycle.mmd", "startup.mmd", "exec-attach.mmd", "network-policy.mmd", "host-broker.mmd"]
diagrams = re.findall(r"```mermaid\n(.*?)\n```", DESIGN.read_text(), re.S)
assert len(diagrams) == len(names), "Update diagram names when design diagrams change"
for name, diagram in zip(names, diagrams):
    (HERE / name).write_text(diagram + "\n")

parts = ['''<svg xmlns="http://www.w3.org/2000/svg" width="1500" height="1120" viewBox="0 0 1500 1120" role="img" aria-labelledby="title desc">
<title id="title">Koala architecture</title>
<desc id="desc">A Swift CLI and future SDKs use a private local API to a Swift manager. Each VM has a Swift worker and an isolated network session. Network helpers may be dedicated or shared after measurement. ARM64 Linux guests have their own kernel. Network traffic passes through host policy. GPU services are future work.</desc>
<defs>
  <marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="8" markerHeight="8" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="#49647f"/></marker>
  <marker id="dataArrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="8" markerHeight="8" orient="auto-start-reverse"><path d="M 0 0 L 10 5 L 0 10 z" fill="#00897b"/></marker>
</defs>
<rect width="1500" height="1120" fill="#f7f9fc"/>
<style>
 text { font-family: -apple-system, BlinkMacSystemFont, 'Helvetica Neue', Helvetica, Arial, sans-serif; }
 .title { font-size:34px; font-weight:700; fill:#172c43; }
 .subtitle { font-size:17px; fill:#52677b; }
 .heading { font-size:22px; font-weight:650; fill:#17304b; }
 .body { font-size:16px; fill:#465d72; }
 .small { font-size:14px; fill:#52677b; }
 .eyebrow { font-size:13px; font-weight:700; letter-spacing:1.5px; fill:#476889; }
 .label { font-size:14px; fill:#334f6b; }
</style>''']

def text(x, y, value, cls="body", anchor="start"):
    parts.append(f'<text x="{x}" y="{y}" class="{cls}" text-anchor="{anchor}">{escape(value)}</text>')

def box(x, y, w, h, title, lines=(), fill="#ffffff", stroke="#cfdae5", dash=False):
    dash_attr = ' stroke-dasharray="7 5"' if dash else ""
    parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="14" fill="{fill}" stroke="{stroke}" stroke-width="1.5"{dash_attr}/>')
    text(x + 22, y + 34, title, "heading")
    for n, line in enumerate(lines):
        text(x + 22, y + 61 + n * 23, line)

def arrow(points, label=None, pos=None, data=False, both=False, dashed=False):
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
    if label:
        text(*pos, label, "label")

text(60, 48, "KOALA  /  PROPOSED v0.1", "eyebrow")
text(60, 94, "A separate Linux VM for each developer environment", "title")
text(60, 124, "macOS 26+ · Apple silicon · Swift runtime and CLI · host-enforced access policy", "subtitle")

# Draw process/guest boundaries before connectors and cards.
parts.append('<rect x="60" y="460" width="940" height="575" rx="22" fill="#edf3fb" stroke="#bacde2" stroke-width="1.8"/>')
text(85, 490, "REPEATED FOR EACH RUNNING VM", "eyebrow")
parts.append('<rect x="95" y="750" width="870" height="250" rx="18" fill="#e8f6f1" stroke="#49a792" stroke-width="2"/>')
text(120, 784, "VM TRUST BOUNDARY  /  UNTRUSTED ARM64 LINUX GUEST", "eyebrow")

# Paths are routed through empty gutters.
arrow([(585, 242), (585, 300)], "Private Unix socket", (602, 278))
arrow([(975, 242), (975, 269), (850, 269), (850, 300)], dashed=True)
arrow([(1300, 242), (1300, 300)])
arrow([(470, 350), (405, 350)], both=True)
arrow([(920, 350), (1030, 350)])
arrow([(590, 410), (590, 438), (302, 438), (302, 525)], "Worker IPC", (340, 430))
arrow([(505, 585), (555, 585)])
arrow([(300, 645), (300, 750)], "VZ runtime + vsock RPC", (115, 702), both=True)
arrow([(765, 645), (765, 750)], "Virtio-net datagrams", (605, 702), data=True, both=True)
arrow([(965, 585), (1070, 585)], "Checked flows", (965, 572), data=True, both=True)

box(470, 166, 275, 76, "koala CLI", ["Swift · interactive and CI"])
box(830, 166, 290, 76, "Future SDKs", ["Same versioned local API"], fill="#fffaf0", stroke="#d9bf85", dash=True)
box(1190, 166, 270, 76, "OCI registries", ["Public and private"])
box(60, 300, 345, 110, "Durable store", ["SQLite · images · private disks", "Volumes · logs · runtime bundles"])
box(470, 300, 450, 110, "koalad  /  Swift manager", ["Lifecycle · grants · admission · operations", "Per-user service; no guest code execution"], fill="#e6efff", stroke="#91b2e0")
box(1030, 300, 430, 110, "Image preparation", ["Verify OCI content and prepare ext4", "Restricted helper; pinned runtime bundles"])
box(95, 525, 410, 120, "koala-vm  /  Swift worker", ["One VZVirtualMachine per process", "Granted disks and directories only", "Guest control, console and I/O"])
box(555, 525, 410, 120, "Network session", ["Go backend · isolated stack + policy", "Helper: dedicated or shared after tests", "Policy edits require stop/restart"])
box(1070, 525, 390, 120, "Authorized destinations", ["Internet default; host/LAN need grants", "Peer-VM channels deferred", "Published ports default to localhost"], fill="#ffffff", stroke="#73b9ab")
box(120, 825, 365, 110, "Linux init and guest agent", ["Lean init or systemd + agent", "Bounded RPC; host distrusts responses"], fill="#ffffff", stroke="#a0cbbf")
box(535, 825, 405, 110, "Developer workload", ["Lean OCI or full systemd/Docker", "Disposable job or persistent VM"], fill="#ffffff", stroke="#a0cbbf")
arrow([(485, 875), (535, 875)], data=True)
text(120, 972, "Own kernel · immutable base image · private writable disk · explicit volumes and shares", "small")

arrow([(1265, 645), (1265, 700)], "Explicit service grant", (1280, 679))
box(1070, 700, 390, 126, "Developer host broker", ["Credentials stay on macOS", "Only permitted service operations", "Scoped results returned to the guest"], fill="#ffffff", stroke="#73b9ab")
box(1070, 865, 390, 126, "Future GPU host service", ["Explicit per-VM capability grants", "GPU execution occurs outside the VM", "No direct GPU passthrough required"], fill="#fffaf0", stroke="#d9bf85", dash=True)
text(1075, 1027, "Design proposal; performance unmeasured.", "small")

arrow([(65, 1080), (107, 1080)])
text(121, 1085, "Control / resource flow", "small")
arrow([(340, 1080), (382, 1080)], data=True)
text(396, 1085, "Guest network / data flow", "small")
arrow([(675, 1080), (717, 1080)], dashed=True)
text(731, 1085, "Deferred capability", "small")
text(1460, 1085, "Architecture overview · 2026-10-02", "small", anchor="end")

parts.append("</svg>")
(HERE / "architecture.svg").write_text("\n".join(parts) + "\n")
print("Rendered architecture.svg and extracted six Mermaid sources")
