#!/usr/bin/env python3
"""Publish a tested build under a unique candidate tag without moving SHA aliases."""
import hashlib
import json
import os
import re
import subprocess

from registry import IMAGE, Registry


def publish(source, run_id, attempt, registry):
    assert re.fullmatch(r'[0-9a-f]{40}', source), 'Full source SHA required'
    assert re.fullmatch(r'[1-9]\d*', run_id) and re.fullmatch(r'[1-9]\d*', attempt), 'Run and attempt required'
    candidate = f'sha-{source}-run-{run_id}-{attempt}'
    assert registry.manifest(candidate, missing_ok=True) is None, 'Candidate tag already exists; rerun workflow with a new attempt'
    subprocess.run(['docker', 'tag', 'keila:ci', f'{IMAGE}:{candidate}'], check=True)
    subprocess.run(['docker', 'push', f'{IMAGE}:{candidate}'], check=True)
    raw = registry.manifest(candidate)
    digest = 'sha256:' + hashlib.sha256(raw).hexdigest()
    config_id = subprocess.check_output(['docker', 'image', 'inspect', 'keila:ci', '--format', '{{.Id}}'], text=True).strip()
    assert json.loads(raw)['config']['digest'] == config_id, 'Published manifest does not match tested local image'
    canonical = f'sha-{source}'
    previous = registry.manifest(canonical, missing_ok=True)
    if previous is None:
        subprocess.run(['docker', 'buildx', 'imagetools', 'create', '--prefer-index=false',
                        '--tag', f'{IMAGE}:{canonical}', f'{IMAGE}@{digest}'], check=True)
        assert registry.manifest(canonical) == raw, 'Source alias mismatch'
    elif previous != raw:
        print('Existing source SHA alias preserved; promote this build using its unique candidate tag.')
    return candidate, digest


def main():
    source = os.environ['SOURCE_SHA']
    tag, digest = publish(source, os.environ['GITHUB_RUN_ID'], os.environ['GITHUB_RUN_ATTEMPT'], Registry())
    summary = f"""### Tested ARM64 image
Source: {source}
Candidate tag: {IMAGE}:{tag}
Deploy by digest: {IMAGE}@{digest}
Build flags: WITH_EXTRA=0, KEILA_CLOUD=0
Tests, startup/restart and isolated SMTP proofs passed. Publishing does not deploy.
Existing SHA/release aliases are preserved. Record this candidate in ops/release.json.
"""
    print(summary)
    with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as output:
        output.write(summary)


if __name__ == '__main__':
    main()
