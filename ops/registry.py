"""Read-only public GHCR manifest access shared by build publication and promotion."""
import json
import urllib.error
import urllib.request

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


class Registry:
    def __init__(self):
        token = json.loads(fetch(f'https://ghcr.io/token?service=ghcr.io&scope=repository:{REPOSITORY}:pull'))['token']
        self.headers = {'Authorization': f'Bearer {token}', 'Accept': ACCEPT}

    def manifest(self, ref, missing_ok=False):
        return fetch(f'https://ghcr.io/v2/{REPOSITORY}/manifests/{ref}', self.headers, missing_ok)

    def blob(self, digest):
        return fetch(f'https://ghcr.io/v2/{REPOSITORY}/blobs/{digest}', self.headers)
