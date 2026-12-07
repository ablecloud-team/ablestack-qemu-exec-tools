"""Publish a branch RPM release without replacing assets that already match."""
import hashlib
import json
import os
from pathlib import Path
import time
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


API = "https://api.github.com"
UPLOADS = "https://uploads.github.com"
MAX_RETRIES = 3


def retry_delay(error, message, retry, now):
    if error.code not in (403, 429):
        return None
    retry_after = error.headers.get("Retry-After", "")
    primary_exhausted = error.headers.get("X-RateLimit-Remaining") == "0"
    if not (error.code == 429 or primary_exhausted or retry_after or "rate limit" in message.lower()):
        return None
    if retry_after.isdecimal():
        return max(int(retry_after), 1)
    reset = error.headers.get("X-RateLimit-Reset", "")
    if primary_exhausted and reset.isdecimal():
        return max(int(reset) - int(now) + 1, 1)
    return 60 * (2 ** retry)


class GitHubRelease:
    def __init__(self, token):
        self.headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "User-Agent": "ablestack-ftctl-release",
            "X-GitHub-Api-Version": "2022-11-28",
        }

    def request(self, method, url, *, payload=None, data=None):
        headers = self.headers.copy()
        if payload is not None:
            data = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"
        elif data is not None:
            headers["Content-Type"] = "application/octet-stream"

        request = Request(url, data=data, headers=headers, method=method)
        for retry in range(MAX_RETRIES + 1):
            if method != "GET":
                time.sleep(1.5)
            try:
                with urlopen(request, timeout=60) as response:
                    body = response.read()
                return json.loads(body) if body else None
            except HTTPError as error:
                try:
                    message = json.loads(error.read()).get("message", "")
                except (UnicodeDecodeError, ValueError, AttributeError):
                    message = ""
                wait = retry_delay(error, message, retry, time.time())
                if wait is None or retry == MAX_RETRIES or wait > 300:
                    raise RuntimeError(f"GitHub {method} returned HTTP {error.code}") from None
                print(f"GitHub rate limit on {method}. Retrying in {wait} seconds.", flush=True)
                time.sleep(wait)

    def pages(self, url):
        page = 1
        while True:
            rows = self.request("GET", f"{url}?per_page=100&page={page}")
            yield from rows
            if len(rows) < 100:
                break
            page += 1


def publish(github, repository, tag, name, source_commit, draft, paths):
    releases = f"{API}/repos/{repository}/releases"
    release = next((item for item in github.pages(releases) if item["tag_name"] == tag), None)
    metadata = {"name": name, "target_commitish": source_commit, "prerelease": True}
    if release is None:
        release = github.request("POST", releases, payload={**metadata, "tag_name": tag, "draft": True})

    release_id = release["id"]
    release_url = f"{releases}/{release_id}"
    assets = {asset["name"]: asset for asset in github.pages(f"{release_url}/assets")}
    for path in paths:
        data = path.read_bytes()
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        existing = assets.get(path.name)
        if existing and existing["state"] == "uploaded" and existing.get("digest") == digest:
            print(f"Kept verified asset {path.name}", flush=True)
            continue
        if existing:
            github.request("DELETE", f"{releases}/assets/{existing['id']}")
        upload_url = f"{UPLOADS}/repos/{repository}/releases/{release_id}/assets"
        asset = github.request("POST", f"{upload_url}?{urlencode({'name': path.name})}", data=data)
        if asset["state"] != "uploaded" or asset.get("digest") != digest:
            raise RuntimeError(f"GitHub did not confirm the contents of {path.name}")
        print(f"Published verified asset {path.name}", flush=True)

    requested = {**metadata, "draft": draft}
    if any(release.get(key) != value for key, value in requested.items()):
        release = github.request("PATCH", release_url, payload=requested)
    print(f"FTCTL branch release verified: {release['html_url']}", flush=True)


def main():
    root = Path("release")
    rpm_dir = root / "ftctl-rpm-rocky9.6"
    rpm_files = sorted(path for path in rpm_dir.iterdir() if path.is_file())
    if not any(path.name.startswith("ablestack_vm_ftctl-") and path.suffix == ".rpm" for path in rpm_files):
        raise RuntimeError("The uploaded FTCTL artifact does not contain its RPM")
    paths = [root / "DEV-RELEASE.txt", root / "SHA256SUMS", *rpm_files]
    publish(GitHubRelease(os.environ["GITHUB_TOKEN"]), os.environ["GITHUB_REPOSITORY"],
            os.environ["FTCTL_RELEASE_TAG"], os.environ["FTCTL_RELEASE_NAME"],
            os.environ["FTCTL_SOURCE_COMMIT"], os.environ["FTCTL_RELEASE_DRAFT"] == "true", paths)


if __name__ == "__main__":
    main()
