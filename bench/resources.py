"""Run a load command while sampling CPU and memory of a server process tree.

usage: resources.py --name NAME --pid PID [--interval S] -- COMMAND [ARG...]

The command's stdout and exit status pass through. When it ends, one extra row
is printed:

    NAME  resources  cpu <pct> %  rss-peak <MB> MB  rss-avg <MB> MB

cpu is CPU time spent by the server tree during the command, over wall time
(100 % is one core). rss is resident memory summed over the tree. Pages shared
between forked processes count once per process. Linux reads /proc; macOS and
other systems fall back to ps, whose CPU time has centisecond resolution.
"""

import argparse
import os
import subprocess
import sys
import time

PAGE = os.sysconf("SC_PAGE_SIZE")
TICK = os.sysconf("SC_CLK_TCK")
HAVE_PROC = os.path.isdir("/proc/self")


def snapshot_proc():
    """pid -> (ppid, cpu seconds, rss bytes)"""
    out = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/stat") as f:
                stat = f.read()
            with open(f"/proc/{entry}/statm") as f:
                statm = f.read().split()
        except OSError:
            continue
        # comm may hold spaces and parentheses; fields resume after the last ')'
        rest = stat[stat.rindex(")") + 2:].split()
        ppid = int(rest[1])
        cpu = (int(rest[11]) + int(rest[12])) / TICK
        out[int(entry)] = (ppid, cpu, int(statm[1]) * PAGE)
    return out


def parse_cputime(text):
    # [[dd-]hh:]mm:ss[.cc]
    days = 0
    if "-" in text:
        d, text = text.split("-", 1)
        days = int(d)
    secs = 0.0
    for part in text.split(":"):
        secs = secs * 60 + float(part)
    return days * 86400 + secs


def snapshot_ps():
    out = {}
    text = subprocess.run(
        ["ps", "-axo", "pid=,ppid=,rss=,time="],
        capture_output=True, text=True, check=False,
    ).stdout
    for line in text.splitlines():
        p = line.split()
        if len(p) != 4:
            continue
        try:
            out[int(p[0])] = (int(p[1]), parse_cputime(p[3]), int(p[2]) * 1024)
        except ValueError:
            continue
    return out


snapshot = snapshot_proc if HAVE_PROC else snapshot_ps


def tree(snap, root):
    if root not in snap:
        return set()
    kids = {}
    for pid, (ppid, _, _) in snap.items():
        kids.setdefault(ppid, []).append(pid)
    seen = {root}
    todo = [root]
    while todo:
        for kid in kids.get(todo.pop(), []):
            if kid not in seen:
                seen.add(kid)
                todo.append(kid)
    return seen


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--interval", type=float, default=0.1)
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    cmd = args.cmd[1:] if args.cmd[:1] == ["--"] else args.cmd
    if not cmd:
        ap.error("missing command")

    base = {}  # cpu seconds each pid had when we first saw it
    last = {}  # latest cpu seconds per pid, kept after the pid exits
    rss = []

    def sample(first=False):
        snap = snapshot()
        members = tree(snap, args.pid)
        total = 0
        for pid in members:
            _, cpu, mem = snap[pid]
            if first:
                base[pid] = cpu
            else:
                base.setdefault(pid, 0.0)
            last[pid] = cpu
            total += mem
        if members:
            rss.append(total)

    sample(first=True)
    start = time.monotonic()
    proc = subprocess.Popen(cmd)
    while proc.poll() is None:
        time.sleep(args.interval)
        sample()
    sample()
    wall = time.monotonic() - start

    cpu = sum(max(0.0, last[p] - base[p]) for p in last)
    pct = 100.0 * cpu / wall if wall > 0 else 0.0
    peak = max(rss, default=0) / 1048576
    avg = (sum(rss) / len(rss) / 1048576) if rss else 0.0
    sys.stdout.flush()
    print(
        f"{args.name:<16} {'resources':<24} cpu {pct:>7.1f} %   "
        f"rss-peak {peak:>8.1f} MB   rss-avg {avg:>8.1f} MB",
        flush=True,
    )
    sys.exit(proc.returncode)


if __name__ == "__main__":
    main()
