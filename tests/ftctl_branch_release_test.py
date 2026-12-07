import hashlib
from importlib.util import module_from_spec, spec_from_file_location
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
from urllib.error import HTTPError


PUBLISHER = Path(__file__).resolve().parents[1] / ".github/scripts/publish-ftctl-release.py"
spec = spec_from_file_location("publish_ftctl_release", PUBLISHER)
publisher = module_from_spec(spec)
spec.loader.exec_module(publisher)


def api_error(code, headers, message):
    return HTTPError("https://api.github.com", code, "", headers, io.BytesIO(message))


class BranchReleaseTest(unittest.TestCase):
    def test_secondary_limit_honors_retry_after(self):
        limit = api_error(429, {"Retry-After": "73"}, b'{"message":"secondary rate limit"}')
        with patch.object(publisher, "urlopen", side_effect=[limit, io.BytesIO(b'{"id": 2}')]), \
                patch.object(publisher.time, "sleep") as sleep:
            self.assertEqual({"id": 2}, publisher.GitHubRelease("dummy").request("GET", publisher.API))
        sleep.assert_called_once_with(73)

    def test_primary_limit_waits_for_reset_and_secondary_uses_backoff(self):
        primary = api_error(403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1050"}, b"")
        secondary = api_error(403, {}, b"")
        self.assertEqual(51, publisher.retry_delay(primary, "", 0, 1000))
        self.assertEqual(120, publisher.retry_delay(secondary, "Secondary rate limit", 1, 1000))

    def test_permission_denial_is_not_retried(self):
        forbidden = api_error(403, {}, b'{"message":"Resource not accessible by integration"}')
        with patch.object(publisher, "urlopen", side_effect=forbidden) as open_url, \
                patch.object(publisher.time, "sleep") as sleep:
            with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
                publisher.GitHubRelease("dummy").request("GET", publisher.API)
        open_url.assert_called_once()
        sleep.assert_not_called()

    def test_existing_matching_asset_is_preserved_and_changed_asset_is_verified(self):
        git = Mock()
        release = {"id": 1, "tag_name": "dev-branch-qa-ftctl-latest", "name": "QA",
                   "target_commitish": "commit", "prerelease": True, "draft": True, "html_url": "draft"}
        digest = "sha256:" + hashlib.sha256(b"artifact").hexdigest()
        git.pages.side_effect = [[release], [
            {"id": 12, "name": "same.rpm", "state": "uploaded", "digest": digest},
            {"id": 13, "name": "changed.rpm", "state": "uploaded", "digest": "old"},
        ]]
        git.request.side_effect = [None, {"state": "uploaded", "digest": digest}]
        with tempfile.TemporaryDirectory() as root:
            paths = [Path(root) / name for name in ("same.rpm", "changed.rpm")]
            for path in paths:
                path.write_bytes(b"artifact")
            publisher.publish(git, "owner/repo", release["tag_name"], "QA", "commit", True, paths)
        self.assertEqual(2, git.request.call_count)
        self.assertEqual(("DELETE", f"{publisher.API}/repos/owner/repo/releases/assets/13"),
                         git.request.call_args_list[0].args)
        self.assertIn("name=changed.rpm", git.request.call_args_list[1].args[1])
