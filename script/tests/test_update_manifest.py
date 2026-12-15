import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "update_manifest.py"


class UpdateManifestTests(unittest.TestCase):
  def setUp(self):
    temporary = tempfile.TemporaryDirectory(prefix="mono-deck manifest tests ")
    self.addCleanup(temporary.cleanup)
    self.installer = Path(temporary.name) / "MonoDeck-2.0.0-arm64.dmg"
    self.installer.write_bytes(b"abc")

  def test_manifest_urls_use_the_environment_repository(self):
    result = self.run_manifest("v2.0.0", repository="ExampleOrg/renamed-fork")
    self.assertEqual(result.returncode, 0, result.stderr)
    manifest = json.loads(result.stdout)
    releases = "https://github.com/ExampleOrg/renamed-fork/releases"
    self.assertEqual(manifest["html_url"], f"{releases}/tag/v2.0.0")
    self.assertEqual(manifest["assets"][0]["browser_download_url"],
                     f"{releases}/download/v2.0.0/{self.installer.name}")

  def test_missing_or_invalid_repository_is_rejected_without_a_manifest(self):
    for repository in (None, "example/../other"):
      with self.subTest(repository=repository):
        result = self.run_manifest("v2.0.0", repository=repository)
        self.assert_rejected(result, "GITHUB_REPOSITORY")

  def test_mismatched_installer_name_is_rejected_without_a_manifest(self):
    self.assert_rejected(self.run_manifest("v3.0.0"), "Installer filename does not match the release tag.")

  def test_empty_installer_is_rejected_without_a_manifest(self):
    self.installer.write_bytes(b"")
    self.assert_rejected(self.run_manifest("v2.0.0"), "Installer is empty.")

  def assert_rejected(self, result, reason):
    self.assertNotEqual(result.returncode, 0)
    self.assertEqual(result.stdout, "")
    self.assertIn(reason, result.stderr)

  def run_manifest(self, tag, repository="ExampleOrg/main"):
    return subprocess.run(
      [sys.executable, "-B", str(SCRIPT), tag, str(self.installer)],
      text=True, capture_output=True, timeout=10,
      env={} if repository is None else {"GITHUB_REPOSITORY": repository},
    )
