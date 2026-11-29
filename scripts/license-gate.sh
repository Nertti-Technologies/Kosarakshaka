#!/bin/sh
# Licence gate: fails if anything third-party entered the build without approval.
# Checks Swift Package Manager pins and any vendored source folder.
set -eu
cd "$(dirname "$0")/.."
exec python3 - <<'PY'
import json, os, sys, glob
policy = json.load(open('license-policy.json'))
approved = {p['identity']: p for p in policy['approvedPackages']}
problems = []
for resolved in glob.glob('**/Package.resolved', recursive=True):
    if '.build/' in resolved or 'archive/' in resolved: continue
    pins = json.load(open(resolved)).get('pins', [])
    for pin in pins:
        ident = pin.get('identity') or pin.get('package')
        p = approved.get(ident)
        if not p: problems.append(f"{ident}: Swift package is not approved in license-policy.json")
        elif p['license'] not in policy['allowedLicenses'] and not p.get('ownerApproved'):
            problems.append(f"{ident}: licence {p['license']} needs owner approval")
# T-046: every licence bundled inside an approved package must be allowed too.
for ident, p in approved.items():
    for n in p.get('notices', []):
        if n.get('license') not in policy['allowedLicenses'] and not (n.get('ownerApproved') or p.get('ownerApproved')):
            problems.append(f"{ident} bundles {n.get('component')} under {n.get('license')}: not in allowedLicenses and not owner-approved")
for vendored in ('Vendor', 'ThirdParty', 'Sources/Vendor'):
    if os.path.isdir(vendored) and os.listdir(vendored):
        problems.append(f"{vendored}/ contains vendored code: add it to approvedPackages with its licence")
if problems:
    print('Licence gate FAILED:\n  ' + '\n  '.join(problems)); sys.exit(1)
print(f"Licence gate passed: {len(approved)} approved third-party packages; no unapproved packages or vendored code.")
PY
