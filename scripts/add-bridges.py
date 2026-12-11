#!/usr/bin/env python3
"""Append USB bridge IDs to bridges.json from an issue or from the command line.

Used by the "Device ID submission" workflow, with no model in the loop:

    add-bridges.py --body body.md --issue 22 --form-only --report report.md --pr-body pr.md

and by hand:

    add-bridges.py --id 1058:2621 --name "WD Elements"

New entries are plain SAT candidates ("verified": false). The driver's version in project.yml is
raised, because a new match is a driver change, and scripts/generate-bridges.py regenerates the
driver personalities and the app's list.

The issue text is untrusted. It is only ever read as data here: IDs must be exactly four hex
digits, names are cut down to a small set of characters, and nothing from the issue reaches a
shell. Text written for GitHub (the report and the pull request body) holds only those cleaned
values.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
MAX_IDS = 20
ID_FIELD = 'USB IDs'
NAME_FIELD = 'Device name'
HEX4 = '[0-9a-fA-F]{4}'
# One submitted line: 1058:2621, 0x1058:0x2621 or "1058 2621", then an optional name.
LINE = re.compile(rf'\s*(?:[-*]\s+)?`?(?:0x)?({HEX4})\s*[:\s]\s*(?:0x)?({HEX4})`?(?![0-9a-zA-Z:])(.*)')
# An ID anywhere in free text.
LOOSE = re.compile(rf'(?<![0-9a-zA-Z:])({HEX4}):({HEX4})(?![0-9a-zA-Z:])')


def clean_name(text):
    """Keep letters, digits, spaces and . _ + / ( ) & , - only; at most 60 characters."""
    text = re.sub(r'[^A-Za-z0-9 ._+/()&,-]', '', text)
    text = re.sub(r'\s+', ' ', text).strip(' -,._/&+')
    return text[:60].rstrip(' -,._/&+')


def excerpt(text):
    """A harmless piece of a rejected line, safe to show in a comment."""
    return re.sub(r'[^A-Za-z0-9 :._-]', '?', text.strip())[:40]


def sections(body):
    """Split an issue form's body into {heading: [lines]}."""
    found, current = {}, None
    for line in body.splitlines():
        heading = re.fullmatch(r'###\s+(.+?)\s*', line)
        if heading:
            current = found.setdefault(heading.group(1), [])
        elif current is not None:
            current.append(line)
    return found


def parse(body, form_only=False):
    """Return (requests, errors, is_form). A request is (vendor, product, name or '')."""
    form = sections(body)
    requests, errors = [], []
    if ID_FIELD in form:
        default = ' '.join(form.get(NAME_FIELD, []))
        default = '' if '_No response_' in default else clean_name(default)
        for line in form[ID_FIELD]:
            if not line.strip() or line.strip().startswith('```') or line.strip() == '_No response_':
                continue
            match = LINE.fullmatch(line)
            if not match:
                errors.append(f'`{excerpt(line)}` is not a USB ID. Write one per line as `vvvv:pppp`, four hex digits each.')
                continue
            requests.append((match.group(1).lower(), match.group(2).lower(), clean_name(match.group(3)) or default))
        return requests, errors, True
    if form_only:
        return [], [], False
    for match in LOOSE.finditer(body):
        requests.append((match.group(1).lower(), match.group(2).lower(), ''))
    return requests, errors, False


def plan(requests, bridges):
    """Sort requests into (new entries, already listed IDs, errors)."""
    listed = {(int(b['vendor'], 16), int(b['product'], 16)) for b in bridges}
    keys = {b['key'] for b in bridges}
    new, known, errors = [], [], []
    for vendor, product, name in requests:
        pair = f'{vendor}:{product}'
        ids = (int(vendor, 16), int(product, 16))
        if 0 in ids:
            errors.append(f'`{pair}` has a zero vendor or product ID.')
        elif ids in listed:
            if pair not in known and pair not in [f'{e["vendor"]}:{e["product"]}' for e in new]:
                known.append(pair)
        else:
            key = f'SAT{vendor}{product}'.upper()
            while key in keys:
                key += 'X'
            keys.add(key)
            listed.add(ids)
            new.append({'key': key, 'vendor': vendor, 'product': product,
                        'name': name or f'USB SATA bridge ({pair})', 'verified': False})
    if len(new) > MAX_IDS:
        errors.append(f'{len(new)} new IDs in one submission; the limit is {MAX_IDS}.')
    return new, known, errors


def append(new):
    """Add entries to the end of bridges.json, keeping its one-entry-per-line layout."""
    path = root / 'bridges.json'
    text = path.read_text()
    lines = ''.join(',\n    ' + json.dumps(e, separators=(',', ':')) for e in new)
    text, count = re.subn(r'\}\s*\]\s*\}\s*$', lambda m: '}' + lines + '\n  ]\n}\n', text)
    assert count == 1, 'bridges.json does not end with the bridges list'
    assert len(json.loads(text)['bridges']) >= len(new)
    path.write_text(text)


