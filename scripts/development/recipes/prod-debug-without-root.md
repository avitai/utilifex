# Recipe: debugging when you can't ptrace

> Symptom: production has `kernel.yama.ptrace_scope=2` (or higher), so
> only a process with `CAP_SYS_PTRACE` (or, at 3, nothing at all) can
> `gdb -p` an arbitrary process. Goal: get useful forensics anyway.

## What ptrace_scope does

| Value | Effect |
|---|---|
| 0 | Anyone can ptrace anything they own |
| 1 | A process can ptrace only its descendants (default on Ubuntu) |
| 2 | Admin-only (CAP_SYS_PTRACE) |
| 3 | No ptrace at all (locked) |

`gdb-attach.sh` and `strace-summary.sh --attach` both need ptrace.
On a host with scope=2 or higher, attaching as a normal user fails
silently or returns "Operation not permitted".

## Workaround 1: temporarily relax (root, on demand)

```bash
sudo sysctl -w kernel.yama.ptrace_scope=1
# now run your strace / gdb session
sudo sysctl -w kernel.yama.ptrace_scope=2
```

This does not work at scope 3, which cannot be lowered without a
reboot. Do this only for the duration of the investigation. Document
it in the incident ticket so the next person knows it was relaxed.

## Workaround 2: give your debugger CAP_SYS_PTRACE

If you can't relax `ptrace_scope` globally, grant the capability to
gdb itself:

```bash
sudo setcap cap_sys_ptrace=eip /usr/bin/gdb
```

Now any user who can run gdb can ptrace; that is itself a security
trade-off and should be reverted after the investigation:

```bash
sudo setcap -r /usr/bin/gdb
```

## Workaround 3: read /proc instead of attaching

Plenty of forensics doesn't need ptrace:

```bash
PID=12345
cat /proc/$PID/status                         # state, threads, mem
cat /proc/$PID/wchan                          # kernel wait reason
ls -la /proc/$PID/fd/                         # open files
ss -tnp | grep -w "$PID"                      # connected sockets
cat /proc/$PID/cmdline | tr '\0' ' '; echo    # full argv
cat /proc/$PID/environ | tr '\0' '\n'         # env vars
cat /proc/$PID/limits                         # resource limits
ls -la /proc/$PID/cwd /proc/$PID/exe          # cwd / binary
```

For each thread (reading `stack` needs root; without it each `cat`
says "Permission denied"):

```bash
for t in /proc/$PID/task/*/stack; do
    echo "=== $t ==="
    cat "$t"
done
```

This kernel-side stack is less detailed than gdb's user-space
backtrace, but you can see *where in the kernel* each thread is
sleeping, which is often enough.

## Workaround 4: bpftrace is your friend

If the kernel is ≥ 4.9 and you have root, `bpftrace` doesn't use
ptrace and adds little overhead:

```bash
# Count a PID's syscalls by name (printed when you press Ctrl-C):
sudo bpftrace -e 'tracepoint:syscalls:sys_enter_* /pid == 12345/ { @[probe] = count(); }'

# Show file opens:
sudo bpftrace -e 'tracepoint:syscalls:sys_enter_openat /pid == 12345/ { printf("%s\n", str(args->filename)); }'
```

## Workaround 5: perf for sampling

`perf record -F 99 -p 12345 -g -- sleep 30` samples without ptrace
and produces a profile that `flamegraph.pl` can render. Requires
root (or `kernel.perf_event_paranoid=1`).

## What to NOT do

- **Don't disable AppArmor / SELinux** to "make it work." If the
  policy was set deliberately, breaking it for a debug session is
  worse than the bug you're chasing.
- **Don't `setcap` and forget to revert.** A grep through last
  month's audit logs will turn up the unintended escalation.
- **Don't run gdb interactively against a production process** even
  if you *can*. The threads stop while you step. `gdb -batch` (the
  toolkit's wrapper) is faster and predictable.
