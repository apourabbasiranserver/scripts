#!/usr/bin/env python3
"""Regenerate the script index inside README.md.

Only the block between the BEGIN/END GENERATED markers is rewritten.
Descriptions already present in README.md are kept (manual edits win).
An empty or TODO description is filled from the script header
("# Description : ...") when one exists.

Usage:
    python lib/gen_readme.py           # rewrite README.md
    python lib/gen_readme.py --check   # exit 1 if README.md is out of date
"""

import difflib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
README = ROOT / "README.md"

RAW_BASE = "https://git.greenweb.ir/tsl3/scripts/-/raw/main/"
BEGIN = "<!-- BEGIN GENERATED -->"
END = "<!-- END GENERATED -->"
TODO = "TODO: add description"
HEADER_LINES = 60

# directory -> (file extension, run command template)
SOURCES = {
    "shell": (".sh", "bash <(curl -fsS {url})"),
    "powershells": (".ps1", "iex (irm {url})"),
    "python": (".py", "python3 <(curl -fsS {url})"),
}

INTRO = """# Scripts

Frequently used scripts. Every command below runs the script directly from the repo.

"""

ROW_RE = re.compile(r"^\| \[[^\]]+\]\(([^)]+)\) \| (.*) \| `[^`]*` \|$")
DESC_START_RE = re.compile(r"^#\s*Description\s*:\s*(.*)$")
DESC_CONT_RE = re.compile(r"^#\s{2,}(\S.*)$")


def read_existing_descriptions(text):
    """Return {relative_path: description} from the generated block."""
    found = {}
    if BEGIN not in text or END not in text:
        return found
    block = text.split(BEGIN, 1)[1].split(END, 1)[0]
    for line in block.splitlines():
        match = ROW_RE.match(line)
        if match:
            desc = match.group(2).replace("\\|", "|").strip()
            if desc and desc != TODO:
                found[match.group(1)] = desc
    return found


def header_description(path):
    """First sentence of the '# Description :' header field, or ''."""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    parts = []
    for line in lines[:HEADER_LINES]:
        if not parts:
            match = DESC_START_RE.match(line)
            if match:
                parts.append(match.group(1).strip())
            continue
        cont = DESC_CONT_RE.match(line)
        if not cont:
            break
        parts.append(cont.group(1).strip())
    text = " ".join(p for p in parts if p)
    # Keep the table readable: first sentence only.
    return re.split(r"\.\s+(?=[A-Z])", text, maxsplit=1)[0].rstrip(".") + "." if text else ""


def collect_scripts():
    """Return {relative_dir: [relative_file_path, ...]} sorted."""
    groups = {}
    for top, (ext, _) in SOURCES.items():
        base = ROOT / top
        if not base.is_dir():
            continue
        for path in sorted(base.rglob(f"*{ext}")):
            rel = path.relative_to(ROOT).as_posix()
            groups.setdefault(Path(rel).parent.as_posix(), []).append(rel)
    return dict(sorted(groups.items()))


def build_block(existing):
    out = []
    for directory, files in collect_scripts().items():
        level = "##" if "/" not in directory else "###"
        out.append(f"{level} {directory}\n")
        out.append("| Script | Description | Run |")
        out.append("|---|---|---|")
        for rel in files:
            top = rel.split("/", 1)[0]
            command = SOURCES[top][1].format(url=RAW_BASE + rel)
            desc = existing.get(rel) or header_description(ROOT / rel) or TODO
            desc = desc.replace("|", "\\|")
            out.append(f"| [{Path(rel).name}]({rel}) | {desc} | `{command}` |")
        out.append("")
    return "\n".join(out)


def render(text):
    existing = read_existing_descriptions(text)
    block = f"{BEGIN}\n\n{build_block(existing)}\n{END}"
    if BEGIN in text and END in text:
        head = text.split(BEGIN, 1)[0]
        tail = text.split(END, 1)[1]
        return head + block + tail
    return (text or INTRO) + ("\n" if text and not text.endswith("\n") else "") + block + "\n"


def main():
    current = README.read_text(encoding="utf-8") if README.exists() else ""
    updated = render(current)
    if "--check" in sys.argv[1:]:
        if updated != current:
            print("README.md is out of date. Run: python3 lib/gen_readme.py", file=sys.stderr)
            diff = difflib.unified_diff(
                current.splitlines(),
                updated.splitlines(),
                "README.md (committed)",
                "README.md (expected)",
                lineterm="",
            )
            for line in list(diff)[:60]:
                print(line, file=sys.stderr)
            return 1
        return 0
    if updated != current:
        with open(README, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(updated)
        print("README.md updated")
    else:
        print("README.md already up to date")
    return 0


if __name__ == "__main__":
    sys.exit(main())
