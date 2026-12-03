# Recipe: confirm a memory leak before you bring out the heavy artillery

> **Outcome:** you sample a suspect process for long enough to see
> the shape of memory over time, decide whether you're looking at
> a leak or normal warmup, and pick the right deeper-dive tool
> (heaptrack, valgrind, bytehound) only if a leak is real.

## Why bother?

Memory profilers (heaptrack, valgrind, bytehound) are heavy:

- Valgrind/Massif: 10-50× slowdown.
- Heaptrack: a noticeable slowdown plus disk writes.
- Production restarts to attach the profiler: blast radius.

`memory-usage-tracker.sh` is dirt-cheap (one `/proc` read per
interval) and answers the prior question: **"is the climb actually
sustained, or is it just warmup / cache-fill / GC-not-yet-run?"**

The four shapes you'll see, in order of seriousness:

1. **Plateau** (RSS rises during startup, then steady).
   Normal. Not a leak. Stop here.
2. **Sawtooth** (RSS climbs, drops sharply, climbs again).
   The GC is working. Not a leak. Stop here.
3. **Step climb** (RSS climbs, plateaus, climbs again).
   Workload-correlated growth: usually expected (a cache filling).
   Investigate only if the plateau exceeds your memory budget.
4. **Monotonic climb** (RSS rises with no drops over hours).
   That's a leak. Now bring out heaptrack.

## Prerequisites

- Linux (uses `/proc/<pid>/status`).
- The PID of the process you suspect, and the ability to read
  `/proc/<pid>/status` (works for processes you own; root for
  cross-uid).
- A representative workload that runs long enough, usually 30+
  minutes for memory-related bugs.

## Steps

### 1. Get a baseline shape

```bash
scripts/performance/memory-usage-tracker.sh \
    --pid "$PID" \
    --duration 1800 \
    --interval 5 \
    --ndjson /tmp/mem.ndjson \
    --json-report=/tmp/mem.json
```

`--duration 1800 --interval 5` = 30 minutes at 5-second resolution
= 361 samples (one at the start, then one every interval). That's
enough to see all four shapes. If the process exits before the last
sample, the script keeps what it took and exits 2: the series is
partial.

### 2. Look at the JSON summary

```bash
jq '.counts | {first: .rss_first_kb, last: .rss_last_kb, growth: .rss_growth_kb, max: .rss_max_kb}' /tmp/mem.json
```

Fast triage:

- `growth ≈ 0` AND `max - first` is small → plateau. Not a leak.
- `last << max` → sawtooth (max happened earlier). Almost certainly
  GC working.
- `growth > 0` AND `last ≈ max` → still climbing. Continue.

### 3. Plot the timeseries

The NDJSON is one JSON object per line. A quick terminal plot via
Python:

```bash
python3 -c '
import json
with open("/tmp/mem.ndjson") as f:
    samples = [json.loads(line) for line in f]
for s in samples[::20]:                       # every 20th sample
    ts = s["ts_unix"]
    rss_mb = s["vm_rss_kb"] / 1024
    bar = "#" * int(rss_mb / 5)
    print(f"{ts} {rss_mb:7.1f}MB {bar}")
'
```

The bar chart at the terminal is enough to eyeball the shape. For
a real plot, load the NDJSON into a plotting tool such as
matplotlib or gnuplot.

### 4. Decide

If the plot is a plateau / sawtooth / step climb that levels off,
**stop**. The process is well-behaved. Investigate further only
when you have a reason: RSS exceeds the host's memory budget, OOM
kills, etc.

If the plot is a monotonic climb, you have a leak. Move to:

### 5. Heaptrack (Linux, allocation backtraces)

```bash
sudo apt install heaptrack heaptrack-gui
heaptrack -p "$PID"           # attach mode
# OR
heaptrack ./mybin args        # spawn mode
```

Heaptrack produces a `.zst` file. Open with:

```bash
heaptrack --analyze heaptrack.mybin.12345.zst
```

The analysis ranks allocation sites by leaked and peak memory. The
largest leaked sites are your leak.

### 6. Valgrind / Massif (cross-Unix, more thorough)

```bash
valgrind --tool=massif --pages-as-heap=yes ./mybin
ms_print massif.out.<pid>
```

Slower but works on macOS-via-Docker, on programs heaptrack can't
attach to, and produces text output that pastes cleanly into bug
reports.

### 7. Preloaded capture (bytehound)

```bash
LD_PRELOAD=/path/to/libbytehound.so ./mybin
```

Bytehound loads through `LD_PRELOAD`, so it must be present when the
process starts; it cannot attach to a running process.

## Verification

- After the suspected fix, re-run step 1 with the same workload.
- `rss_growth_kb` is meaningfully smaller (rule of thumb: <10% of the
  pre-fix value).
- The shape on the chart is plateau / sawtooth.

## Rollback

`memory-usage-tracker.sh` makes no system changes; nothing to roll
back.

If you ran `LD_PRELOAD` for bytehound: just stop the process and
restart without the env var.

## Anti-patterns

- **Ten-minute sample.** Some leaks only surface after the second
  GC cycle. Default to ≥30 min before declaring "no leak".
- **Sampling at 1ms.** Resolution that fine doesn't add signal but
  creates a 30k-line NDJSON for a 30s workload. 1-5 second interval
  is right for hour-scale tracking.
- **Heaptrack first.** It's heavy. Confirm the leak shape before
  paying the slowdown.
- **`top -p PID` instead of NDJSON.** No timeseries means no shape;
  you can't tell warmup from a leak from a single number.
- **Restarting the process to attach a profiler.** That destroys
  the leak state. Attach mode (`heaptrack -p PID`) preserves it.
