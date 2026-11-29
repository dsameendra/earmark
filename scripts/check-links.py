#!/usr/bin/env python3
"""Check that relative Markdown links and backticked repository paths in the docs point at files that exist.

Scans README, CONTRIBUTING, SECURITY, CLAUDE, CHANGELOG, .github and specs. Run from anywhere; exits 1 on a broken link.
"""
import re
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
files = subprocess.run(['git', 'ls-files', '*.md'], cwd=root, capture_output=True, text=True, check=True).stdout.splitlines()
scanned = [f for f in files if not f.startswith(('archive/', 'Packages/', 'fixtures/', 'NativeRuntime/'))]
link = re.compile(r'\[[^\]]*\]\(([^)\s]+)\)')
tick = re.compile(r'`((?:specs|scripts|docs|Brand|archive)/[A-Za-z0-9_./-]+\.[A-Za-z0-9]+)`')
broken = []
for name in scanned:
    path = root / name
    text = path.read_text(encoding='utf-8', errors='replace')
    for target in link.findall(text):
        if re.match(r'^[a-z]+:', target) or target.startswith('#'):
            continue
        rel = target.split('#')[0]
        if rel and not (path.parent / rel).exists():
            broken.append(f'{name}: link {target}')
    for target in tick.findall(text):
        if '<' in target or '*' in target:
            continue
        if not (root / target).exists():
            broken.append(f'{name}: path {target}')
for line in sorted(set(broken)):
    print(line)
print(f'{len(broken)} broken reference(s) in {len(scanned)} files')
sys.exit(1 if broken else 0)
