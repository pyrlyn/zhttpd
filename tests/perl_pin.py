#!/usr/bin/env python3
"""Check that the Perl pin refers to a relocatable-perl release, not an upstream Perl release."""
import json
import re
import sys
import tomllib
from pathlib import Path

root = Path(__file__).resolve().parent.parent
# skaji/relocatable-perl tags: <perl major>.<minor>.<patch>.<packaging revision>.
RELOCATABLE_PERL = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+")

def problems(version, renovate):
    found = []
    if not RELOCATABLE_PERL.fullmatch(version):
        found.append(f"perl {version!r} is not a relocatable-perl version (expected four numeric components)")
    rules = [
        r for r in renovate.get("packageRules", [])
        if "perl" in r.get("matchDepNames", []) and "mise" in r.get("matchManagers", [])
    ]
    if not any(r.get("packageName") == "skaji/relocatable-perl" and r.get("datasource") == "github-releases" for r in rules):
        found.append("Renovate must look up perl versions from skaji/relocatable-perl releases")
    return found

def main():
    mise = tomllib.loads((root / "mise.toml").read_text())
    renovate = json.loads((root / "renovate.json").read_text())
    assert problems("5.45.6", renovate), "upstream Perl version must be rejected"
    assert problems("5.44.0.1", {}), "missing Renovate override must be rejected"
    assert not problems("5.44.0.1", renovate), problems("5.44.0.1", renovate)
    found = problems(mise["tools"]["perl"], renovate)
    for problem in found:
        print(problem, file=sys.stderr)
    if found:
        return 1
    print("Perl pin and Renovate configuration are valid")
    return 0

if __name__ == "__main__":
    sys.exit(main())
