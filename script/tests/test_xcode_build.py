import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT_DIRECTORY = Path(__file__).resolve().parents[1]
REVISION = "1" * 40
PLUGIN = {"fingerprint": REVISION, "packageIdentity": "swiftterm", "targetName": "SwiftTermBuildInfoPlugin"}
TRUST_PATH = Path("Library/org.swift.swiftpm/security/plugins.json")


class XcodeBuildTests(unittest.TestCase):
  def setUp(self):
    temporary = tempfile.TemporaryDirectory(prefix="mono-deck xcode build tests ")
    self.addCleanup(temporary.cleanup)
    directory = Path(temporary.name)
    script = directory / "script"
    script.mkdir()
    self.wrapper = script / "xcode_build.py"
    shutil.copyfile(SCRIPT_DIRECTORY / self.wrapper.name, self.wrapper)
    self.trust_file = script / "swiftpm_plugins.json"
    self.trust_file.write_text(json.dumps([PLUGIN]), encoding="utf-8")
    self.lock = directory / "MonoDeck.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    self.lock.parent.mkdir(parents=True)
    self.write_lock(REVISION)

    original_profile = directory / "original profile"
    self.original_trust = original_profile / TRUST_PATH
    self.original_trust.parent.mkdir(parents=True)
    self.original_trust.write_text("existing approvals", encoding="utf-8")
    self.invocation = directory / "xcodebuild invocation.json"
    bin_directory = directory / "bin"
    bin_directory.mkdir()
    xcodebuild = bin_directory / "xcodebuild"
    xcodebuild.write_text(
      f"#!{sys.executable}\n" + """
import json
import os
from pathlib import Path
import sys

profile = Path(os.environ["CFFIXED_USER_HOME"])
invocation = Path(os.environ["MONO_DECK_XCODE_TEST_INVOCATION"])
invocation.touch()
trust = json.loads((profile / "Library/org.swift.swiftpm/security/plugins.json").read_text(encoding="utf-8"))
invocation.write_text(json.dumps({"arguments": sys.argv[1:], "home": os.environ.get("HOME"),
                                  "profile": str(profile), "trust": trust}), encoding="utf-8")
sys.exit(int(os.environ["MONO_DECK_XCODE_TEST_STATUS"]))
""", encoding="utf-8")
    xcodebuild.chmod(0o755)
    self.environment = dict(
      os.environ, PATH=str(bin_directory) + os.pathsep + os.defpath, TMPDIR=str(directory),
      CFFIXED_USER_HOME=str(original_profile), MONO_DECK_XCODE_TEST_INVOCATION=str(self.invocation))

  def test_build_uses_temporary_pinned_trust_and_cleans_it_up(self):
    for status in [0, 23]:
      with self.subTest(status=status):
        result = self.build(status=status)
        self.assertEqual(result.returncode, status, result.stderr)
        invocation = json.loads(self.invocation.read_text(encoding="utf-8"))
        self.assertEqual(invocation["arguments"], ["-onlyUsePackageVersionsFromResolvedFile", "-quiet", "build"])
        self.assertEqual(invocation["home"], self.environment.get("HOME"))
        self.assertEqual(invocation["trust"], [PLUGIN])
        self.assertNotEqual(invocation["profile"], self.environment["CFFIXED_USER_HOME"])
        self.assertFalse(Path(invocation["profile"]).exists())
        self.assertEqual(self.original_trust.read_text(encoding="utf-8"), "existing approvals")

  def test_stale_plugin_approval_prevents_the_build(self):
    self.trust_file.write_text(json.dumps([dict(PLUGIN, fingerprint="2" * 40)]), encoding="utf-8")
    self.assert_rejected()

  def test_changed_lock_prevents_the_build(self):
    self.write_lock("2" * 40)
    self.assert_rejected()

  def build(self, status=0):
    return subprocess.run([sys.executable, str(self.wrapper), "-quiet", "build"],
                          env=dict(self.environment, MONO_DECK_XCODE_TEST_STATUS=str(status)),
                          capture_output=True, text=True, timeout=10)

  def write_lock(self, revision):
    self.lock.write_text(json.dumps({"pins": [{"identity": "swiftterm", "state": {"revision": revision}}]}),
                         encoding="utf-8")

  def assert_rejected(self):
    result = self.build()
    self.assertEqual(result.returncode, 1, result.stderr)
    self.assertIn("match its approved revision to Package.resolved", result.stderr)
    self.assertFalse(self.invocation.exists())
