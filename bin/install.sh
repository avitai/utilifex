#!/usr/bin/env bash
#
# install.sh: install selected `utilifex` scripts as commands in a $PATH directory.
#
# Each command is a short launcher that names its script in this clone, and for a
# Python script the clone's interpreter as well. A symbolic link would not do: a shell
# script finds lib/bash/ from its own location, and a Python script needs the packages
# in .venv, so neither runs when started through a link in another directory. Binding a
# command to its environment at install time is what dh_python3, Homebrew and Nix do.
#
# A Python script, and a shell script whose header says `Python-Environment: required`, runs under
# the clone's interpreter, <clone>/.venv/bin/python, which the installer makes from the lock when it
# is missing. Before it reports success it checks that every launcher it wrote can start: the
# script and, where one is named, the interpreter exist and are executable, and one Python and one
# shell command answer --version through their launchers. A launcher that cannot start ends the run
# with 2, naming it and why.
#
# Idempotent. Replaces only launchers it wrote, and refuses to overwrite anything else: a file
# or a symbolic link at a launcher's path that it did not write is left as it is, named, and the
# run ends with status 1 (docs/style.md: a finding) after installing the rest. A failure it did
# not foresee ends the run with 2 (lib/bash/traps.sh).
#
# Usage:
#   bin/install.sh                       # install all scripts to ~/.local/bin
#   bin/install.sh --prefix /opt/local   # custom destination
#   bin/install.sh --only=git,docker     # only these categories
#   bin/install.sh --uninstall           # remove the launchers it wrote
#   bin/install.sh --dry-run             # print what would happen
#   bin/install.sh --list                # print install plan and exit (no fs touch)
#   bin/install.sh --include-held        # install the held scripts too
#
# A script is installed only when its header says `Status: released` (docs/style.md, "Required
# header"); a held one stays in the clone and is named at the end with its Held-Reason, and
# --include-held installs it as well. A launcher this clone wrote for a script that has been held
# since is removed (said at INFO), unless --include-held is given; a file anyone else wrote there
# is left alone. A header whose Status is missing or neither value is read by header_status
# (lib/bash/headers.sh) as an error, never as either state: that script is neither installed nor
# removed, it is named at the end, and the run exits 2. --list and --dry-run show each script's
# status, say that they change nothing, and change nothing: no launcher, no environment, no log.
#
set -Eeuo pipefail

