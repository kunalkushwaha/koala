"""Render the user guide's diagrams as SVG files in docs/user-guide/images.

Documentation tooling, not Koala runtime code; it uses no third-party packages
and draws in the style of architecture.svg. Run from any directory:

  python3 docs/diagrams/render_user_guide.py          # write the SVGs
  python3 docs/diagrams/render_user_guide.py --check  # exit 1 if any SVG drifted
"""
from html import escape
from pathlib import Path
import math
import sys

OUT = Path(__file__).resolve().parent.parent / "user-guide" / "images"

INK, MUTED, LINE = "#17304b", "#465d72", "#49647f"
GREEN, RED, AMBER = "#00897b", "#c0392b", "#b7791f"
PANEL, CARD, EDGE = "#edf3fb", "#ffffff", "#cfdae5"


class Canvas:
    def __init__(self, width, height, title, description):
        self.parts = [
            f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
            f'viewBox="0 0 {width} {height}" role="img" aria-labelledby="title desc">',
            f'<title id="title">{escape(title)}</title>',
            f'<desc id="desc">{escape(description)}</desc>',
            f'<rect width="{width}" height="{height}" fill="#f7f9fc"/>',
            "<style>\n text { font-family: -apple-system, BlinkMacSystemFont, 'Helvetica Neue', Helvetica, Arial, sans-serif; }\n"
            " .heading { font-size:18px; font-weight:650; fill:#17304b; }\n"
            " .body { font-size:14px; fill:#465d72; }\n"
            " .eyebrow { font-size:12px; font-weight:700; letter-spacing:1.4px; fill:#476889; }\n"
            " .label { font-size:13px; fill:#334f6b; }\n</style>",
        ]

    def text(self, x, y, value, cls="body", anchor="start", fill=None):
        color = f' fill="{fill}"' if fill else ""
        self.parts.append(f'<text x="{x}" y="{y}" class="{cls}" text-anchor="{anchor}"{color}>{escape(value)}</text>')

    def panel(self, x, y, w, h, label, fill=PANEL, stroke="#bacde2"):
        self.parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="18" fill="{fill}" stroke="{stroke}" stroke-width="1.6"/>')
        self.text(x + 18, y + 26, label, "eyebrow")

    def box(self, x, y, w, h, title, lines=(), fill=CARD, stroke=EDGE, dash=False, center=False):
        dash_attr = ' stroke-dasharray="6 5"' if dash else ""
        self.parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="12" fill="{fill}" stroke="{stroke}" stroke-width="1.5"{dash_attr}/>')
        top = y + h / 2 - (len(lines) * 20) / 2 + 6
        if center:
            self.text(x + w / 2, top, title, "heading", "middle")
            for n, line in enumerate(lines):
                self.text(x + w / 2, top + 22 + n * 19, line, "body", "middle")
        else:
            self.text(x + 16, top, title, "heading")
            for n, line in enumerate(lines):
                self.text(x + 16, top + 22 + n * 19, line)

    def arrow(self, points, label=None, color=LINE, dashed=False, both=False, cross=False):
        dash = ' stroke-dasharray="7 6"' if dashed else ""
        coords = " ".join(f"{x},{y}" for x, y in points)
        self.parts.append(f'<polyline points="{coords}" fill="none" stroke="{color}" stroke-width="2.2" stroke-linejoin="round"{dash}/>')

        def head(previous, tip):
            dx, dy = tip[0] - previous[0], tip[1] - previous[1]
            size = math.hypot(dx, dy)
            ux, uy = dx / size, dy / size
            bx, by = tip[0] - 11 * ux, tip[1] - 11 * uy
            vertices = [tip, (bx - 4.5 * uy, by + 4.5 * ux), (bx + 4.5 * uy, by - 4.5 * ux)]
            self.parts.append(f'<polygon points="{" ".join(f"{a:.1f},{b:.1f}" for a, b in vertices)}" fill="{color}"/>')
        if cross:  # a refused path: a cross at its middle, no head
            (x1, y1), (x2, y2) = points[-2], points[-1]
            mx, my = (x1 + x2) / 2, (y1 + y2) / 2
            self.parts.append(f'<path d="M{mx - 8},{my - 8} L{mx + 8},{my + 8} M{mx + 8},{my - 8} L{mx - 8},{my + 8}" '
                              f'stroke="{color}" stroke-width="3"/>')
        else:
            head(points[-2], points[-1])
        if both:
            head(points[1], points[0])
        if label:
            x, y, value = label
            self.text(x, y, value, "label")

    def svg(self):
        return "\n".join(self.parts + ["</svg>"]) + "\n"


