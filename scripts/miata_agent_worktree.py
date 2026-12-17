#!/usr/bin/env python3
"""Node-side MIATA Agent workspace adapter. Use only a pre-registered repo/root.
No automatic merge, cleanup, shell interpolation, or production checkout edits."""
from pathlib import Path
import subprocess
import uuid
import json
import argparse
import re

def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), *args], check=True,
                          text=True, capture_output=True, timeout=60).stdout.strip()

def prepare(repo, root, run, worker, base):
    repo = Path(repo).resolve(strict=True)
    root = Path(root).resolve()
    run = str(uuid.UUID(run)); worker = str(uuid.UUID(worker))
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", base):
        raise ValueError("Require an exact pinned commit SHA")
    if git(repo, "rev-parse", "--show-toplevel") != str(repo):
        raise ValueError("Require registered repository root")
    if repo == root or repo in root.parents or root in repo.parents:
        raise ValueError("Worktree root must be outside the repository")
    if git(repo, "rev-parse", "--verify", base + "^{commit}") != base:
        raise ValueError("Base is not the pinned commit")
    parent = root / run
    parent.mkdir(parents=True, exist_ok=True)
    if parent.resolve() != parent:
        raise ValueError("Symlinked run root")
    target = parent / worker
    branch = "miata-agent/" + run + "/" + worker
    if target.exists() or target.is_symlink():
        raise FileExistsError("Existing worktree requires reconciliation")
    git(repo, "worktree", "add", "-b", branch, str(target), base)
    if git(target, "rev-parse", "HEAD") != base:
        raise RuntimeError("Worktree base verification failed")
    return {"path": str(target), "branch": branch, "base": base,
            "run": run, "worker": worker, "mergeRequired": True}

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--repo", required=True)
    p.add_argument("--root", required=True)
    p.add_argument("--run", required=True)
    p.add_argument("--worker", required=True)
    p.add_argument("--base", required=True)
    a = p.parse_args()
    print(json.dumps(prepare(a.repo, a.root, a.run, a.worker, a.base)))

