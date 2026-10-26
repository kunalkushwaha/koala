#!/usr/bin/env python3
"""R02F: export the user guide for the public repository (homebrew-koala since R02I).

  export-user-guide.py SOURCE DEST --version V

SOURCE is docs/user-guide. Text between <!-- source-only --> and
<!-- /source-only --> is dropped; a parenthesis holding only task links is
dropped; any other link that leaves the guide keeps its text. The export fails
if a relative link still leaves the guide or does not resolve.
"""
import argparse
import re
import shutil
import sys
from pathlib import Path

SOURCE_ONLY = re.compile(r"<!-- source-only -->.*?<!-- /source-only -->\n?", re.S)
TASK_LINK = r"\[[A-Z][A-Z0-9]*\]\(\.\./tasks/[A-Z][A-Z0-9]*\.md\)"
TASK_ONLY_PARENS = re.compile(rf"\s*\((?:{TASK_LINK})(?:(?:,\s*|\s+and\s+){TASK_LINK})*\)")
LINK = re.compile(r"(?<!!)\[([^\]]+)\]\(([^)\s]+)\)")
IMAGE = re.compile(r"!\[([^\]]*)\]\(([^)\s]+)\)")


def export_page(text):
    text = SOURCE_ONLY.sub("", text)
    text = TASK_ONLY_PARENS.sub("", text)

    def link(match):
        label, target = match.group(1), match.group(2)
        if re.match(r"^[a-z]+:", target) or target.startswith("#"):
            return match.group(0)
        # Only links up out of the guide lose their target; a broken link
        # between guide pages is left for check() to report.
        return label if target.startswith("../") else match.group(0)
    return re.sub(r"\n{3,}", "\n\n", LINK.sub(link, text))


def anchors(text):
    """GitHub's heading anchors, outside code blocks."""
    found, fenced = set(), False
    for line in text.splitlines():
        if line.startswith("```"):
            fenced = not fenced
        elif not fenced and line.startswith("#"):
            heading = re.sub(r"`|\*\*", "", line.lstrip("#").strip()).lower()
            found.add(re.sub(r"[^a-z0-9 _-]", "", heading).replace(" ", "-"))
    return found


def check(pages, images):
    problems = []
    for name, text in pages.items():
        for alt, target in IMAGE.findall(text):
            if not alt:
                problems.append(f"{name}: an image without alt text: {target}")
            if not target.startswith("images/") or target[len("images/"):] not in images:
                problems.append(f"{name}: image {target} is not in the guide's images/")
        if "source-only" in text:
            problems.append(f"{name}: a source-only marker is left")
        for label, target in LINK.findall(text):
            if re.match(r"^[a-z]+:", target):
                continue
            page, _, anchor = target.partition("#")
            page = page or name
            if page not in pages:
                problems.append(f"{name}: [{label}]({target}) does not resolve inside the guide")
            elif anchor and anchor not in anchors(pages[page]):
                problems.append(f"{name}: [{label}]({target}) names a missing heading")
    return problems


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("dest", type=Path)
    parser.add_argument("--version", required=True)
    args = parser.parse_args()
    files = sorted(args.source.glob("*.md"))
    pages = {path.name: export_page(path.read_text()) for path in files}
    first, _, rest = pages["README.md"].partition("\n")
    pages["README.md"] = (f"{first}\n\nThis guide matches Koala {args.version}. The latest release is on the "
                          "[releases page](https://github.com/kunalkushwaha/homebrew-koala/releases).\n" + rest)
    image_dir = args.source / "images"
    images = ({p.name for p in image_dir.iterdir() if p.suffix in (".svg", ".png")}
              if image_dir.is_dir() else set())
    problems = check(pages, images)
    if problems:
        sys.exit("export-user-guide: " + "; ".join(problems))
    args.dest.mkdir(parents=True, exist_ok=True)
    for name, text in pages.items():
        (args.dest / name).write_text(text)
    if images:
        (args.dest / "images").mkdir(exist_ok=True)
        for name in sorted(images):
            shutil.copyfile(image_dir / name, args.dest / "images" / name)
    print(f"exported {len(pages)} pages and {len(images)} images to {args.dest}")


if __name__ == "__main__":
    main()
