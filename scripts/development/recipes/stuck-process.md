# Recipe: diagnose a stuck or pegged-CPU process

> Symptom: a process is sitting at 100 % CPU (or 0 %, hung) and you
> don't know what it's doing. Goal: figure it out in five minutes.

## Step 1: Identify the process

```bash
top -b -n 1 | head -20            # or: htop, btop
ps -eo pid,pcpu,pmem,etime,cmd --sort=-pcpu | head -10
```

Note the PID. For the rest of this recipe, `PID=12345`.

## Step 2: Is it doing syscalls or compute?

```bash
utilifex-development-strace-summary --attach 12345 --duration 5 \
    --top 5 --json-report=/tmp/strace.json
```

Read the "Top 5 syscalls by time" table:

- **Mostly `epoll_wait` / `poll` / `select`** → it's idle, waiting for
  I/O. The hang is upstream (a peer that won't respond, a file lock).
  Skip to step 4 for the upstream check.
- **Mostly `futex`** → it's blocked on a lock
  another thread holds. Go to step 3 with gdb.
- **Mostly `read` / `write` / `recvfrom`** → it's actively doing I/O.
  Look at the targets: are they on a slow disk? A flapping network?
- **Top is `getpid` / `clock_gettime` / `gettimeofday` at huge counts**
  → busy-loop. The fix is upstream in the binary.
- **Exit 2 with strace's "Operation not permitted"** → ptrace_scope is locked
  down. See [`prod-debug-without-root.md`](prod-debug-without-root.md).

## Step 3: What is the call stack?

```bash
utilifex-development-gdb-attach --pid 12345 \
    --json-report=/tmp/gdb.json
```

The script writes gdb's per-thread backtraces to `--output FILE`, by
default a new `gdb-attach-<PID>.txt` in the current directory (an
existing file is never overwritten), and prints the path. If gdb
could not attach (ptrace refused), ran past `--gdb-timeout`, or
printed no thread or no frame, it exits 2 and says which. Open the
file and look for:

- A **single thread spinning on a lock** that another thread holds:
  classic deadlock.
- A **stack frame inside your code** repeated across threads: that
  function is the bottleneck.
- **Library or syscall frames at the top**: go back to step 2's
  syscall analysis; gdb is telling you what strace already told you.

For long-lived processes where you want to keep the binary running
*and* preserve evidence, add `--core /tmp/stuck.core` (a path that does
not exist yet: the script never overwrites one):

```bash
utilifex-development-gdb-attach --pid 12345 --core /tmp/stuck.core
```

You can re-open the core later with `gdb /path/to/binary
/tmp/stuck.core`.

## Step 4: Is it blocked on something upstream?

```bash
ss -tnp | grep -w "$PID"          # network sockets owned by PID
ls -la /proc/$PID/fd/ | head -20  # all open file descriptors
cat /proc/$PID/wchan              # kernel wait reason
cat /proc/$PID/status | grep -i state
```

If `/proc/$PID/wchan` shows `do_select`, `unix_stream_recvmsg`, or
similar: it's waiting on the kernel. Look at the FDs to find what
it's waiting on (a connected peer, a held file lock).

## Step 5: Capture, then mitigate

Write the captures (strace JSON, gdb backtrace, the `/proc` and `ss`
output) to a ticket. Then either:

- Restart the process if it's idempotent.
- Send SIGTERM and let the supervisor restart.
- Live-debug if you've reached the "fix the bug, not just unstick
  the host" phase.

## What to NOT do

- **Don't `kill -9`** without capturing state first. You'll lose the
  forensic.
- **Don't attach `gdb` interactively** to a production process for
  long. It stops the threads while you're stepping; that's bad. Use
  `gdb -batch` (which the toolkit's wrapper already does) or `rr record` for
  longer investigations.
- **Don't trust a single sample.** If `strace -c` says 100 % time
  in `read`, run it a second time before concluding anything.