# The directories by parameter expansion: no command runs before the library loads.
SCRIPT_DIR=.
[[ ${BASH_SOURCE[0]} != */* ]] || SCRIPT_DIR="${BASH_SOURCE[0]%/*}/"
[[ $SCRIPT_DIR == /* ]] || SCRIPT_DIR="./$SCRIPT_DIR"
SCRIPT_DIR="$(cd -- "$SCRIPT_DIR" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
LIB_BASH="$REPO_ROOT/lib/bash"

# shellcheck source=../lib/bash/portable.sh
. "$LIB_BASH/portable.sh"
# shellcheck source=../lib/bash/log.sh
. "$LIB_BASH/log.sh"
# shellcheck source=../lib/bash/traps.sh
. "$LIB_BASH/traps.sh"
# shellcheck source=../lib/bash/dryrun.sh
. "$LIB_BASH/dryrun.sh"
# shellcheck source=../lib/bash/args.sh
. "$LIB_BASH/args.sh"
# shellcheck source=../lib/bash/files.sh
. "$LIB_BASH/files.sh"
# shellcheck source=../lib/bash/headers.sh
. "$LIB_BASH/headers.sh"

# The name --version prints: the file's name without .sh, as every shell script prints its own.
SCRIPT_NAME="${BASH_SOURCE[0]##*/}"
SCRIPT_NAME="${SCRIPT_NAME%.sh}"
PREFIX="${HOME}/.local/bin"
ONLY=""
ONLY_GIVEN=0
UNINSTALL=0
LIST=0
INCLUDE_HELD=0

usage() {
  cat <<'EOF'
install.sh: install utilifex scripts as commands in a $PATH directory.

Options:
  --prefix DIR        target directory, an absolute path (default: ~/.local/bin)
  --only=cat1,cat2    install only scripts in these categories (each one of
                      the directories under scripts/)
  --uninstall         remove the launchers it wrote under PREFIX
  -n, --dry-run       print what would happen; change nothing
  --list              print the install plan, each script with its status, and
                      exit (no fs changes)
  --include-held      install the held scripts too: those whose header says
                      Status: held, not yet released (by default each is named,
                      with its reason, and left out, and a launcher this clone
                      wrote for it earlier is removed)
  --version           print the version and exit
  -h, --help          this help

A Python script, and a shell script whose header says Python-Environment:
required, runs under the clone's interpreter, .venv/bin/python, which is made
from the lock (uv sync --locked) when it is missing. Every launcher written is
checked before the run reports success.

Exit status: 0 installed; 1 a file it did not write stands at a launcher's path
and was left (named); 2 not done (a bad option, a write that failed, a launcher
written that cannot start, a script whose header's Status is missing or neither
released nor held).
EOF
}

# DRY_RUN from the environment: 1, 0 or unset, as every script reads it; anything else exits 2.
dry_run_validate
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --version)
      args_print_version
      exit 0
      ;;
    --prefix)
      require_value "$@"
      PREFIX="$2"
      shift 2
      ;;
    --prefix=*)
      PREFIX="${1#*=}"
      shift
      ;;
    --only)
      require_value "$@"
      ONLY="$2" ONLY_GIVEN=1
      shift 2
      ;;
    --only=*)
      ONLY="${1#*=}" ONLY_GIVEN=1
      shift
      ;;
    --uninstall)
      UNINSTALL=1
      shift
      ;;
    -n | --dry-run)
      # shellcheck disable=SC2034 # read by would_run in lib/bash/dryrun.sh
      DRY_RUN=1
      shift
      ;;
    --list)
      LIST=1
      shift
      ;;
    --include-held)
      INCLUDE_HELD=1
      shift
      ;;
    *)
      printf '[ERROR] unknown arg: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

# shellcheck disable=SC2034 # read by lib/bash/log.sh, sourced above
UTILIFEX_LOG_LEVEL=INFO
trap_init
# Under $LOG_DIR, by default $XDG_STATE_HOME/utilifex/logs: never inside the clone, which the
# user installing from it may not be able to write. A listing and a dry run change nothing, a log
# included: they write to the console only.
if ((LIST == 0)) && ! would_run; then
  log_init "install"
fi

