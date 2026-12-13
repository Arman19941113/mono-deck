#!/usr/bin/env python3
"""Manage manual README screenshot captures from the repository root."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[4]
OPTIMIZER = Path(__file__).with_name("optimize.sh")
sys.path.insert(0, str(ROOT / "script"))
from find_mock_app import find_processes


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  commands = parser.add_subparsers(dest="command", required=True)
  init = commands.add_parser("init", help="print a new private session directory")
  init.add_argument("paths", nargs="*", help="optional repository-relative screenshot paths")
  for name in ("status", "accept", "mock", "install"):
    command = commands.add_parser(name)
    command.add_argument("session", type=Path)
    if name == "accept":
      command.add_argument("number", type=int)
      command.add_argument("attachment", type=Path)
    if name == "mock":
      command.add_argument("--bind", nargs=3, metavar=("PID", "EXECUTABLE", "WORKSPACE"))
  args = parser.parse_args()
  try:
    if args.command == "init":
      print(initialize(args.paths))
      return 0
    session = args.session.resolve(strict=True)
    state = json.loads((session / "session.json").read_text())
    if state["root"] != str(ROOT) or session.is_relative_to(ROOT) or (session / "raw").is_symlink():
      raise ValueError("Session does not belong to this checkout.")
    for item in state["plan"]:
      if not item["raw"].endswith(".png") or Path(item["raw"]).name != item["raw"]:
        raise ValueError("Invalid capture filename.")
    if args.command == "mock":
      return check_mock(session, state, args.bind)
    if args.command == "install":
      install(session, state)
    else:
      if args.command == "accept":
        accept(session, state, args.number, args.attachment)
      status(session, state)
    return 0
  except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
    print(error, file=sys.stderr)
    return 2


def initialize(paths):
  selected = [str(Path(path)) for path in paths]
  plan = capture_plan(selected)
  if not plan:
    raise ValueError("No README screenshots in scope.")
  if Path(tempfile.gettempdir()).resolve().is_relative_to(ROOT):
    raise ValueError("Set TMPDIR to a directory outside this checkout.")
  session = Path(tempfile.mkdtemp(prefix="monodeck-screenshots-")).resolve()
  (session / "raw").mkdir()
  save(session, dict(root=str(ROOT), selected=selected, plan=plan, accepted={}))
  return session


def capture_plan(selected):
  references = {}
  assets = ROOT / ".github/assets"
  for doc in ("README.md", "README_CN.md"):
    text = (ROOT / doc).read_text()
    # Both READMEs use inline Markdown images. Ignore examples in code blocks.
    text = re.sub(r"(?ms)^ *`{3}.*?^ *`{3} *$", "", text)
    for alt, source in re.findall(r'!\[([^\]\n]*)\]\(\s*(<[^>]+>|[^\s)]+)(?:\s+"[^"]*")?\s*\)', text):
      url = urlsplit(source.strip("<>"))
      if url.scheme or url.netloc or url.path.startswith("/"):
        continue
      path = Path(os.path.abspath(ROOT / unquote(url.path)))
      if not path.is_relative_to(assets) or path.suffix.lower() != ".png":
        continue
      if re.search(r"\b(?:badges?|logos?)\b", f"{alt} {path.relative_to(assets)}".replace("_", " "), re.I):
        continue
      key = str(path.relative_to(ROOT))
      if selected and key not in selected:
        continue
      if path.resolve() != path or not path.is_file():
        raise ValueError(f"Expected a regular screenshot file at {key}")
      references.setdefault(key, []).append([doc, alt, source])
  missing = set(selected) - references.keys()
  if missing:
    raise ValueError(f"Unreferenced screenshot paths: {sorted(missing)}")

  plan = []
  names = [Path(key).name for key in references]
  for key, refs in references.items():
    name = Path(key).name
    if names.count(name) > 1:
      name = f"capture-{len(plan) + 1}-{name}"
      while name in names:
        name = "capture-" + name
    plan.append(dict(path=key, refs=refs, raw=name, original=digest(ROOT / key)))
  return plan


def status(session, state):
  print(f"Session {session}")
  if "mock" in state:
    print("Recorded mock", state["mock"])
  pending = []
  for number, item in enumerate(state["plan"], 1):
    capture = state["accepted"].get(item["raw"])
    if capture:
      verify_capture(session / "raw" / item["raw"], capture)
      label = capture["size"]
    else:
      pending.append(number)
      label = "pending"
    print(f'{number}/{len(state["plan"])} {item["path"]} ({label})')
  print(f"Next capture #{pending[0]}" if pending else "All captures accepted.")


def accept(session, state, number, attachment):
  if not 1 <= number <= len(state["plan"]):
    raise ValueError("Capture number out of range.")
  name = state["plan"][number - 1]["raw"]
  accepted = state["accepted"]
  raw = session / "raw"
  with tempfile.TemporaryDirectory(dir=session) as temporary:
    copy = Path(temporary) / "capture.png"
    shutil.copyfile(attachment, copy)
    checksum = digest(copy)
    if checksum != digest(attachment):
      raise ValueError("Attachment changed while copying.")
    size = capture_size(copy)
    for other, capture in accepted.items():
      if other != name and (capture["size"] != size or capture["sha256"] == checksum):
        raise ValueError(f"Size mismatch or duplicate of {other}. Check the attachment.")
    copy.replace(raw / name)
  accepted[name] = dict(sha256=checksum, size=size)
  save(session, state)


def capture_size(path):
  corners = " ".join(f"%[fx:p{{{x},{y}}}.a]" for x in ("0", "w-1") for y in ("0", "h-1"))
  info = subprocess.check_output(
    ["magick", "identify", "-format", f"%m %wx%h {corners}", str(path)], text=True).split()
  if len(info) != 6 or info[0] != "PNG" or any(float(alpha) != 0 for alpha in info[2:]):
    raise ValueError("Expected one PNG with four transparent corners.")
  return info[1]


def install(session, state):
  plan = state["plan"]
  raw = session / "raw"
  names = {item["raw"] for item in plan}
  verify_plan(raw, state, names)
  with tempfile.TemporaryDirectory(dir=session) as temporary:
    output = Path(temporary) / "optimized"
    subprocess.run(["bash", str(OPTIMIZER), str(raw), str(output)], cwd=ROOT, check=True)
    if names != {p.name for p in output.iterdir() if p.is_file()}:
      raise ValueError("Incomplete optimizer output.")
    verify_plan(raw, state, names)
    for item in plan:
      dest = ROOT / item["path"]
      source = output / item["raw"]
      if digest(dest) != item["original"]:
        raise ValueError(f"Destination changed during install: {dest}")
      replace_file(dest, source.read_bytes())
      if digest(dest) != digest(source):
        raise ValueError(f"Installed file does not match {source}")
    original, compressed = [sum((folder / name).stat().st_size for name in names) for folder in (raw, output)]
    print(f"Installed {len(plan)} screenshots, {original} -> {compressed} bytes.")


def verify_plan(raw, state, names):
  if not names or names != state["accepted"].keys() or names != {p.name for p in raw.iterdir()}:
    raise ValueError("Accepted files and raw directory must exactly match the plan.")
  for name, capture in state["accepted"].items():
    verify_capture(raw / name, capture)
  if capture_plan(state["selected"]) != state["plan"]:
    raise ValueError("README references or destination files changed. Resolve conflicts before installing.")


def verify_capture(path, capture):
  if path.is_symlink() or not path.is_file() or digest(path) != capture["sha256"]:
    raise ValueError(f"Missing or changed capture. Retake {path.name}.")


def check_mock(session, state, bind):
  if bind:
    pid, executable, workspace = bind
    if "mock" in state and matching_pids(state["mock"]):
      raise ValueError("Previous mock still running. Verify it before binding another instance.")
    mock = dict(pid=int(pid), executable=str(Path(executable).resolve()), workspace=str(Path(workspace).resolve()))
  else:
    if "mock" not in state:
      raise ValueError("No recorded instance. Bind the mock launched by task mock first.")
    mock = state["mock"]
  matches = matching_pids(mock)
  if not matches:
    print("No matching mock process.", file=sys.stderr)
    return 1
  if matches != [mock["pid"]]:
    raise ValueError(f"Unexpected mock PID(s) {matches}. Do not act on this instance.")
  started = subprocess.check_output(
    ["/bin/ps", "-p", str(mock["pid"]), "-o", "lstart="], text=True, env=dict(os.environ, LC_ALL="C")).strip()
  if not started or (not bind and started != mock["started"]):
    raise ValueError("Cannot verify the recorded mock start time.")
  if bind:
    mock["started"] = started
    state["mock"] = mock
    save(session, state)
  print("Verified mock", mock)
  return 0


def matching_pids(mock):
  return find_processes(Path(mock["executable"]), Path(mock["workspace"]))


def save(session, state):
  replace_file(session / "session.json", (json.dumps(state, indent=2, ensure_ascii=False) + "\n").encode())


def replace_file(path, data):
  file = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
  temporary = Path(file.name)
  try:
    with file:
      file.write(data)
    if path.exists():
      shutil.copymode(path, temporary)
    temporary.replace(path)
  finally:
    temporary.unlink(missing_ok=True)


def digest(path):
  return hashlib.sha256(path.read_bytes()).hexdigest()


if __name__ == "__main__":
  sys.exit(main())
