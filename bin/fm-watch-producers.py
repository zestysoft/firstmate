#!/usr/bin/env python3
"""Observe local result producers for one existing declared wait.

Internal watcher helper, not a worker declaration or job launcher. A producer
must carry the exact FM_TASK_INBOX fm-spawn already exports and have stdout or
stderr open on a regular result file. Keep live PID/start identities, including
observed descendants, plus whether this wait has ever had a producer. Reset
that evidence when the declaration or launch generation changes; adopt only
producer roots, never one older than the current busy generation file (nor its
children).
Only a successful process-table read proving all those identities gone (or
zombies) reports finished. Closing a log, exec, or reparenting is not completion.
Exit never proves success. Missing observations, unsupported/remote hosts, and
unreadable probes leave the existing declared deadline as the backstop.

Linux reads regular output descriptors through procfs; macOS uses lsof. Process
environments stay in memory and are never printed or persisted. Cache contents
are only the declaration scope, PID/start identities and an observation bit,
atomically replaced.

Called only by paused_producer_check with state-dir, task-id, declaration scope,
and the busy generation file's epoch mtime. Prints running, finished, empty, or
unknown; it neither writes a worker status event nor sends a wake.
"""

import json
import os
import stat
import subprocess
import sys
import tempfile
import time


def process_table():
    result = subprocess.run(
        ['ps', 'ewwax', '-o', 'pid=,ppid=,lstart=,stat=,command='],
        capture_output=True, text=True, timeout=5, check=True,
        env={**os.environ, 'LC_ALL': 'C'},
    )
    rows = {}
    for line in result.stdout.splitlines():
        fields = line.split(None, 8)
        if len(fields) != 9 or not fields[0].isdigit() or not fields[1].isdigit():
            raise ValueError('unreadable process row')
        pid, parent = fields[:2]
        rows[pid] = (parent, ' '.join(fields[2:7]), fields[7], fields[8])
    if str(os.getpid()) not in rows:
        raise ValueError('incomplete process table')
    return rows


def file_outputs(pids):
    if sys.platform.startswith('linux'):
        found = set()
        for pid in pids:
            for fd in (1, 2):
                try:
                    if stat.S_ISREG(os.stat(f'/proc/{pid}/fd/{fd}').st_mode):
                        found.add(pid)
                except OSError:
                    pass
        return found
    if sys.platform != 'darwin':
        return set()
    result = subprocess.run(
        ['lsof', '-b', '-w', '-nP', '-a', '-p', ','.join(pids), '-d', '1,2', '-F', 'pft'],
        capture_output=True, text=True, timeout=5,
    )
    if result.returncode not in (0, 1):
        raise ValueError('unreadable output descriptors')
    found, pid = set(), None
    for field in result.stdout.splitlines():
        if field.startswith('p'):
            pid = field[1:]
        elif field == 'tREG' and pid in pids:
            found.add(pid)
    return found


def observe(state, task, scope, launched_at):
    launched_at = int(launched_at)
    cache = os.path.join(state, f'.paused-producers-{task}.json')
    try:
        with open(cache, encoding='utf-8') as source:
            previous = json.load(source)
        if previous['scope'] == scope:
            observed, seen = previous['processes'], previous.get('seen') is True
        else:
            observed, seen = {}, False
        if not isinstance(observed, dict) or any(
            not isinstance(pid, str) or not pid.isdigit()
            or not isinstance(identity, str) or len(identity.split()) != 5
            for pid, identity in observed.items()
        ):
            raise ValueError('bad cache')
    except (OSError, ValueError, KeyError, TypeError):
        observed, seen = {}, False
    rows = process_table()
    inbox = os.path.join(os.path.realpath(state), f'{task}.inbox')
    marker = f' FM_TASK_INBOX={inbox} '
    candidates = {pid for pid, row in rows.items()
                  if marker in f' {row[3]} ' and not row[2].startswith('Z')}
    producers = file_outputs(candidates) if candidates else set()
    # Adopt producer roots only: a producer's own children carry the same
    # marker and output file, so judging them separately would adopt the fresh
    # children of an older generation's producer. ps start times are whole
    # seconds and may read one second early, hence the one-second allowance.
    for pid in producers:
        if rows[pid][0] not in producers and time.mktime(
                time.strptime(rows[pid][1], '%a %b %d %H:%M:%S %Y')) >= launched_at - 1:
            observed[pid] = rows[pid][1]
    # Keep children that have shed the environment marker, even if their
    # wrapper later exits and they are reparented. Identity survives exec.
    live = {pid for pid, identity in observed.items()
            if pid in rows and rows[pid][1] == identity
            and not rows[pid][2].startswith('Z')}
    descendants = set(live)
    while True:
        children = {pid for pid, row in rows.items()
                    if row[0] in descendants and pid not in descendants}
        if not children:
            break
        descendants.update(children)
    seen = seen or bool(observed)
    observed = {pid: rows[pid][1] for pid in descendants
                if not rows[pid][2].startswith('Z')}
    fd, scratch = tempfile.mkstemp(prefix=f'.paused-producers-{task}.', dir=state)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as output:
            json.dump({'scope': scope, 'seen': seen, 'processes': observed}, output)
            output.write('\n')
        os.replace(scratch, cache)
    finally:
        if os.path.exists(scratch):
            os.unlink(scratch)
    return 'running' if observed else ('finished' if seen else 'empty')


if __name__ == '__main__':
    try:
        print(observe(*sys.argv[1:]))
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        print('unknown')
