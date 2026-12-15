import os
import signal
import subprocess
import time


def interrupt(number, _):
  raise Cancelled(number)


class Cancelled(Exception):
  def __init__(self, number):
    self.number = number


class ProcessGroups:
  def __init__(self):
    self.processes = []

  def start(self, command, **options):
    process = subprocess.Popen(command, start_new_session=True, **options)
    self.processes.append(process)
    return process

  def stop(self):
    for process in self.processes:
      self.signal_group(process, signal.SIGTERM)
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
      alive = []
      for process in self.processes:
        process.poll()
        if self.group_exists(process):
          alive.append(process)
      if not alive:
        break
      time.sleep(0.02)
    for process in self.processes:
      self.signal_group(process, signal.SIGKILL)
      process.wait()

  def signal_group(self, process, number):
    try:
      os.killpg(process.pid, number)
    except ProcessLookupError:
      pass
    except PermissionError:
      if self.group_exists(process):
        raise

  def group_exists(self, process):
    try:
      os.killpg(process.pid, 0)
      return True
    except ProcessLookupError:
      return False
    except PermissionError:
      # macOS can deny signal probes after the last owned group member exits.
      groups = subprocess.check_output(["/bin/ps", "-axo", "pgid="], text=True).split()
      return str(process.pid) in groups
