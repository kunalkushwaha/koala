"""Render the Linux host's diagrams (L09I), in the user guide's style.

Documentation tooling, not Koala runtime code; it reuses render_user_guide's
canvas. Each claim is traced in docs/tasks/L09I.md. Run from any directory:

  python3 docs/diagrams/render_linux.py          # write the SVGs
  python3 docs/diagrams/render_linux.py --check  # exit 1 if any SVG drifted

Writes docs/diagrams/linux-architecture.svg and linux-confinement.svg (the
design and the README), and docs/user-guide/images/linux-networking.svg and
linux-install.svg (the user guide's Linux page).
"""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from render_user_guide import Canvas, GREEN, RED, AMBER  # noqa: E402

DIAGRAMS = Path(__file__).resolve().parent
IMAGES = DIAGRAMS.parent / "user-guide" / "images"
VM_FILL, VM_EDGE = "#e8f6f1", "#49a792"
NS_FILL, NS_EDGE = "#fdf6e9", "#c9a25a"


def architecture():
    c = Canvas(1180, 700, "Koala on a Linux host",
               "The koala CLI talks to the Koala manager, a systemd user service running as you, over a socket in "
               "your runtime directory. The manager starts the image extractor for each pull, one credential broker, "
               "and, for each VM, a network session and koala-confine. koala-confine starts the VM's worker inside the "
               "VM's own user, PID, mount and network namespaces, with a supervisor beside it; the worker starts "
               "cloud-hypervisor, a virtiofsd per shared folder and the koala-net network device there. The VM runs on "
               "KVM. Everything runs as your user; nothing needs root after the package is installed.")
    c.panel(20, 20, 1140, 660, "THIS COMPUTER  /  YOUR USER ACCOUNT  (no root after install)")
    c.box(45, 70, 170, 76, "koala CLI", ["what you type"])
    c.box(275, 60, 260, 96, "Koala manager", ["systemd user service", "~/.local/share/koala"])
    c.arrow([(215, 108), (275, 108)])
    c.text(245, 176, "$XDG_RUNTIME_DIR/", "label", "middle")
    c.text(245, 194, "koala/manager.sock", "label", "middle")
    c.box(600, 50, 250, 70, "image extractor", ["one per image pull"])
    c.box(600, 132, 250, 70, "credential broker", ["one; keys in its own files"])
    c.box(890, 50, 245, 152, "koala-net session", ["one per VM with a network:", "applies its network rules,", "on the host's network"])
    for y in (85, 167):
        c.arrow([(535, 108), (565, 108), (565, y), (600, y)])
    c.arrow([(565, 108), (565, 36), (1012, 36), (1012, 50)])
    c.arrow([(405, 156), (405, 250)])
    c.text(415, 210, "one per VM", "label")
    c.box(250, 250, 310, 70, "koala-confine", ["waits; forwards signals"])
    c.panel(45, 350, 1090, 300, "ONE VM'S NAMESPACES:  USER, PID, MOUNT, NETWORK (NONE)",
            fill=NS_FILL, stroke=NS_EDGE)
    c.box(70, 395, 250, 76, "koala-confine", ["supervisor: decides each", "Unix connect"])
    c.box(370, 395, 250, 76, "worker", ["koala-manager worker", "one per VM run"])
    c.arrow([(405, 320), (405, 350), (195, 350), (195, 395)])
    c.arrow([(320, 433), (370, 433)])
    c.box(70, 520, 230, 96, "cloud-hypervisor", ["the VMM, on KVM", "(/dev/kvm)"])
    c.box(330, 520, 200, 96, "virtiofsd", ["one per shared", "folder"])
    c.box(560, 520, 230, 96, "koala-net device", ["vhost-user network", "device"])
    for x in (185, 430, 675):
        c.arrow([(495, 471), (495, 495), (x, 495), (x, 520)])
    c.panel(830, 395, 280, 225, "THE GUEST", fill=VM_FILL, stroke=VM_EDGE)
    c.box(850, 440, 240, 150, "Linux VM", ["its own kernel and disk", "lean: your image", "full: Ubuntu 24.04,", "systemd, Docker"])
    c.arrow([(300, 568), (315, 568), (315, 640), (810, 640), (810, 515), (850, 515)], both=True)
    c.text(560, 662, "the VM runs inside cloud-hypervisor, on KVM", "label", "middle")
    c.arrow([(790, 545), (812, 545), (812, 332), (1012, 332), (1012, 202)], dashed=True, both=True)
    c.text(1022, 300, "the VM's frames", "label")
    return c.svg()


