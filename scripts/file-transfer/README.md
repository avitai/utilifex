# File Transfer Scripts

High-performance file copying, synchronization, and transfer utilities.

## What Goes Here

- Rsync wrappers and automation
- Large-scale file transfer tools
- Synchronization utilities
- Transfer optimization scripts
- Resume-capable transfer tools
- Bandwidth-limited transfer scripts
- Remote file transfer automation

## Example Use Cases

- Backup synchronization
- Large dataset transfers
- Multi-site file replication
- Optimized small-file transfers
- Cloud storage synchronization
- Resumable bulk transfers

---

## Available Scripts

### rsync-resumable.sh

Needs rsync 3.1 or later, for `--info=progress2`. macOS ships an older one; install a current rsync with Homebrew.

A wrapper around rsync for resumable file transfers, with logging and an exclude-patterns file.

**Features:**

- Resumable transfers: an interrupted file's partial copy waits in a `.rsync-partial/`
  directory beside it (`--partial-dir`), the next run resumes from it and removes it, and the
  destination file is only ever replaced by a complete copy
- A file is copied when its size or modification time differs; a destination file newer than
  the source is left alone (`--update`); nothing at the destination is deleted
- Exclude patterns from file
- Overall progress with `--info=progress2`
- A timestamped log file per run; the copy does not depend on it, and a log directory that
  cannot be written leaves the run logging to the console
- Refuses (exit 2), for a local destination compared after resolving symbolic links, a
  destination that is the source or inside it (each run would nest the last copy one level
  deeper) and a source inside the destination
- A symbolic link at the destination where the source has a directory is replaced by a
  directory, never written through (rsync without `--keep-dirlinks`)
- Optional minimum file size (`-m`): files smaller than it are skipped, a file of exactly that
  size is copied; no minimum by default
- Dry-run mode for testing
- A schema-v1 JSON report with `--json-report=PATH`; rsync's exit status is named in it
- Exit 0 when copied, 2 when rsync did not finish the copy (or an argument is wrong), 130 when
  interrupted

**Requirements:**

- rsync 3.1 or later

**Usage:**

```bash
# Basic usage
./rsync-resumable.sh -s /source/dir/ -d /dest/dir/ -e exclude_patterns.txt

# With minimum size filter (1MB) and dry-run
./rsync-resumable.sh -s /data/ -d /backup/data/ -e exclude.txt -m 1M -n

# With paths containing spaces
./rsync-resumable.sh -s "/media/My Data/" -d /backup/ -e exclude.txt
```

**Options:**

- `-s` Source directory (trailing slash recommended to copy contents)
- `-d` Destination directory
- `-e` Exclude patterns file (one pattern per line)
- `-m` Minimum file size (default: none). Bytes, or K/M/G/T (1024-based): 512, 4k, 10M, 2G
- `-n`, `--dry-run` Dry run (preview only)
- `--json-report=PATH` Emit the standard schema-v1 report at PATH
- `--log-level=LEVEL` `DEBUG`, `INFO` (default), `WARN` or `ERROR`
- `-h`, `--help` Show help

**Example exclude file:**

```text
*.tmp
*.bak
*.log
*.swp
*.cache
node_modules/
.git/
```

---

### ultra-copy.sh

A copy utility for transfers with many small files. It packs small files into tar chunks and then runs `rclone copy` over everything.

**Features:**

- Fast path for small files using tar chunks (local source and destination only); the file
  list comes from `rclone lsjson` with the same exclude file and `--min-size`, so the tar phase
  copies exactly the files rclone would
- Chunk orchestration with ninja if installed, else GNU parallel, else sequentially
  (`--orchestrator` chooses)
- File classification by size (small vs large)
- Delta copy with `rclone copy` for everything: a file that differs in size or modification
  time (or hash, with `--checksum`) is replaced; nothing at the destination is deleted
- Optional minimum file size (`--min-size`): a file smaller than it is skipped, one of exactly
  that size is copied, in both phases; no minimum by default
- Verification with `rclone check --one-way` and the same filters (sizes only, unless
  `--checksum`; `--verify-download` compares contents); a difference exits 1