# Decide which categories to consider.
ALL_CATS=(
  automation backup database development docker file-transfer
  git monitoring networking performance security system text-processing
)
# The values are checked before anything is written: a mistyped category or prefix installs
# nothing rather than part of what was asked.
[[ $PREFIX == /* ]] || die "--prefix must be an absolute path: $PREFIX"
if ((ONLY_GIVEN == 1)); then
  [[ -n $ONLY ]] || die "--only needs at least one category: ${ALL_CATS[*]}"
  IFS=',' read -r -a CATS <<<"$ONLY"
  for cat in "${CATS[@]}"; do
    [[ " ${ALL_CATS[*]} " == *" $cat "* ]] || die "--only: no category named '$cat' (categories: ${ALL_CATS[*]})"
  done
else
  CATS=("${ALL_CATS[@]}")
fi

# The `bin/` utilities to install; these are always installed.
BIN_UTILS=(new-script check-deps find-script gen-index job)

VENV_PYTHON="$REPO_ROOT/.venv/bin/python"
# The second line of every launcher; what marks a file in PREFIX as this clone's.
LAUNCHER_MARK="# utilifex launcher for $REPO_ROOT"

# read_launcher_mark PATH: set LAUNCHER_OURS to 1 when PATH is a launcher this clone wrote (a
# regular file, not a link, whose second line is LAUNCHER_MARK), else to 0. Called as a plain
# command and read from the variable, so set -e stays in force inside it.
read_launcher_mark() {
  local path="$1" first="" second=""
  LAUNCHER_OURS=0
  [[ -f $path && ! -L $path && -r $path ]] || return 0
  # read's status 1 is the end of the file: a file of fewer than two lines is not a launcher.
  { IFS= read -r first && IFS= read -r second; } <"$path" || return 0
  [[ $second != "$LAUNCHER_MARK" ]] || LAUNCHER_OURS=1
}

# read_interpreter SRC: set SCRIPT_IS_PYTHON to 1 when the #! line of SRC names python, else 0;
# set NEEDS_ENVIRONMENT to 1 when SRC runs under the clone's interpreter: a Python script, or a
# shell script whose header says `Python-Environment: required` (config-validator.sh, held, reads YAML
# with it), else 0.
read_interpreter() {
  local first="" declared=""
  SCRIPT_IS_PYTHON=0 NEEDS_ENVIRONMENT=0
  [[ -r $1 ]] || die "cannot read $1"
  # read's status 1 is the end of the file, which a one-line script without a newline reaches
  # with its line read all the same.
  IFS= read -r first <"$1" || :
  [[ $first != '#!'*python* ]] || SCRIPT_IS_PYTHON=1 NEEDS_ENVIRONMENT=1
  # header_field's status 1 is a header without the field: such a script needs no environment.
  header_field declared "$1" Python-Environment || :
  case "$declared" in
    '') ;;
    required) NEEDS_ENVIRONMENT=1 ;;
    *) die "$1: Python-Environment is \"$declared\"; the one value it takes is required" ;;
  esac
}

sh_quote() {
  # Print $1 as one single-quoted word for /bin/sh.
  printf "'%s'" "${1//\'/\'\\\'\'}"
}

ENVIRONMENT_READY=0
ensure_environment() {
  # The Python scripts import `utilifex` and its dependencies from the clone's .venv.
  ((ENVIRONMENT_READY == 1)) && return 0
  if would_run; then
    [[ -x $VENV_PYTHON ]] || note "DRY-RUN build the Python scripts' environment in $REPO_ROOT/.venv from the lock"
    ENVIRONMENT_READY=1
    return 0
  fi
  # A failed import is the answer, not an error to show: the environment is (re)built below.
  if [[ ! -x $VENV_PYTHON ]] || ! "$VENV_PYTHON" -c 'import utilifex, typer' 2>/dev/null; then
    if ! command -v uv >/dev/null 2>&1; then
      die "the Python scripts need the environment in $REPO_ROOT/.venv and uv is not on PATH to build it; install uv, then run: (cd $REPO_ROOT && uv sync --locked)"
    fi
    note "building the Python scripts' environment in $REPO_ROOT/.venv from the lock"
    # --inexact: leave what a contributor has added to the environment in place. uv makes the
    # environment at $UV_PROJECT_ENVIRONMENT when that is set, and the launchers name the clone's
    # .venv, which they find from any shell later, with or without that variable: so the sync is
    # run without it, and makes the environment the launchers name.
    (cd "$REPO_ROOT" && env -u UV_PROJECT_ENVIRONMENT uv sync --locked --inexact)
  fi
  ENVIRONMENT_READY=1
}

# The launchers at a path the installer would not overwrite; named at the end, exit 1.
SKIPPED=()
# The launchers this run wrote, each with the script it runs and whether that needs the clone's
# interpreter, and the first it wrote of a Python and of a shell command: each is checked before
# the run reports success (verify_launchers).
WRITTEN=() WRITTEN_SCRIPTS=() WRITTEN_NEEDS=()
FIRST_PYTHON="" FIRST_SHELL=""
# The launchers written that cannot start, each with why: named at the end, exit 2.
CANNOT_START=()
# The held scripts left out, as "command: reason"; named at the end.
HELD_SKIPPED=()

# The scripts whose header's Status is missing or neither value: named at the end, exit 2.
BAD_STATUS=()

# read_status SRC: set SCRIPT_STATUS to "released" or "held: REASON" by header_status
# (lib/bash/headers.sh), the reader args.sh and utilifex.cli use too; to "" for a header whose
# Status is missing or neither value, which is an error, never either state (named at the end).
read_status() {
  local status reason rc=0
  SCRIPT_STATUS=""
  header_status status reason "$1" || rc=$?
  case "$rc" in
    0) SCRIPT_STATUS="$status${reason:+: $reason}" ;;
    1) BAD_STATUS+=("$1: $HEADER_PROBLEM") ;;
    *) BAD_STATUS+=("$1: no header to read a Status from") ;;
  esac
}

# remove_held_launcher NAME: a launcher this clone wrote for a script that is now held, and is not
# being installed, is removed, so a held script does not stay installed from an earlier run. A
# file anyone else wrote at that path is left alone.
remove_held_launcher() {
  local link="$PREFIX/$1"
  read_launcher_mark "$link"
  ((LAUNCHER_OURS == 1)) || return 0
  if would_run; then
    note "DRY-RUN remove the launcher $link of a held script"
    return 0
  fi
  rm -f -- "$link"
  note "held, not yet released: removed its launcher $link"
}

write_launcher() {
  # $1 = absolute source, $2 = launcher path. Written whole or not at all, never through a
  # symbolic link (lib/bash/files.sh).
  local src="$1" link="$2" command tmp tmp_operand
  command="$(sh_quote "$src")"
  read_interpreter "$src"
  if ((SCRIPT_IS_PYTHON == 1)); then
    command="$(sh_quote "$VENV_PYTHON") $command"
  fi
  output_begin tmp "$link" || die "cannot write the launcher $link"
  printf '#!/bin/sh\n%s\nexec %s "$@"\n' "$LAUNCHER_MARK" "$command" >"$tmp"
  # BSD chmod reads no option after the mode, so `--` there is a file: path_operand guards it.
  path_operand tmp_operand "$tmp"
  chmod +x "$tmp_operand"
  output_commit "$tmp" "$link" || die "cannot write the launcher $link"
}

install_launcher() {
  # $1 = absolute source, $2 = command name in PREFIX, $3 = its status as --list shows it (none
  # for a bin/ utility)
  local src="$1" name="$2" link="$PREFIX/$2" shown="${3:+ ($3)}"
  if ((LIST == 1)); then
    printf '%s -> %s%s\n' "$link" "$src" "$shown"
    return 0
  fi
  read_launcher_mark "$link"
  if [[ -e $link || -L $link ]] && ((LAUNCHER_OURS == 0)); then
    warn "skipping (not written by this installer): $link"
    SKIPPED+=("$link")
    return 0
  fi
  read_interpreter "$src"
  if ((NEEDS_ENVIRONMENT == 1)); then
    ensure_environment
  fi
  if would_run; then
    note "DRY-RUN write launcher $link -> $src$shown"
    return 0
  fi
  mkdir -p -- "$PREFIX"
  write_launcher "$src" "$link"
  WRITTEN+=("$link") WRITTEN_SCRIPTS+=("$src") WRITTEN_NEEDS+=("$NEEDS_ENVIRONMENT")
  if ((SCRIPT_IS_PYTHON == 1)); then
    [[ -n $FIRST_PYTHON ]] || FIRST_PYTHON="$link"
  else
    [[ -n $FIRST_SHELL ]] || FIRST_SHELL="$link"
  fi
  note "installed $name -> $src"
}

# answers_version LINK: run `LINK --version` as a shell with a bare environment would; record
# LINK in CANNOT_START, with what it printed, when it fails.
answers_version() {
  local output rc=0
  output="$(env -i PATH="$PATH" HOME="$HOME" "$1" --version 2>&1)" || rc=$?
  ((rc == 0)) || CANNOT_START+=("$1: --version exited $rc: ${output:-no output}")
}

# verify_launchers: every launcher written names a script, and the interpreter where it needs
# one, that exist and are executable; one Python and one shell command answer --version through their
# launchers. What fails is recorded in CANNOT_START.
verify_launchers() {
  local i link
  for i in "${!WRITTEN[@]}"; do
    link="${WRITTEN[i]}"
    if [[ ! -x ${WRITTEN_SCRIPTS[i]} ]]; then
      CANNOT_START+=("$link: its script ${WRITTEN_SCRIPTS[i]} is not an executable file")
    elif ((WRITTEN_NEEDS[i] == 1)) && [[ ! -x $VENV_PYTHON ]]; then
      CANNOT_START+=("$link: the interpreter it runs under, $VENV_PYTHON, is not an executable file (make it with: cd $REPO_ROOT && uv sync --locked)")
    fi
  done
  # A failed start already recorded is not run again: its reason is the one above.
  ((${#CANNOT_START[@]} == 0)) || return 0
  [[ -z $FIRST_PYTHON ]] || answers_version "$FIRST_PYTHON"
  [[ -z $FIRST_SHELL ]] || answers_version "$FIRST_SHELL"
}

remove_launcher() {
  local link="$1"
  read_launcher_mark "$link"
  if ((LAUNCHER_OURS == 1)); then
    note "removing $link"
    xrun rm -f -- "$link"
  fi
}

if [[ $UNINSTALL -eq 1 ]]; then
  if would_run; then
    note "DRY-RUN: what uninstalling from $PREFIX would do; nothing is removed"
  else
    note "uninstalling from $PREFIX"
  fi
  shopt -s nullglob
  for link in "$PREFIX"/*; do
    remove_launcher "$link"
  done
  shopt -u nullglob
  exit 0
fi

if ((LIST == 1)); then
  printf 'The install plan for %s; nothing is installed (--list):\n' "$PREFIX"
elif would_run; then
  note "DRY-RUN: what an install into $PREFIX would do; nothing is installed or changed"
else
  note "installing to $PREFIX"
fi

# Install bin/ utilities (always).
for util in "${BIN_UTILS[@]}"; do
  src="$REPO_ROOT/bin/$util"
  [[ -x $src ]] || {
    warn "missing $src: skipped"
    continue
  }
  install_launcher "$src" "utilifex-$util"
done

# Install scripts under selected categories that are executable.
for cat in "${CATS[@]}"; do
  cat_dir="$REPO_ROOT/scripts/$cat"
  [[ -d $cat_dir ]] || continue
  shopt -s nullglob
  for script in "$cat_dir"/*.sh "$cat_dir"/*.py; do
    [[ -x $script ]] || continue
    base="${script##*/}"
    base_no_ext="${base%.*}"
    read_status "$script"
    # A status that cannot be read is neither state: not installed, not removed, named below.
    [[ -n $SCRIPT_STATUS ]] || continue
    if [[ $SCRIPT_STATUS != released ]] && ((INCLUDE_HELD == 0)); then
      if ((LIST == 1)); then
        printf '%s -> %s (%s; not installed without --include-held)\n' \
          "$PREFIX/utilifex-$cat-$base_no_ext" "$script" "$SCRIPT_STATUS"
      else
        remove_held_launcher "utilifex-$cat-$base_no_ext"
      fi
      HELD_SKIPPED+=("utilifex-$cat-$base_no_ext: ${SCRIPT_STATUS#held: }")
      continue
    fi
    install_launcher "$script" "utilifex-$cat-$base_no_ext" "$SCRIPT_STATUS"
  done
  shopt -u nullglob
done

if ((${#HELD_SKIPPED[@]} > 0)); then
  note "held, not yet released, so not installed (--include-held installs them):"
  for held in "${HELD_SKIPPED[@]}"; do
    note "  $held"
  done
fi
verify_launchers
rc=0
if ((${#CANNOT_START[@]} > 0)); then
  warn "installed, but these commands cannot start:"
  for problem in "${CANNOT_START[@]}"; do
    warn "  $problem"
  done
  rc=2
elif ((LIST == 1)); then
  :
elif would_run; then
  note "DRY-RUN: done; nothing was installed or changed"
else
  note "done. Make sure $PREFIX is on your PATH:"
  note "  echo 'export PATH=\"$PREFIX:\$PATH\"' >> ~/.bashrc"
fi
if ((${#SKIPPED[@]} > 0)); then
  warn "not installed, a file this installer did not write is in the way (remove it and re-run):"
  for link in "${SKIPPED[@]}"; do
    warn "  $link"
  done
  ((rc == 2)) || rc=1
fi
# Where both apply, 2: a run that could not read every script's status, or wrote a launcher that
# cannot start, did not do its job.
if ((${#BAD_STATUS[@]} > 0)); then
  warn "not installed, its header's Status is missing or neither released nor held (fix the header; threat-model-check names it):"
  for bad in "${BAD_STATUS[@]}"; do
    warn "  $bad"
  done
  rc=2
fi
exit "$rc"
