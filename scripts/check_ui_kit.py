#!/usr/bin/env python3
"""Prevent new feature-level visual debt while migrating legacy screens.

The checked-in baseline is a multiset of exact normalized offending lines.
Removing an occurrence is allowed, adding/replacing one is not. New screens
start with an empty allowance. The baseline is not automatically rewritten.
"""
from collections import Counter
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / 'docs/obsidian/ui_debt.json'
RULES = {
    'literal-color': re.compile(r'\b(?:Color\s*\(\s*0[xX]|Color\.from(?:ARGB|RGBO)\s*\(|Colors\.(?!transparent\b)[A-Za-z]+)'),
    'literal-radius': re.compile(r'\b(?:BorderRadius\.circular|Radius\.circular)\s*\(\s*\d'),
    'literal-spacing': re.compile(r'\b(?:EdgeInsets(?:Directional)?\.(?:all|symmetric|only|fromLTRB|fromSTEB)|SizedBox(?:\.square)?)\s*\([^\n]*(?:\b(?:width|height|dimension|horizontal|vertical|left|right|top|bottom|start|end):\s*\d|\(\s*\d)'),
    'direct-button': re.compile(r'\b(?:FilledButton(?:\.icon)?|OutlinedButton(?:\.icon)?|ElevatedButton(?:\.icon)?|TextButton(?:\.icon)?|IconButton(?:\.filled|\.outlined|\.filledTonal)?|ActionChip|FilterChip|ChoiceChip)\s*\('),
    'inline-font-size': re.compile(r'\bfontSize:\s*\d'),
    'ad-hoc-duration': re.compile(r'\bDuration\s*\(\s*(?:milliseconds|microseconds):\s*\d'),
}
def scan():
    found = {}
    for file in sorted((ROOT / 'flutter/lib/features').rglob('*.dart')):
        path = str(file.relative_to(ROOT))
        hits = Counter()
        for line in file.read_text().splitlines():
            normalized = ' '.join(line.split())
            if not normalized or normalized.startswith('//'):
                continue
            for kind, regex in RULES.items():
                if regex.search(normalized):
                    hits[kind + ': ' + normalized] += 1
        if hits:
            found[path] = dict(sorted(hits.items()))
    return found

def main():
    found = scan()
    if sys.argv[1:] == ['--initialize']:
        if BASELINE.exists():
            sys.exit('Baseline already exists; review and remove debt manually.')
        BASELINE.write_text(json.dumps(found, indent=2, ensure_ascii=False) + '\n')
        return
    if sys.argv[1:]:
        sys.exit('Usage: check_ui_kit.py [--initialize]')
    baseline = json.loads(BASELINE.read_text())
    failures = []
    for path, hits in found.items():
        for line, count in (Counter(hits) - Counter(baseline.get(path, {}))).items():
            failures.append(f'{path}: {line} (+{count})')
    # Reject dependencies of the independent UI package on the application.
    for file in (ROOT / 'flutter/packages/kiyora_ui/lib').rglob('*.dart'):
        for i, line in enumerate(file.read_text().splitlines(), 1):
            if re.search(r"^\s*(?:import|export)\s+['\"](?:package:kiyora/|package:flutter_rust_bridge/|dart:io|package:http/)", line):
                failures.append(f'{file.relative_to(ROOT)}:{i}: non-presentation dependency')
    if failures:
        print('\n'.join(failures), file=sys.stderr)
        sys.exit('Use kiyora_ui components/tokens; extend the kit and gallery first.')
    print('UI architecture gate passed; existing visual debt:', sum(sum(v.values()) for v in found.values()))
if __name__ == '__main__':
    main()