def bump_driver():
    """Raise the driver's patch version and build number: the second pair in project.yml."""
    path = root / 'project.yml'
    lines = path.read_text().splitlines(keepends=True)

    def second(name):
        at = [i for i, line in enumerate(lines) if line.strip().startswith(name + ':')]
        assert len(at) == 2, f'Expected an app and a driver {name} in project.yml'
        return at[1]

    i = second('MARKETING_VERSION')
    match = re.search(r'"(\d+)\.(\d+)\.(\d+)"', lines[i])
    assert match, 'Driver MARKETING_VERSION is not x.y.z'
    version = f'{match.group(1)}.{match.group(2)}.{int(match.group(3)) + 1}'
    lines[i] = lines[i].replace(match.group(0), f'"{version}"')
    i = second('CURRENT_PROJECT_VERSION')
    match = re.search(r'"(\d+)"', lines[i])
    assert match, 'Driver CURRENT_PROJECT_VERSION is not a number'
    lines[i] = lines[i].replace(match.group(0), f'"{int(match.group(1)) + 1}"')
    path.write_text(''.join(lines))
    return version


def table(new):
    rows = ['| USB ID | Name |', '| --- | --- |']
    return '\n'.join(rows + [f'| `{e["vendor"]}:{e["product"]}` | {e["name"]} |' for e in new])


def main():
    args = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    args.add_argument('--body', type=Path, help='file holding the issue text')
    args.add_argument('--id', action='append', default=[], metavar='VVVV:PPPP', help='an ID to add (repeatable)')
    args.add_argument('--name', default='', help='name for the --id entries')
    args.add_argument('--issue', type=int, help='issue number, for the report and the pull request text')
    args.add_argument('--form-only', action='store_true', help='ignore text that is not the issue form')
    args.add_argument('--report', type=Path, help='write the issue comment here')
    args.add_argument('--pr-body', type=Path, help='write the pull request text here')
    args.add_argument('--dry-run', action='store_true', help='change no files')
    args = args.parse_args()

    requests, errors, is_form = [], [], True
    if args.body:
        requests, errors, is_form = parse(args.body.read_text(errors='replace'), args.form_only)
    for pair in args.id:
        match = LINE.fullmatch(pair)
        if match and not match.group(3):
            requests.append((match.group(1).lower(), match.group(2).lower(), clean_name(args.name)))
        else:
            errors.append(f'`{excerpt(pair)}` is not a USB ID.')

    bridges = json.loads((root / 'bridges.json').read_text())['bridges']
    new, known, more = plan(requests, bridges)
    errors += more

    report = []
    if not is_form and args.form_only:
        status = 'ignored'
    elif errors:
        status = 'invalid'
        report += ['Nothing was added, because the submission has problems:', ''] + [f'- {e}' for e in errors]
        report += ['', 'Edit the issue to fix them and the check runs again.']
    elif not new:
        status = 'none'
        if known:
            report.append('Nothing to add: ' + ', '.join(f'`{p}`' for p in known) + ' already in the catalog.')
        else:
            report.append(f'No USB IDs found. Write one per line as `vvvv:pppp` under "{ID_FIELD}".')
    else:
        status = 'added'
        report += [f'Proposed {len(new)} new unverified SAT {"candidate" if len(new) == 1 else "candidates"}:', '', table(new)]
        if known:
            report += ['', 'Already in the catalog, so skipped: ' + ', '.join(f'`{p}`' for p in known) + '.']

    version = ''
    if status == 'added' and not args.dry_run:
        append(new)
        version = bump_driver()
        subprocess.run([sys.executable, str(root / 'scripts/generate-bridges.py')], check=True)

    pairs = ', '.join(f'{e["vendor"]}:{e["product"]}' for e in new)
    title = f'Add USB bridge {"candidate" if len(new) == 1 else "candidates"} {pairs}'
    if len(title) > 100:
        title = f'Add {len(new)} USB bridge candidates'
    if args.report:
        args.report.write_text('\n'.join(report) + '\n')
    if args.pr_body and status == 'added':
        closes = f'Closes #{args.issue}.\n\n' if args.issue else ''
        args.pr_body.write_text(
            f'{closes}Adds {len(new)} plain SAT bridge {"match" if len(new) == 1 else "matches"} as unverified candidates'
            f'{f" and raises the driver to {version}" if version else ""}.\n\n{table(new)}\n\n'
            'Generated by `scripts/add-bridges.py` from the issue form. The IDs and names were validated '
            'and no other text from the issue is used.\n')
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
            out.write(f'status={status}\ntitle={title if new else ""}\n')
    print(f'{status}: {pairs or "no new IDs"}')
    for line in report:
        print(line)
    return 0


if __name__ == '__main__':
    sys.exit(main())
