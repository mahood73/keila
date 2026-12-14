#!/usr/bin/env python3
"""Promote a successfully tested ARM64 SHA manifest to a permanent release tag."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
REPOSITORY = 'mahood73/keila'
IMAGE = f'ghcr.io/{REPOSITORY}'
ACCEPT = 'application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json'


def fetch(url, headers=None, missing_ok=False):
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=30) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        if missing_ok and error.code == 404:
            return None
        raise SystemExit(f'HTTP {error.code} checking {url}') from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ref', required=True, help='keila-v<upstream>-hoodhaus-followups.<revision>')
    parser.add_argument('--publish', action='store_true', help='Create missing alias after all checks')
    args = parser.parse_args()
    release = json.loads((ROOT / 'ops/release.json').read_text())
    upstream, revision, source, digest = (release[k] for k in ('upstream', 'revision', 'source', 'digest'))
    assert re.fullmatch(r'\d+\.\d+\.\d+', upstream), 'Stable upstream version required'
    assert type(revision) is int and revision > 0, 'Positive fork revision required'
    assert re.fullmatch(r'[0-9a-f]{40}', source), 'Full source SHA required'
    assert re.fullmatch(r'sha256:[0-9a-f]{64}', digest), 'Manifest digest required'
    tag = f'{upstream}-hoodhaus-followups.{revision}'
    assert args.ref == f'keila-v{tag}', 'Git release tag must match ops/release.json'
    # The release commit records a promotion; the image source is the tested SHA.
    subprocess.run(['git', 'merge-base', '--is-ancestor', source, 'HEAD'], cwd=ROOT, check=True)
    project = subprocess.check_output(['git', 'show', f'{source}:mix.exs'], cwd=ROOT, text=True)
    assert f'version: "{upstream}"' in project, 'Image source has a different upstream version'
    subprocess.run(['git', 'cat-file', '-e', f'{source}:lib/keila/mailings/welcome_sequence.ex'], cwd=ROOT, check=True)
    headers = {'Accept': 'application/vnd.github+json'}
    if os.environ.get('GH_TOKEN'):
        headers['Authorization'] = f"Bearer {os.environ['GH_TOKEN']}"
    runs = json.loads(fetch(f'https://api.github.com/repos/{REPOSITORY}/actions/runs?head_sha={source}&event=push&status=success&per_page=100', headers))['workflow_runs']
    assert any(run['head_sha'] == source and run['path'] == '.github/workflows/ci.yml'
               and run['name'] == 'ARM64 image' and run['conclusion'] == 'success' for run in runs), 'No successful ARM64 publication CI for this source'
    token = json.loads(fetch(f'https://ghcr.io/token?service=ghcr.io&scope=repository:{REPOSITORY}:pull'))['token']
    registry_headers = {'Authorization': f'Bearer {token}', 'Accept': ACCEPT}

    def manifest(ref, missing_ok=False):
        return fetch(f'https://ghcr.io/v2/{REPOSITORY}/manifests/{ref}', registry_headers, missing_ok)

    raw = manifest(digest)
    assert 'sha256:' + hashlib.sha256(raw).hexdigest() == digest, 'Source manifest digest mismatch'
    assert manifest(f'sha-{source}') == raw, 'SHA tag does not identify the reviewed artifact'
    data = json.loads(raw)
    assert data.get('mediaType') in ACCEPT.split(', '), 'Single image manifest required; do not wrap it in an index'
    config_raw = fetch(f"https://ghcr.io/v2/{REPOSITORY}/blobs/{data['config']['digest']}", registry_headers)
    assert 'sha256:' + hashlib.sha256(config_raw).hexdigest() == data['config']['digest'], 'Config digest mismatch'
    config = json.loads(config_raw)
    assert config['os'] == 'linux' and config['architecture'] == 'arm64', 'Native ARM64 image required'
    labels = config['config']['Labels']
    assert labels['org.opencontainers.image.source'] == f'https://github.com/{REPOSITORY}', 'Wrong source repository'
    assert labels['org.opencontainers.image.revision'] == source, 'Wrong image source revision'
    existing = manifest(tag, missing_ok=True)
    assert existing is None or existing == raw, 'Refusing to move an existing release tag'
    print(f'Verified {IMAGE}:{tag}@{digest}; source {source}; successful CI; linux/arm64')
    if args.publish and existing is None:
        subprocess.run(['docker', 'buildx', 'imagetools', 'create', '--prefer-index=false',
                        '--tag', f'{IMAGE}:{tag}', f'{IMAGE}@{digest}'], check=True)
        assert manifest(tag) == raw, 'Published release manifest differs'
        print('Published permanent release alias; original digest and SHA tag preserved.')
    elif existing is not None:
        print('Release alias already matches; no write required.')
    else:
        print('Release alias is absent; verification only, no registry write.')


if __name__ == '__main__':
    main()
