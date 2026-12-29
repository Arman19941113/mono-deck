import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "generate_version.sh"


class GenerateVersionTests(unittest.TestCase):
  def test_unchanged_version_preserves_modification_time(self):
    with tempfile.TemporaryDirectory() as temporary:
      output = Path(temporary) / "MonoDeckVersion.swift"
      result = self.generate(output, {})
      self.assertEqual(result.returncode, 0, result.stderr)
      os.utime(output, (1, 1))
      result = self.generate(output, {})
      self.assertEqual(result.returncode, 0, result.stderr)
      self.assertEqual(output.stat().st_mtime, 1)

  def test_regeneration_uses_the_current_repository(self):
    with tempfile.TemporaryDirectory() as temporary:
      output = Path(temporary) / "MonoDeckVersion.swift"
      for variables, expected in [
        ({"GITHUB_REPOSITORY": "Example/renamed-fork"}, '"Example/renamed-fork"'),
        ({}, "nil"),
        ({"CI": "true", "GITHUB_REPOSITORY": "Org/Source"}, '"Org/Source"'),
        ({"CI": "true", "GITHUB_REPOSITORY": ""}, "nil"),
      ]:
        with self.subTest(variables=variables):
          result = self.generate(output, variables)
          self.assertEqual(result.returncode, 0, result.stderr)
          self.assertIn(f"githubRepository: String? = {expected}", output.read_text(encoding="utf-8"))

  def test_invalid_repository_stops_generation(self):
    with tempfile.TemporaryDirectory() as temporary:
      output = Path(temporary) / "MonoDeckVersion.swift"
      result = self.generate(output, {"GITHUB_REPOSITORY": "Org/.."})
      self.assertNotEqual(result.returncode, 0)
      self.assertIn("OWNER/REPO", result.stderr)
      self.assertFalse(output.exists())

  def generate(self, output, variables):
    environment = dict(variables, PATH=os.defpath, MARKETING_VERSION="1.0.0",
                       CURRENT_PROJECT_VERSION="1", SCRIPT_OUTPUT_FILE_0=str(output))
    return subprocess.run(["bash", str(SCRIPT)], env=environment, text=True, capture_output=True, timeout=10)
