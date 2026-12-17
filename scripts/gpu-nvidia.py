#!/usr/bin/env python3
"""One serialized NVIDIA pass. Recheck all display devices before each query."""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

PCI = re.compile(r"[0-9a-f]{4}:[0-9a-f]{2}:[01][0-9a-f]\.[0-7]")
# Linux formats pci_domain_nr with %04x, so 32-bit domains (e.g. Intel VMD
# 10000:e0:*) exceed four hex digits.
PCI_SCAN = re.compile(r"[0-9a-f]{4,8}:[0-9a-f]{2}:[01][0-9a-f]\.[0-7]")
SUMMARY = "--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,clocks.gr,clocks.mem"
DETAIL = "--query-compute-apps=pid,used_memory"


def boot_ms():
    return time.clock_gettime_ns(time.CLOCK_BOOTTIME) // 1_000_000


def attribute(path, optional=False):
    try:
        with path.open("rb") as stream:
            data = stream.read(65)
    except FileNotFoundError:
        if optional and not path.is_symlink() and path.parent.parent.is_dir():
            return None
        raise
    if len(data) > 64:
        raise ValueError
    return data.removesuffix(b"\n").decode("ascii")


def quiet_ms(power):
    try:
        delay = attribute(power / "autosuspend_delay_ms")
    except (OSError, ValueError):
        return 6000
    # sysfs exposes a signed int. Treat unusable delay metadata like a
    # missing delay, independently of the runtime status and control checks.
    if not re.fullmatch(r"-?[0-9]{1,10}", delay):
        return 6000
    value = int(delay)
    if not -(2**31) <= value < 2**31:
        return 6000
    return 0 if value < 0 else min(value + 1000, 60000)


def inventory(root):
    cards = {}
    with os.scandir(root / "bus/pci/devices") as entries:
        for i, entry in enumerate(entries):
            if i >= 1024 or not PCI_SCAN.fullmatch(entry.name):
                raise ValueError
            dev = Path(entry.path)
            vendor = attribute(dev / "vendor")
            if not re.fullmatch("0x[0-9a-fA-F]{4}", vendor):
                raise ValueError
            if vendor.lower() != "0x10de":
                continue
            kind = attribute(dev / "class")
            if not re.fullmatch("0x[0-9a-fA-F]{6}", kind):
                raise ValueError
            if kind.startswith("0x03"):
                cards[entry.name] = dev
    return cards


def policy(root, target):
    try:
        cards = inventory(root)
    except (OSError, ValueError):
        return "incomplete", "unavailable", 0
    if target == "0" and len(cards) == 1:
        target = next(iter(cards))
    if target not in cards:
        return "unresolved", "unavailable", 0
    pm, quiet = "active", 0
    # Give selected sleep priority over suppression by another card.
    for slot in [target, *(key for key in cards if key != target)]:
        power = cards[slot] / "power"
        try:
            status = attribute(power / "runtime_status", optional=True)
            if status in (None, "unsupported"):
                pm = "unavailable"
                continue
            if status in ("suspended", "suspending", "resuming"):
                state = "sleeping" if status == "suspended" else "transitioning"
                return state if slot == target else "blocked", status, quiet
            if status != "active":
                raise ValueError
            control = attribute(power / "control", optional=True)
            if control == "auto":
                quiet = max(quiet, quiet_ms(power))
            elif control is None:
                pm = "unavailable"
            elif control != "on":
                raise ValueError
            elif slot == target:
                pm = "disabled"
        except (OSError, ValueError):
            return "invalid" if slot == target else "blocked", "unreadable", quiet
    return "eligible", pm, quiet


def interrupt(signum, _frame):
    if signum == signal.SIGALRM:
        raise TimeoutError
    raise SystemExit(128 + signum)


def query(smi, target, fields):
    # Limit bytes as well as rows. Reap the vendor process on cancellation,
    # overflow or timeout so a discarded pass cannot proceed to another call.
    with subprocess.Popen([smi, "-i", target, fields, "--format=csv,noheader,nounits"],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        signal.alarm(2)
        try:
            output = proc.stdout.read(65537)
            if len(output) > 65536 or proc.wait():
                raise ValueError
            return output.decode("utf-8", "replace").splitlines()
        finally:
            signal.alarm(0)
            if proc.poll() is None:
                proc.kill()


def compute_rows(lines):
    rows = []
    for line in lines[:32]:
        match = re.fullmatch(r"\s*([0-9]{1,10})\s*,\s*([0-9]{1,12})\s*", line)
        if not match:
            continue
        pid, memory = match.groups()
        try:
            with open(f"/proc/{pid}/comm", "rb") as stream:
                comm = stream.readline(128).decode("utf-8", "replace").strip().replace("\t", " ")
        except OSError:
            comm = ""
        rows.append(f"{pid}\t{memory}\t{comm}")
    return "\n".join(rows)


def sample(smi, target, mode, deadline):
    root = Path(os.environ.get("QUADRANT_SYS_PATH", "/sys"))
    result = dict(ok=True, vendor="nvidia", state="failed", quietMs=0, nextMs=0)
    for fields in ([SUMMARY, DETAIL] if mode == "detail" else [SUMMARY]):
        state, pm, quiet = policy(root, target)
        now = boot_ms()
        result.update(monoMs=now, pm=pm)
        if state != "eligible":
            result.update(state=state)
            return result
        if fields == SUMMARY and now < deadline:
            result.update(state="cooldown")
            return result
        result["quietMs"] = max(result["quietMs"], quiet)
        try:
            lines = query(smi, target, fields)
        except TimeoutError:
            result.update(state="timeout", quietMs=60000)
            return result
        except (ValueError, OSError):
            return result
        finally:
            done = boot_ms()
            result.update(monoMs=done, nextMs=done + result["quietMs"])
        if fields == SUMMARY:
            if not lines:
                return result
            result.update(ts=time.time(), acquiredMs=done, memoryClock=True, payload="\n".join(lines[:8]))
        else:
            result.update(apps=compute_rows(lines))
    result.update(state="fresh")
    return result


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGALRM, interrupt)
    try:
        binary, device, request, before = sys.argv[1:]
        if not (PCI.fullmatch(device) or device == "0") or request not in ("summary", "detail") or not re.fullmatch("[0-9]{1,15}", before):
            raise ValueError
        print(json.dumps(sample(binary, device, request, int(before)), separators=(",", ":")))
    except (OSError, ValueError):
        print('{"ok":false,"error":"NVIDIA helper unavailable"}')
        sys.exit(1)