- A schema-v1 JSON report (`--json-report=PATH`)
- Bandwidth limiting for the rclone phase
- Resumable: rclone skips files already copied, and with ninja, finished tar chunks are recorded
  in a persistent cache; a chunk whose list of names changes is packed again
- Supports both local and remote transfers (via rclone)
- Refuses (exit 2), for local paths compared after resolving symbolic links, a destination that
  is the source or inside it and a source inside the destination; and a local destination that
  holds any symbolic link, which rclone and tar would write through, outside the destination
- `--verify-report PATH` keeps `rclone check`'s combined report at PATH; without it each
  difference is named in the output. Nothing the copy needs lives in the log directory
- Exit 0 when done, 1 when `--verify` found a difference, 2 when the copy was not done in full

**Requirements:**

- rclone, tar (required)
- python3 (required)
- ninja-build (optional)
- GNU parallel (optional, for parallel processing)
- pv (optional, for progress visualization)

**Usage:**

```bash
# Basic usage
./ultra-copy.sh -s /source/dir -d /dest/dir -e exclude.txt

# With custom thresholds and parallelism
./ultra-copy.sh -s /data -d /backup \
  -e exclude.txt \
  --small-thresh 128k \
  --chunk-files 10000 \
  --par-tar 4 \
  --transfers 16

# With verification and JSON report
./ultra-copy.sh -s /source -d /dest \
  -e exclude.txt \
  --verify \
  --json-report=/tmp/copy.json

# Dry run to preview
./ultra-copy.sh -s /source -d /dest \
  -e exclude.txt \
  --dry-run

# With bandwidth limit
./ultra-copy.sh -s /source -d /dest \
  -e exclude.txt \
  --bw 10M
```

**Common Options:**

- `-s` Source directory
- `-d` Destination directory
- `-e` Exclude patterns file
- `--min-size` Minimum file size to copy (default: none). Bytes, or K/M/G/T (1024-based)
- `--small-thresh` Threshold for small files (default: 64k)
- `--chunk-files` Files per tar chunk (default: 8000)
- `--par-tar` Parallel tar operations (default: 2)
- `--orchestrator` `auto` (default), `ninja`, `parallel` or `sequential`
- `--transfers` Rclone parallel transfers (default: 8)
- `--checkers` Rclone parallel checkers (default: 16)
- `--bw` rclone bandwidth limit (e.g., 10M, 1G; default 0, no limit)
- `--checksum` Use checksums instead of size+mtime
- `--no-fast-path` Skip the tar fast path; copy everything with rclone
- `-n`, `--dry-run` Preview without making changes
- `--verify` Verify transfer after completion
- `--verify-download` Download files during verification (slower but thorough)
- `--verify-report PATH` Keep `rclone check`'s combined report at PATH (needs `--verify`)
- `--json-report=PATH` Emit the standard schema-v1 report at PATH
- `--clean-cache` Delete this source/destination pair's cache before starting
- `--log-level LEVEL` `DEBUG`, `INFO` (default), `WARN` or `ERROR`
- `-h, --help` Show help

**How it works:**

1. Lists the source with `rclone lsjson` (same excludes and `--min-size`) and classifies files as "small" or "large" based on `--small-thresh`
2. For small files, when source and destination are both local: copies them in tar chunks (in parallel if ninja or GNU parallel is installed)
3. For all files: runs `rclone copy` to handle large files and anything the tar phase did not copy
4. Optionally verifies the transfer with `rclone check --one-way`

**Performance Tips:**

- Install `ninja-build` so finished chunks are skipped on a re-run
- Adjust `--par-tar` based on CPU cores
- Increase `--transfers` and `--checkers` for network transfers
- Use `--checksum` only when necessary (slower but more accurate)
- The cache directory `${XDG_CACHE_HOME:-$HOME/.cache}/utilifex/ultra-copy/<hash>/` (the XDG Base Directory Specification's place for cached data) enables resumption; `--clean-cache` clears it for the current source and destination, and `--dry-run` neither creates nor clears it
