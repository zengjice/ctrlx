#!/usr/bin/env python3
"""Select a persistent detached checkout for releases. Never commit, tag or publish."""
import argparse
import contextlib
import fcntl
from pathlib import Path
import subprocess
import sys

from local_build import RELEASE_LOCK_REASON, git_worktrees, validate_path, worktree_lock


def git(root, *args):
    return subprocess.check_output(["git", "-C", root, *args], text=True).rstrip("\n")


def require_clean(path):
    if git(path, "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"):
        raise ValueError(f"Release worktree has local changes: {path}")


def require_detached(path, info):
    if "detached" not in info or ("locked" in info and info["locked"] != RELEASE_LOCK_REASON):
        raise ValueError(f"Expected a detached worktree without another lock: {path}")


def prepare(root, ref, adopt):
    entries = git_worktrees(root)
    primary = next(iter(entries))
    registered = [p for p, info in entries.items() if info.get("locked") == RELEASE_LOCK_REASON]
    if len(registered) > 1:
        raise ValueError("Multiple persistent release worktrees are registered.")
    parent = primary / ".worktrees"
    if adopt is not None and (not adopt or Path(adopt).name != adopt or adopt in (".", "..")):
        raise ValueError("--adopt expects one directory name under .worktrees.")
    if registered and adopt and registered[0] != parent / adopt:
        raise ValueError(f"Already registered: {registered[0]}")
    path = registered[0] if registered else parent / (adopt or "release")
    if path.parent != parent:
        raise ValueError(f"Expected a linked worktree under {parent}")
    validate_path(primary, path)
    target = git(root, "rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}") if ref else None
    if not registered and not adopt:
        if not target:
            raise ValueError("No release worktree. Use --prepare REF or --adopt NAME.")
        if path in entries or path.exists():
            raise ValueError(f"Refusing to take over {path}. Inspect it before using --adopt.")
        git(primary, "check-ignore", "-q", "--", ".worktrees/release/")
        git(primary, "worktree", "add", "--detach", "--lock", "--reason", RELEASE_LOCK_REASON, path, target)
        return path

    if path not in entries or not path.is_dir() or git(path, "rev-parse", "--show-toplevel") != str(path):
        raise ValueError(f"Missing linked release worktree: {path}")
    if not ref and not adopt:
        return path
    require_detached(path, entries[path])
    with worktree_lock(path), contextlib.ExitStack() as locks:
        info = git_worktrees(primary)[path]
        require_detached(path, info)
        require_clean(path)
        if adopt and "locked" not in info:
            git(primary, "worktree", "lock", "--reason", RELEASE_LOCK_REASON, path)
        if target:
            for marker in (path / "dist/qcloud-release").glob("*/publish.lock"):
                validate_path(path, marker)
                lock = locks.enter_context(marker.open("r"))
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError as error:
                    raise ValueError(f"Publication in progress: {marker.parent}") from error
        if target and target != info["HEAD"]:
            if not git(path, "for-each-ref", "--contains=HEAD", "--count=1", "--format=%(refname)"):
                raise ValueError("Keep the detached release commit on a branch or tag before switching.")
            git(path, "switch", "--detach", "--no-overwrite-ignore", target)
            require_clean(path)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--path", action="store_true", help="Print the registered path without switching")
    action.add_argument("--adopt", metavar="NAME", help="Register an existing clean .worktrees/NAME in place")
    action.add_argument("--prepare", metavar="REF", help="Create or reuse the release worktree at a committed ref")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    if args.path:
        print(prepare(root, None, None))
        return
    # Serialize competing first-time registrations even from different linked worktrees.
    common = git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
    with (Path(common) / "ctrlx-release.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print(prepare(root, args.prepare, args.adopt))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"ERROR: {error}")
