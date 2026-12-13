"""Merge a JSON patch into a JSON config file, keeping everything the file already has.

    python json-merge.py <target.json> <patch.json> [--dry-run]

Objects merge key by key (the patch wins on the same key); lists and plain values are replaced. An existing file
is copied to <name>.tqwen4-bak-<time> before it changes; a merge that would leave the file exactly as it is writes
nothing. A file that is not plain JSON (comments, a syntax error) is never rewritten: the merge stops with exit 3.
Prints one JSON line: {"action": created|merged|unchanged|would_create|would_merge, "path": ..., "backup": ...}.
"""

from __future__ import annotations

import json
import shutil
import sys
import time
from pathlib import Path


def merge(old, new):
    if isinstance(old, dict) and isinstance(new, dict):
        out = dict(old)
        for k, v in new.items():
            out[k] = merge(old[k], v) if k in old else v
        return out
    return new


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    dry = "--dry-run" in argv
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    target, patch_path = Path(args[0]), Path(args[1])
    patch = json.loads(patch_path.read_text(encoding="utf-8-sig"))
    existed = target.is_file()
    old = {}
    if existed:
        raw = target.read_text(encoding="utf-8-sig")
        try:
            old = json.loads(raw) if raw.strip() else {}
        except ValueError as e:
            print(json.dumps({"action": "refused", "path": str(target),
                              "error": f"not plain JSON ({e}); fix or move it, then run again"}))
            return 3
        if not isinstance(old, dict):
            print(json.dumps({"action": "refused", "path": str(target), "error": "the file is not a JSON object"}))
            return 3
    merged = merge(old, patch)
    if existed and merged == old:
        print(json.dumps({"action": "unchanged", "path": str(target), "backup": None}))
        return 0
    action = "merged" if existed else "created"
    backup = target.with_name(target.name + ".tqwen4-bak-" + time.strftime("%Y%m%d-%H%M%S")) if existed else None
    if dry:
        print(json.dumps({"action": "would_" + action[:-1] if action == "created" else "would_merge",
                          "path": str(target), "backup": str(backup) if backup else None}))
        return 0
    target.parent.mkdir(parents=True, exist_ok=True)
    if backup:
        shutil.copy2(target, backup)
    tmp = target.with_name(target.name + ".tqwen4-tmp")
    tmp.write_text(json.dumps(merged, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    tmp.replace(target)
    print(json.dumps({"action": action, "path": str(target), "backup": str(backup) if backup else None}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