def overview():
    c = Canvas(1120, 560, "How Koala fits together",
               "You type koala commands. The CLI talks to a per-user Koala manager, a launchd agent that needs no sudo, "
               "over a private socket. The manager keeps images, VM disks and volumes, and runs one VM per workload: "
               "a job, a service or an environment. Each VM has its own network helper on the Mac, which lets through "
               "only the connections its network rules allow: the internet by default, anything else only when you grant it.")
    c.panel(30, 30, 730, 410, "YOUR MAC  /  YOUR USER ACCOUNT")
    c.box(55, 90, 190, 76, "koala CLI", ["what you type"])
    c.box(300, 80, 240, 96, "Koala manager", ["a launchd agent", "no sudo needed"])
    c.box(300, 250, 240, 76, "Koala's data", ["images, VM disks, volumes"], fill="#f3f7fb")
    c.arrow([(245, 128), (300, 128)])
    c.text(272, 196, "requests over a", "label", "middle")
    c.text(272, 214, "private socket", "label", "middle")
    c.parts.append('<line x1="272" y1="134" x2="272" y2="180" stroke="#9fb3c8" stroke-width="1" stroke-dasharray="3 3"/>')
    c.arrow([(420, 176), (420, 250)], both=True)
    for n, y in enumerate((80, 200, 320)):
        c.box(580, y, 160, 70, "network helper", ["one per VM"], fill="#e8f6f1", stroke="#49a792")
        c.arrow([(540, 128), (560, 128), (560, y + 35), (580, y + 35)])
    vms = [("Job VM", ["runs one command,", "then is removed"]), ("Service VM", ["runs a long-lived", "program"]),
           ("Environment VM", ["a Linux box you", "koala exec into"])]
    c.panel(800, 30, 290, 410, "ONE VM PER WORKLOAD", fill="#e8f6f1", stroke="#49a792")
    for n, (title, lines) in enumerate(vms):
        y = 70 + n * 120
        c.box(820, y, 250, 90, title, lines)
        c.arrow([(740, y + 45), (820, y + 45)], both=True)
    c.box(430, 470, 330, 64, "internet, your Mac's services, your LAN", [], center=True)
    c.arrow([(660, 390), (660, 470)], color=GREEN)
    c.text(648, 458, "only what the VM's network rules allow", "label", "end")
    return c.svg()


def profiles():
    c = Canvas(1040, 460, "Inside a lean VM and a full VM",
               "A lean VM runs Koala's init as PID 1, which starts your image's command or koala exec. Its root filesystem "
               "is your image, read-only, with changes kept on the VM's disk, and Koala's tools are at /run/koala-control, "
               "read-only. A full VM runs systemd as PID 1, with Koala's agent as a service and Docker Engine running your "
               "containers; its root is the catalog's Ubuntu image with changes kept on the VM's disk.")
    for x, label in ((30, "LEAN VM  /  ANY OCI IMAGE"), (540, "FULL VM  /  A KOALA CATALOG ENTRY")):
        c.panel(x, 30, 470, 400, label)
    c.box(60, 70, 410, 60, "Koala's init (PID 1)", [])
    c.box(60, 170, 410, 60, "your image's command, or koala exec", [])
    c.arrow([(265, 130), (265, 170)])
    c.text(60, 262, "FILESYSTEM", "eyebrow")
    c.box(60, 275, 410, 66, "/  your image, read-only", ["your changes are kept on the VM's disk"], fill="#f3f7fb")
    c.box(60, 351, 410, 60, "/run/koala-control", ["Koala's tools, read-only, not on PATH"], fill="#f3f7fb")
    c.box(570, 70, 410, 60, "systemd (PID 1)", [])
    c.box(570, 170, 195, 60, "Koala's agent", ["a systemd service"])
    c.box(785, 170, 195, 60, "Docker Engine", ["runs your containers"])
    c.arrow([(667, 130), (667, 170)])
    c.arrow([(882, 130), (882, 170)])
    c.text(570, 262, "FILESYSTEM", "eyebrow")
    c.box(570, 275, 410, 66, "/  the catalog's Ubuntu image", ["your changes are kept on the VM's disk"], fill="#f3f7fb")
    c.box(570, 351, 410, 60, "systemctl and journalctl work", ["Docker data counts toward the VM's disk"], fill="#f3f7fb")
    return c.svg()