def confinement():
    c = Canvas(1180, 720, "How Koala confines a VM on Linux",
               "Everything runs as your user. The manager starts every helper confined: no_new_privs, Landlock "
               "(which files and TCP ports it may use) and a seccomp allow-list; each helper checks its own "
               "confinement before reading any input, and refuses to run unconfined. The VM's processes are in their "
               "own user, PID, mount and network namespaces: a private /proc, and no network at all; they may open "
               "only Unix sockets, and koala-confine decides each Unix connect. On the host's network are only the "
               "network session, which applies the VM's rules to every connection, and the broker, which reaches only "
               "the TCP ports its policies name. Koala's AppArmor profile lets koala-manager and koala-confine "
               "create the namespaces; without it, the rest still holds.")
    c.panel(20, 20, 1140, 680, "YOUR USER ACCOUNT  /  THE HELPERS: NO_NEW_PRIVS + LANDLOCK + SECCOMP, CHECKED BEFORE INPUT")
    c.box(45, 70, 340, 120, "Koala manager", ["not sandboxed itself; no core dumps", "starts every helper confined", "checks each helper's sha256"])
    c.box(420, 70, 340, 120, "credential broker", ["TCP only to its policies' ports", "its own user, PID, mount ns", "no core dumps"])
    c.box(795, 70, 340, 120, "koala-net session", ["host network: the VM's rules,", "for every connection", "its own user, PID, mount ns"])
    c.box(45, 215, 340, 96, "image extractor", ["no network; layers in,", "a root out; own namespaces"])
    c.box(420, 215, 715, 96, "koala-confine, outside the VM's namespaces",
          ["confined in its own Landlock domain; waits for the VM's processes and forwards signals"])
    c.panel(45, 340, 1090, 335, "THE VM'S NAMESPACES:  USER  +  PID  +  MOUNT  +  NETWORK (EMPTY)", fill=NS_FILL, stroke=NS_EDGE)
    rows = [("private /proc", "the host's processes are not there"),
            ("no network", "only lo: Unix sockets alone (seccomp)"),
            ("Unix connects", "decided by the supervisor, into the run only"),
            ("cores", "registers only, never memory or guest RAM")]
    for n, (title, line) in enumerate(rows):
        c.box(70, 385 + n * 70, 360, 58, title, [line])
    c.box(470, 385, 300, 128, "supervisor + worker", ["one Landlock domain: the", "supervisor reads the worker's", "connect addresses"])
    c.box(470, 530, 300, 128, "the VM's other processes", ["cloud-hypervisor, virtiofsd,", "koala-net device: each in", "its own narrower sandbox"])
    c.panel(800, 385, 310, 273, "KVM BOUNDARY", fill=VM_FILL, stroke=VM_EDGE)
    c.box(820, 430, 270, 200, "the VM", ["a hostile root user here", "is tested to reach none", "of: your files, other VMs,", "the manager, the network", "beyond its rules"])
    return c.svg()


