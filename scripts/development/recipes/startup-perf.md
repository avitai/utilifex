# Recipe: explain why a binary takes seconds to start

> - **Symptom:** `./server` takes 3 s to print "ready". You expect <500 ms.
> - **Goal:** identify the syscalls eating the time and fix them.

## Step 1: Get the syscall timing table

```bash
utilifex-development-strace-summary --top 10 -- ./server
```

Read the **"Top 10 syscalls by time"** table. Common patterns:

| Top syscall | Meaning | Fix |
|---|---|---|
| `connect` | DNS or TCP handshake to a slow peer (often a misconfigured DNS server or a service that's down) | Cache DNS, parallelize, or remove the dependency |
| `openat` (high count, high errors) | Searching many paths (Python `sys.path`, `LD_LIBRARY_PATH`) | Reduce search-path; precompile `.pyc`; static-link the binary |
| `read` (single huge call) | Reading a large config / model file from disk | Memory-map; lazy-load; smaller config |
| `clock_gettime` (millions of calls) | Profiling instrumentation left enabled in prod | Compile out, or use the `CLOCK_REALTIME_COARSE` clock |
| `futex` | Lock contention before the work even starts | Inspect the lock with `gdb-attach` mid-startup |
| `getrandom` | Waiting for the kernel entropy pool (rare on Linux ≥ 5.0) | `getrandom(GRND_INSECURE)`; use a different RNG |

## Step 2: Drill into the noisy syscall

```bash
strace -e trace=openat -f -t -o /tmp/openat.log ./server
wc -l /tmp/openat.log                    # how many opens?
awk -F'"' '/ENOENT/ {print $2}' /tmp/openat.log | sort -u | head
```

The list of "files the process tried to open and didn't find" is usually the
hottest tell: Python sys.path scanning, `ldconfig` cache misses,
locale lookups, etc.

## Step 3: DNS check

If `connect` was high, get the resolution times:

```bash
strace -e trace=connect,sendto,recvfrom -f -tt ./server 2>&1 | grep -E '(connect|recvfrom)' | head
```

Look for a gap of more than 100 ms between a `connect` to port 53
and the `recvfrom` that follows it: that's a DNS resolver problem,
not your code.

## Step 4: Dynamic linker check

If `openat` and `read` are both low but the binary is still slow:

```bash
LD_DEBUG=symbols,reloc ./server 2> /tmp/lddebug.log; wc -l /tmp/lddebug.log
```

For Python: `python -X importtime your_script.py` prints per-import
times.

## Step 5: Cache the answer

Once you know what was slow, leave a record:

```bash
utilifex-development-strace-summary --top 10 \
    --json-report /tmp/before-fix.json -- ./server
# fix the slow thing
utilifex-development-strace-summary --top 10 \
    --json-report /tmp/after-fix.json -- ./server
diff <(jq .counts /tmp/before-fix.json) <(jq .counts /tmp/after-fix.json)
```

This is the engineering loop: measure, change, re-measure, and paste
the JSON-report delta into the PR description.

## What to NOT do

- **Don't optimize without numbers.** The "obvious" hot syscall is
  often not the one eating time; the table tells you.
- **Don't optimize startup if it doesn't matter.** A long-running
  daemon with 3 s startup probably doesn't merit the effort. CLI
  tools and CI runners do.
