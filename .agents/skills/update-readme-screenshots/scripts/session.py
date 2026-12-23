#!/usr/bin/env python3
"""Manage manual README screenshot captures from the repository root."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[4]
OPTIMIZER = Path(__file__).with_name("optimize.sh")
sys.path.insert(0, str(ROOT / "script"))
from find_mock_app import find_processes
from prepare_mock_workspace import checked_identifier, read_session


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  parser.set_defaults(bind=None)
  commands = parser.add_subparsers(dest="command", required=True)
  init = commands.add_parser("init", help="print a new private session directory")
  init.add_argument("paths", nargs="*", help="optional repository-relative screenshot paths")
  for name in ("status", "accept", "mock", "resume", "cleanup", "install"):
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
    if args.command == "cleanup":
      cleanup(session, state)
    elif args.command == "install":
      install(session, state)
    else:
      if args.command == "accept":
        accept(session, state, args.number, args.attachment)
      elif args.command in ("resume", "mock"):
        if not check_mock(session, state, args.bind):
          print(f'No matching mock process for {state["mock"]["workspace"]}.', file=sys.stderr)
          return 1
      status(session, state, brief=args.command != "status")
    return 0
  except (OSError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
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


def status(session, state, brief=False):
  if not brief:
    print(f"Session {session}")
  mock = state.get("mock")
  if mock:
    print(f'App {Path(mock["executable"]).parents[2]}')
    print(f'Workspace {mock["workspace"]}')
  total = len(state["plan"])
  next_step = None
  for number, item in enumerate(state["plan"], 1):
    capture = state["accepted"].get(item["raw"])
    if capture:
      verify_capture(session / "raw" / item["raw"], capture)
    elif not next_step:
      next_step = f'Next #{number} {item["raw"]}'
    if not brief:
      label = capture["size"] if capture else "pending"
      print(f'{number}/{total} {item["path"]} ({label})')
  pid = f'PID {mock["pid"]} · ' if mock else ""
  print(f'{pid}{len(state["accepted"])}/{total} · {next_step or "All captures accepted."}')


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


def cleanup(session, state):
  running = check_mock(session, state)
  mock = state["mock"]
  if running:
    subprocess.run(["task", "quit", f'PID={mock["pid"]}'], cwd=ROOT, check=True)
    if check_mock(session, state):
      raise ValueError(f'Mock PID {mock["pid"]} is still running.')
  directory = Path(mock["workspace"]).parent
  if directory.exists():
    subprocess.run(["task", "mock:cleanup", f"DIRECTORY={directory}"], cwd=ROOT, check=True)
  remove_preferences(mock["identifier"])
  del state["mock"]
  save(session, state)
  print(f'Cleaned up mock PID {mock["pid"]}. Captures retained.')


def check_mock(session, state, bind=None):
  if bind:
    if "mock" in state:
      raise ValueError("Run cleanup for the previous mock before binding another instance.")
    pid, executable, workspace = bind
    root = Path(workspace).resolve()
    fixture = read_session(root.parent)
    if not fixture["ready"] or root != Path(fixture["workspace"]).resolve():
      raise ValueError(f"Expected a prepared mock workspace at {root}.")
    mock = dict(pid=int(pid), executable=str(Path(executable).resolve()), workspace=str(root),
                identifier=fixture["identifier"], helpers={})
  else:
    if "mock" not in state:
      raise ValueError("No recorded instance. Bind the mock launched by task mock -- --terminal first.")
    mock = state["mock"]
    root = Path(mock["workspace"])
    if root.name != "example-workspace" or checked_identifier(root.parent) != mock.get("identifier"):
      raise ValueError(f"Cannot verify the recorded mock workspace: {root}")

  pid = mock["pid"]
  matches = find_processes(Path(mock["executable"]), root)
  processes = process_table()
  if not bind and not matches and pid not in processes:
    remaining = set(map(int, mock["helpers"])) & processes.keys()
    if remaining:
      raise ValueError(f"Check remaining helper PIDs {sorted(remaining)} before retrying cleanup.")
    return False
  if matches != [pid] or pid not in processes:
    raise ValueError(f"Cannot verify PID {pid} for {root} (matches: {matches}).")
  if bind:
    mock.update(processes[pid])
    state["mock"] = mock
  elif mock["started"] != processes[pid]["started"]:
    raise ValueError(f'Start time changed for PID {pid}: {mock["started"]} -> {processes[pid]["started"]}.')

  # Demo terminals can start after the app reports a successful launch.
  helpers = descendants(processes, pid)
  if bind or helpers.keys() - mock["helpers"].keys():
    mock["helpers"].update(helpers)
    save(session, state)
  return True


def process_table():
  output = subprocess.check_output(
    ["/bin/ps", "-ww", "-U", str(os.getuid()), "-o", "pid=,ppid=,lstart=,command="],
    text=True, errors="replace", env=dict(os.environ, LC_ALL="C"))
  processes = {}
  for line in output.splitlines():
    pid, parent, *fields = line.split(None, 7)
    if len(fields) < 5:
      raise ValueError(f"Missing start time for PID {pid}.")
    processes[int(pid)] = dict(parent=int(parent), started=" ".join(fields[:5]), command=" ".join(fields[5:]))
  return processes


def descendants(processes, parent):
  helpers = {}
  for pid, info in processes.items():
    if info["parent"] == parent:
      helpers[str(pid)] = info
      helpers.update(descendants(processes, pid))
  return helpers


def remove_preferences(identifier):
  suite = f"MonoDeckMock.{identifier}"
  path = Path.home() / "Library" / "Preferences" / f"{suite}.plist"
  if path.is_symlink():
    raise ValueError(f"Unexpected preferences symlink: {path}")
  # The domain can be gone before macOS flushes its empty plist to disk.
  result = subprocess.run(["/usr/bin/defaults", "delete", suite], capture_output=True, text=True)
  deadline = time.monotonic() + 2
  while path.exists():
    if plistlib.loads(path.read_bytes()) == {}:
      path.unlink(missing_ok=True)
      return
    if time.monotonic() >= deadline:
      raise ValueError(f"Mock preferences remain at {path}. {result.stderr.strip()}")
    time.sleep(0.1)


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