def networking():
    c = Canvas(1120, 420, "A VM's network on Linux",
               "The VM's network card is a virtio-net device that cloud-hypervisor serves through the koala-net network "
               "device, inside the VM's namespaces, which have no network of their own. The device hands each frame "
               "over a Unix socket to the VM's koala-net session, on the host's network, which applies the VM's rules: "
               "the internet by default, your computer's services, the LAN and published ports only as you grant them. "
               "No TAP device and no root are needed.")
    c.panel(20, 20, 620, 300, "THE VM'S NAMESPACES  (no network)", fill="#fdf6e9", stroke="#c9a25a")
    c.box(45, 75, 170, 96, "the VM", ["eth0", "(virtio-net)"], fill=VM_FILL, stroke=VM_EDGE)
    c.box(245, 75, 170, 96, "cloud-hypervisor", ["the device's", "frontend"])
    c.box(445, 75, 170, 96, "koala-net device", ["vhost-user", "backend"])
    c.arrow([(215, 123), (245, 123)], both=True)
    c.arrow([(415, 123), (445, 123)], both=True)
    c.text(430, 196, "vhost-user", "label", "middle")
    c.text(430, 214, "socket", "label", "middle")
    c.text(652, 196, "frames over", "label", "middle")
    c.text(652, 214, "a Unix socket", "label", "middle")
    c.box(690, 75, 220, 96, "koala-net session", ["the VM's rules,", "on the host's network"])
    c.arrow([(615, 140), (650, 140), (650, 123), (690, 123)], both=True)
    c.box(690, 220, 400, 64, "internet, host services, LAN", [], center=True)
    c.arrow([(800, 171), (800, 220)], color=GREEN)
    c.text(812, 205, "only what the VM's rules allow", "label")
    c.box(945, 75, 145, 96, "published", ["ports: in", "as granted"])
    c.arrow([(945, 123), (910, 123)])
    c.text(570, 360, "No TAP device, no bridge and no root: the guest's traffic leaves only through the session.", "label", "middle")
    return c.svg()


def install():
    c = Canvas(1120, 470, "Installing Koala on Linux",
               "The Debian package installs Koala under /usr/lib/koala, links /usr/bin/koala, installs its libraries "
               "and loads Koala's AppArmor profile. Then each user runs koala system install: it checks every file "
               "against install.json, copies the manager and helpers into ~/.local/share/koala/versions, pulls and "
               "verifies the signed runtime, and writes and starts the systemd user service. An upgrade is the newer "
               "package and koala system install again; removal is koala system uninstall, then apt remove.")
    c.panel(20, 20, 330, 330, "ONCE, AS ROOT  (sudo apt install)")
    c.box(40, 70, 290, 76, "/usr/lib/koala", ["the payload, unchanged"])
    c.box(40, 160, 290, 56, "/usr/bin/koala", ["a link to it"])
    c.box(40, 230, 290, 96, "/etc/apparmor.d/koala", ["loaded: lets the manager", "and koala-confine create", "namespaces"])
    c.panel(380, 20, 720, 330, "EACH USER  (koala system install, no sudo)", fill="#e8f6f1", stroke="#49a792")
    steps = [("1  check", ["every file against install.json"]),
             ("2  copy", ["the manager and helpers to", "~/.local/share/koala/versions"]),
             ("3  runtime", ["pulled from ghcr.io; its", "signature checked"]),
             ("4  service", ["a systemd user service,", "started"])]
    spots = [(400, 60), (750, 60), (400, 165), (750, 165)]
    for (title, lines), (x, y) in zip(steps, spots):
        c.box(x, y, 330, 88, title, lines)
    c.arrow([(730, 104), (750, 104)])
    c.arrow([(915, 148), (915, 157), (565, 157), (565, 165)])
    c.arrow([(730, 209), (750, 209)])
    c.arrow([(330, 108), (400, 104)])
    c.text(740, 285, "Upgrade: the newer package, then koala system install again (until", "label", "middle")
    c.text(740, 305, "then the previous manager keeps running). VMs, volumes and images stay.", "label", "middle")
    c.text(740, 330, "Lingering (loginctl enable-linger) keeps VMs running after you log out.", "label", "middle")
    c.box(20, 380, 1080, 64, "Removing: koala system uninstall [--purge --yes] as each user, then sudo apt remove koala", [],
          center=True, fill="#fbeceb", stroke=RED)
    return c.svg()


FIGURES = {
    DIAGRAMS / "linux-architecture.svg": architecture,
    DIAGRAMS / "linux-confinement.svg": confinement,
    IMAGES / "linux-networking.svg": networking,
    IMAGES / "linux-install.svg": install,
}


def main():
    check = "--check" in sys.argv[1:]
    drifted = []
    for path, draw in FIGURES.items():
        text = draw()
        if check:
            if not path.exists() or path.read_text() != text:
                drifted.append(path.name)
        else:
            path.write_text(text)
    if check:
        if drifted:
            print("drifted: " + ", ".join(drifted))
            sys.exit(1)
        print(f"{len(FIGURES)} Linux diagrams are current")
    else:
        print(f"wrote {len(FIGURES)} Linux diagrams")


if __name__ == "__main__":
    main()
