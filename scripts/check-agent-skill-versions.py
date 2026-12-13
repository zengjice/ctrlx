#!/usr/bin/env python3
"""Require skill-package version bumps when shared payload changes since --base.

Run before commit with the default HEAD, or pass the PR/commit base explicitly.
Independent ctrlx-hooks packages are intentionally not part of this check.
"""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys


PACKAGES = [
    "plugin/ctrlx/.claude-plugin/plugin.json",
    "plugin/codex/ctrlx/.codex-plugin/plugin.json",
    "plugin/traex/ctrlx/.codex-plugin/plugin.json",
    "plugins/antigravity/plugin.json",  # Native agy package includes shared skills.
]


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True)


def version(text):
    value = json.loads(text)["version"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", value):
        raise ValueError(f"Invalid package version: {value}")
    return tuple(map(int, value.split(".")))


def check(root, base):
    changed = git(root, "diff", "--name-only", base, "--", "plugin/ctrlx/skills")
    added = git(root, "ls-files", "--others", "--exclude-standard", "--", "plugin/ctrlx/skills")
    if not changed and not added:
        return []
    failures = []
    for path in PACKAGES:
        previous = version(git(root, "show", f"{base}:{path}"))
        current = version((root / path).read_text())
        if current <= previous:
            failures.append(f"{path}: shared skills changed; bump the skill package version above {'.'.join(map(str, previous))}")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="HEAD")
    args = parser.parse_args()
    root = Path(git(Path.cwd(), "rev-parse", "--show-toplevel").strip())
    try:
        failures = check(root, args.base)
    except (subprocess.CalledProcessError, ValueError, KeyError) as error:
        print(f"Could not check Agent skill versions: {error}", file=sys.stderr)
        return 1
    for failure in failures:
        print(failure, file=sys.stderr)
    return bool(failures)


if __name__ == "__main__":
    sys.exit(main())
