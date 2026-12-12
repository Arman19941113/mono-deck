#!/usr/bin/env python3
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile


SCRIPT_DIRECTORY = Path(__file__).resolve().parent
PACKAGE_LOCK = SCRIPT_DIRECTORY.parent / "MonoDeck.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"


def main(arguments):
  try:
    return build(arguments)
  except (OSError, ValueError) as error:
    print(f"Xcode build setup failed: {error}", file=sys.stderr)
    return 1


def build(arguments):
  child = None
  interrupted = None

  def forward(number, _):
    nonlocal interrupted
    interrupted = interrupted or number
    if child is not None:
      child.send_signal(number)

  for number in (signal.SIGINT, signal.SIGTERM):
    signal.signal(number, forward)
  trust = approved_plugins()
  with tempfile.TemporaryDirectory(prefix="mono-deck-xcode-profile-") as profile:
    security = Path(profile) / "Library/org.swift.swiftpm/security"
    security.mkdir(parents=True)
    (security / "plugins.json").write_text(json.dumps(trust), encoding="utf-8")
    if interrupted is not None:
      return 128 + interrupted
    # Xcode looks up plugin approvals through the Foundation home directory.
    environment = dict(os.environ, CFFIXED_USER_HOME=profile)
    child = subprocess.Popen(["xcodebuild", "-onlyUsePackageVersionsFromResolvedFile", *arguments], env=environment)
    if interrupted is not None:
      child.send_signal(interrupted)
    status = child.wait()
    if interrupted is not None:
      return 128 + interrupted
  return status if status >= 0 else 128 - status


def approved_plugins():
  trust = json.loads((SCRIPT_DIRECTORY / "swiftpm_plugins.json").read_text(encoding="utf-8"))
  pins = json.loads(PACKAGE_LOCK.read_text(encoding="utf-8"))["pins"]
  revision = next((pin["state"]["revision"] for pin in pins if pin["identity"] == "swiftterm"), "")
  expected = [{"fingerprint": revision, "packageIdentity": "swiftterm", "targetName": "SwiftTermBuildInfoPlugin"}]
  if not isinstance(revision, str) or not re.fullmatch("[0-9a-f]{40}", revision) or trust != expected:
    raise ValueError("Review the SwiftTerm build plugin and match its approved revision to Package.resolved.")
  return trust


if __name__ == "__main__":
  sys.exit(main(sys.argv[1:]))