def lifecycle():
    c = Canvas(1240, 510, "VM states",
               "koala create or koala run starts in Creating, then Stopped once the disk is ready. koala start moves a VM "
               "through Starting to Running; Running becomes Degraded if its network is lost and returns when it "
               "recovers. koala stop, or the end of the main command, leads to Stopping. A service or environment VM "
               "returns to Stopped; a job always goes on to Deleting and Deleted. koala rm removes a Stopped or Failed VM. "
               "A failed start, or a lost VM, gives Failed, and koala start tries again.")
    w, h = 170, 56
    state = {"Creating": (80, 100), "Stopped": (320, 100), "Starting": (560, 100), "Running": (800, 100),
             "Degraded": (1030, 100), "Stopping": (800, 260), "Deleted": (80, 420), "Deleting": (320, 420),
             "Failed": (560, 420)}
    for name, (x, y) in state.items():
        fill = {"Failed": "#fbecea", "Deleted": "#eef1f4"}.get(name, CARD)
        stroke = {"Failed": RED, "Running": "#49a792", "Degraded": AMBER}.get(name, EDGE)
        c.box(x, y, w, h, name, [], fill=fill, stroke=stroke, center=True)
    c.parts.append('<circle cx="42" cy="128" r="9" fill="#17304b"/>')
    c.arrow([(51, 128), (80, 128)])
    c.text(30, 82, "koala create, or koala run", "label")
    c.arrow([(250, 128), (320, 128)], (256, 118, "disk ready"))
    c.arrow([(490, 128), (560, 128)], (494, 118, "koala start"))
    c.arrow([(730, 128), (800, 128)])
    c.arrow([(970, 118), (1030, 118)], (952, 92, "network lost"), color=AMBER)
    c.arrow([(1030, 140), (970, 140)], (968, 172, "recovered"), color=GREEN)
    c.arrow([(885, 156), (885, 260)])
    c.text(895, 202, "koala stop, or the", "label")
    c.text(895, 220, "main command ends", "label")
    c.arrow([(1115, 156), (1115, 288), (970, 288)], (1000, 280, "koala stop"))
    c.arrow([(800, 288), (405, 288), (405, 156)], (430, 280, "service or environment"))
    c.arrow([(845, 316), (845, 375), (450, 375), (450, 420)], (460, 367, "a job, always"))
    c.arrow([(345, 156), (345, 420)])
    c.text(335, 240, "koala rm", "label", "end")
    c.arrow([(600, 156), (600, 420)], color=RED)
    c.text(592, 230, "the start", "label", "end", fill=RED)
    c.text(592, 248, "failed", "label", "end", fill=RED)
    c.arrow([(660, 420), (660, 156)], dashed=True)
    c.text(668, 230, "koala", "label")
    c.text(668, 248, "start", "label")
    c.arrow([(820, 156), (820, 232), (715, 232), (715, 420)], color=RED)
    c.text(726, 224, "VM lost", "label", fill=RED)
    c.arrow([(560, 448), (490, 448)], color=RED)
    c.text(525, 470, "koala rm", "label", "middle", fill=RED)
    c.arrow([(320, 448), (250, 448)])
    return c.svg()


def networking():
    c = Canvas(1120, 470, "What a VM can reach",
               "Every connection a VM makes goes through its network helper on the Mac. The internet (public addresses) "
               "is allowed by default. Services on your Mac and machines on your LAN are reachable only with a grant. "
               "Other Koala VMs are never reachable. You reach a VM through a published port, which listens on 127.0.0.1 "
               "unless you ask for the LAN.")
    c.box(40, 40, 230, 64, "you, on your Mac", [], center=True)
    c.box(40, 200, 230, 84, "a Koala VM", ["untrusted, its own network"], fill="#e8f6f1", stroke="#49a792")
    c.arrow([(155, 104), (155, 200)])
    c.text(168, 140, "a published port:", "label")
    c.text(168, 158, "127.0.0.1 unless", "label")
    c.text(168, 176, "you ask for the LAN", "label")
    c.box(350, 190, 250, 104, "network helper", ["on the Mac, outside the VM:", "checks every connection"],
          fill="#e8f6f1", stroke="#49a792")
    c.arrow([(270, 242), (350, 242)])
    targets = [("the internet", "public addresses", GREEN, False, False, "allowed by default"),
               ("services on your Mac", "", LINE, True, False, "only with a host-service grant"),
               ("machines on your LAN", "", LINE, True, False, "only with a LAN grant"),
               ("other Koala VMs", "", RED, False, True, "never")]
    for n, (title, line, color, dashed, cross, label) in enumerate(targets):
        y = 40 + n * 105
        c.box(870, y, 220, 70, title, [line] if line else [], center=True,
              fill="#fbecea" if cross else CARD, stroke=RED if cross else EDGE)
        lane = 620 + n * 14
        start = 212 + n * 20
        c.arrow([(600, start), (lane, start), (lane, y + 35), (870, y + 35)], dashed=dashed, color=color, cross=cross)
        c.text(680, y + 27, label, "label", fill=color if color != LINE else None)
    return c.svg()


def storage():
    c = Canvas(1040, 400, "Where a VM keeps data",
               "Inside the VM, the root filesystem and everything outside mounts is on the VM's own disk, which is deleted "
               "with a job or by koala rm. A named volume, mounted for example at /data, is kept until koala volume rm. A "
               "host share, mounted for example at /src, is a directory on your Mac; it is read-only unless you ask, and "
               "Koala never deletes it.")
    c.panel(30, 30, 380, 340, "INSIDE THE VM", fill="#e8f6f1", stroke="#49a792")
    rows = [("/", ["and everything outside mounts"], "the VM's own disk",
             ["a job's is deleted with it;", "otherwise kept until koala rm"]),
            ("/data", ["for example: a volume"], "a named volume",
             ["has its own size; kept until", "koala volume rm"]),
            ("/src", ["for example: a share"], "a directory on your Mac",
             ["read-only unless you ask;", "Koala never deletes it"])]
    c.panel(560, 30, 450, 340, "WHERE THE DATA LIVES")
    for n, (mount, lines, title, notes) in enumerate(rows):
        y = 70 + n * 100
        c.box(60, y, 320, 80, mount, lines)
        c.box(590, y, 390, 80, title, notes, fill="#f3f7fb")
        c.arrow([(380, y + 40), (590, y + 40)])
    return c.svg()


DIAGRAMS = {"overview.svg": overview, "profiles.svg": profiles, "vm-states.svg": lifecycle,
            "networking.svg": networking, "storage.svg": storage}


def main(argv):
    check = "--check" in argv
    drift = []
    if not check:
        OUT.mkdir(parents=True, exist_ok=True)
    for name, render in DIAGRAMS.items():
        svg = render()
        path = OUT / name
        if check:
            if not path.exists() or path.read_text() != svg:
                drift.append(name)
        else:
            path.write_text(svg)
    if drift:
        print("user-guide diagrams differ from the renderer: " + ", ".join(drift))
        return 1
    print(("checked " if check else "wrote ") + f"{len(DIAGRAMS)} diagrams in {OUT}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
