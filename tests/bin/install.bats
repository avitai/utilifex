#!/usr/bin/env bats
#
# Tests for bin/install.sh, which writes a launcher for each `utilifex` script.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  PREFIX="$TEST_TMPDIR/prefix"
  mkdir -p "$PREFIX"
  export PREFIX
  INSTALL_SH="$UTILIFEX_REPO_ROOT/bin/install.sh"
}

teardown() {
  utilifex_test_teardown
}

# Run an installed command as a fresh shell would: none of the test's variables, and no
# activated environment.
run_installed() {
  local name="$1"
  shift
  run env -i PATH="$PATH" HOME="$HOME" "$PREFIX/$name" "$@"
}

# --- happy paths ---------------------------------------------------------

@test "install --list emits a non-empty plan and touches no fs" {
  run "$INSTALL_SH" --prefix "$PREFIX" --list
  [ "$status" -eq 0 ]
  # Plan mentions one of the repo's bin utilities.
  [[ "$output" == *"utilifex-new-script"* ]]
  # Plan mentions at least one category script.
  [[ "$output" == *"utilifex-security-"* ]]
  # No links actually created.
  [ -z "$(ls -A "$PREFIX" 2>/dev/null)" ]
}

@test "install --only=security creates only that category's links" {
  run "$INSTALL_SH" --prefix "$PREFIX" --only=security
  [ "$status" -eq 0 ]
  # Security scripts present. These tests name a released script: a held one is not installed
  # without --include-held.
  [ -x "$PREFIX/utilifex-security-sshd-config-auditor" ]
  [ ! -e "$PREFIX/utilifex-security-cert-expiry-monitor" ]
  # Other categories absent.
  [ ! -e "$PREFIX/utilifex-git-nuke-merged-branches" ]
  [ ! -e "$PREFIX/utilifex-database-migration-safety-checker" ]
  # bin/ utilities still installed.
  [ -x "$PREFIX/utilifex-new-script" ]
}

@test "install is idempotent: a second run rewrites its own launchers" {
  "$INSTALL_SH" --prefix "$PREFIX" --only=security >/dev/null
  before="$(cat "$PREFIX/utilifex-security-sshd-config-auditor")"
  run "$INSTALL_SH" --prefix "$PREFIX" --only=security
  [ "$status" -eq 0 ]
  after="$(cat "$PREFIX/utilifex-security-sshd-config-auditor")"
  [ "$before" = "$after" ]
}

# macOS CI: "chmod: --: No such file or directory" from `chmod +x -- FILE`, since BSD chmod
# reads no option after the mode (tests/_helpers.bash, stand_in_bsd_chmod).
@test "install writes its launchers with a chmod that reads its arguments as macOS's does" {
  stand_in_bsd_chmod
  PATH="$TEST_TMPDIR/bin:$PATH" run "$INSTALL_SH" --prefix "$PREFIX" --only=git
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/utilifex-git-worktree-helper" ]
  [[ "$output" != *"No such file"* ]]
}

# --- the installed commands run ------------------------------------------

@test "an installed shell command runs from a shell that knows nothing of the clone" {
  "$INSTALL_SH" --prefix "$PREFIX" --only=git >/dev/null
  run_installed utilifex-git-nuke-merged-branches --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"nuke-merged-branches"* ]]
}

@test "an installed Python command runs without an activated environment" {
  "$INSTALL_SH" --prefix "$PREFIX" --only=docker >/dev/null
  run_installed utilifex-docker-registry-cleanup --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage"* ]]
}

@test "every installed command answers --help" {
  # --include-held: every script, the held ones too, whose --help starts "HELD".
  "$INSTALL_SH" --prefix "$PREFIX" --include-held >/dev/null
  local count=0 failed=""
  for command in "$PREFIX"/utilifex-*; do
    count=$((count + 1))
    env -i PATH="$PATH" HOME="$HOME" "$command" --help >/dev/null 2>&1 || failed+=" ${command##*/}"
  done
  # Fifty scripts and five tools; a sweep over nothing would pass.
  [ "$count" -ge 55 ]
  [ -z "$failed" ] || { echo "failed:$failed"; false; }
}

@test "install stops when the Python scripts have no environment to run in" {
  # A clone with no .venv, and no uv on PATH to build one.
  local clone="$TEST_TMPDIR/clone"
  mkdir -p "$clone/bin" "$clone/scripts/docker"
  cp "$INSTALL_SH" "$clone/bin/"
  cp -R "$UTILIFEX_REPO_ROOT/lib" "$clone/"
  cp "$UTILIFEX_REPO_ROOT/scripts/docker/registry-cleanup.py" "$clone/scripts/docker/"
  system_path env tr
  run env -i PATH="$TEST_TMPDIR/sys" HOME="$HOME" "$clone/bin/install.sh" --prefix "$PREFIX" --only=docker
  [ "$status" -ne 0 ]
  [[ "$output" == *"uv sync --locked"* ]]
  [ -z "$(ls -A "$PREFIX" 2>/dev/null)" ]
}

# env_clone CATEGORY SCRIPT...: a clone holding the installer, the library and the named scripts
# of CATEGORY, and no environment: none of the bin/ tools, so no launcher but these needs one.
env_clone() {
  local category="$1" script
  shift
  CLONE="$TEST_TMPDIR/clone"
  mkdir -p "$CLONE/bin" "$CLONE/scripts/$category"
  cp "$INSTALL_SH" "$CLONE/bin/"
  cp -R "$UTILIFEX_REPO_ROOT/lib" "$CLONE/"
  for script in "$@"; do
    cp "$UTILIFEX_REPO_ROOT/scripts/$category/$script" "$CLONE/scripts/$category/"
  done
}

# stand_in_uv: a uv whose `sync` makes the environment where uv makes it, at
# $UV_PROJECT_ENVIRONMENT when that is set ("the path to use for the project virtual
# environment", uv's documentation of the variable), else at .venv in the project: an
# interpreter that runs this repository's own, so the scripts it starts import utilifex.
stand_in_uv() {
  stand_in uv "$(printf '%s\n' \
    'target="${UV_PROJECT_ENVIRONMENT:-$PWD/.venv}"' \
    '[[ $target == /* ]] || target="$PWD/$target"' \
    'mkdir -p "$target/bin"' \
    "printf '#!/bin/sh\\nexec %s \"\$@\"\\n' $(printf '%q' "$(printf '%q' "$UTILIFEX_REPO_ROOT/.venv/bin/python")") >\"\$target/bin/python\"" \
    'chmod +x "$target/bin/python"')"
}

@test "install makes the clone's own environment when UV_PROJECT_ENVIRONMENT names another" {
  # The launchers name <clone>/.venv/bin/python and run later from shells that do not carry the
  # variable, so the environment the installer makes is that one, whatever the caller's shell says.
  env_clone docker registry-cleanup.py image-vuln-scan.sh
  stand_in_uv
  UV_PROJECT_ENVIRONMENT="$TEST_TMPDIR/elsewhere" PATH="$TEST_TMPDIR/bin:$PATH" \
    run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=docker
  [ "$status" -eq 0 ]
  [ "$(argv_count uv)" -eq 1 ]
  [ -x "$CLONE/.venv/bin/python" ]
  [ ! -e "$TEST_TMPDIR/elsewhere" ]
  run_installed utilifex-docker-registry-cleanup --version
  [ "$status" -eq 0 ]
  [[ "$output" == "registry-cleanup "* ]]
}

@test "install exits 2 naming the interpreter when a launcher it wrote cannot start" {
  # A uv that reports success and makes nothing: the launchers would fail with "not found".
  env_clone docker registry-cleanup.py image-vuln-scan.sh
  stand_in uv 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=docker
  [ "$status" -eq 2 ]
  [[ "$output" == *"$CLONE/.venv/bin/python"* ]]
  [[ "$output" != *"on your PATH"* ]]
}

@test "install makes the environment for a shell script whose header says it needs one" {
  # config-validator.sh is a shell script that reads YAML under the clone's interpreter; with no
  # Python launcher beside it, the installer still makes the environment it needs.
  env_clone text-processing config-validator.sh
  grep -q '^# Python-Environment: required$' "$CLONE/scripts/text-processing/config-validator.sh"
  stand_in_uv
  PATH="$TEST_TMPDIR/bin:$PATH" \
    run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=text-processing --include-held
  [ "$status" -eq 0 ]
  [ "$(argv_count uv)" -eq 1 ]
  [ -x "$CLONE/.venv/bin/python" ]
}

@test "install --list and --dry-run say they change nothing, and write no log" {
  local mode
  for mode in --list --dry-run; do
    run "$INSTALL_SH" --prefix "$PREFIX" --only=security "$mode"
    [ "$status" -eq 0 ]
    [[ "$output" != *"installing to"* ]]
    [[ "$output" != *"done."* ]]
    [[ "$output" == *"nothing is installed"* ]]
  done
  [ ! -e "$XDG_STATE_HOME" ]
}

@test "install --uninstall removes only its own launchers" {
  # Pre-seed PREFIX with a foreign file the uninstall must not touch.
  echo "do not delete" >"$PREFIX/foreign.txt"
  ln -s /usr/bin/true "$PREFIX/foreign-symlink"

  "$INSTALL_SH" --prefix "$PREFIX" --only=security >/dev/null
  [ -x "$PREFIX/utilifex-security-sshd-config-auditor" ]

  run "$INSTALL_SH" --prefix "$PREFIX" --uninstall
  [ "$status" -eq 0 ]

  # The launcher is gone.
  [ ! -e "$PREFIX/utilifex-security-sshd-config-auditor" ]
  # Foreign artifacts intact.
  [ -f "$PREFIX/foreign.txt" ]
  [ -L "$PREFIX/foreign-symlink" ]
  [ "$(cat "$PREFIX/foreign.txt")" = "do not delete" ]
}

# --- safety paths --------------------------------------------------------

@test "install refuses to overwrite a file it did not write, and says so with exit 1" {
  # Plant a real file at a path the installer would otherwise want. Leaving it is right; the
  # command it stands in for was not installed, which is a finding (docs/style.md, status 1).
  printf 'real file\n' >"$PREFIX/utilifex-security-sshd-config-auditor"

  run "$INSTALL_SH" --prefix "$PREFIX" --only=security
  [ "$status" -eq 1 ]
  [[ "$output" == *"$PREFIX/utilifex-security-sshd-config-auditor"* ]]
  # Real file untouched, still has its content; the rest was installed.
  [ -f "$PREFIX/utilifex-security-sshd-config-auditor" ]
  [ "$(cat "$PREFIX/utilifex-security-sshd-config-auditor")" = "real file" ]
  [ -x "$PREFIX/utilifex-security-permission-auditor" ]
}

@test "install never writes through a dangling symbolic link at a launcher's path" {
  ln -s "$TEST_TMPDIR/victim" "$PREFIX/utilifex-security-sshd-config-auditor"
  run "$INSTALL_SH" --prefix "$PREFIX" --only=security
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/victim" ]
  [ -L "$PREFIX/utilifex-security-sshd-config-auditor" ]
}

@test "install exits 2, not 1, when a launcher cannot be written" {
  # A failure the script did not foresee is "could not do its job" (docs/style.md): 2.
  printf 'x' >"$TEST_TMPDIR/a-file"
  run "$INSTALL_SH" --prefix "$TEST_TMPDIR/a-file/bin" --only=security
  [ "$status" -eq 2 ]
}

@test "install refuses DRY_RUN=true from the environment before writing anything" {
  DRY_RUN=true run "$INSTALL_SH" --prefix "$PREFIX" --only=security
  [ "$status" -eq 2 ]
  [[ "$output" == *DRY_RUN* ]]
  [ -z "$(ls -A "$PREFIX")" ]
}

@test "install and uninstall under --dry-run, and --list, change nothing in the prefix or the state" {
  "$INSTALL_SH" --prefix "$PREFIX" --only=security >/dev/null
  printf 'foreign\n' >"$PREFIX/foreign.txt"
  # The state directory holds the log of the install above: a run that changes nothing adds none.
  [ -d "$XDG_STATE_HOME" ]
  local before state
  before="$(tree_snapshot "$PREFIX")"
  state="$(tree_snapshot "$XDG_STATE_HOME")"
  run "$INSTALL_SH" --prefix "$PREFIX" --only=git --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$PREFIX")" "$before"
  assert_equal "$(tree_snapshot "$XDG_STATE_HOME")" "$state"
  run "$INSTALL_SH" --prefix "$PREFIX" --only=git --list
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$PREFIX")" "$before"
  assert_equal "$(tree_snapshot "$XDG_STATE_HOME")" "$state"
  run "$INSTALL_SH" --prefix "$PREFIX" --uninstall --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$PREFIX")" "$before"
  assert_equal "$(tree_snapshot "$XDG_STATE_HOME")" "$state"
}

@test "install --dry-run writes nothing" {
  run "$INSTALL_SH" --prefix "$PREFIX" --only=security --dry-run
  [ "$status" -eq 0 ]
  # Empty PREFIX after dry run.
  [ -z "$(ls -A "$PREFIX" 2>/dev/null)" ]
}

@test "install rejects unknown args with non-zero exit" {
  run "$INSTALL_SH" --prefix "$PREFIX" --bogus-flag
  [ "$status" -ne 0 ]
}

@test "install --uninstall is a no-op against an empty prefix" {
  run "$INSTALL_SH" --prefix "$PREFIX" --uninstall
  [ "$status" -eq 0 ]
}

# --- combination paths ---------------------------------------------------

@test "install --only with multiple categories installs both" {
  run "$INSTALL_SH" --prefix "$PREFIX" --only=security,git
  [ "$status" -eq 0 ]
  # At least one script from each.
  ls "$PREFIX"/utilifex-security-* >/dev/null
  ls "$PREFIX"/utilifex-git-* >/dev/null
  # An unselected category is absent.
  [ -z "$(ls -A "$PREFIX"/utilifex-database-* 2>/dev/null || true)" ]
}

@test "install --uninstall ignores foreign symlinks pointing outside the repo" {
  # A foreign symlink that targets outside REPO_ROOT must survive uninstall.
  ln -s /usr/bin/true "$PREFIX/foreign-link"
  "$INSTALL_SH" --prefix "$PREFIX" --only=security >/dev/null
  run "$INSTALL_SH" --prefix "$PREFIX" --uninstall
  [ "$status" -eq 0 ]
  [ -L "$PREFIX/foreign-link" ]
}

# --- option values -------------------------------------------------------

@test "install --prefix or --only given no value exits 2 naming the option" {
  local option
  for option in --prefix --only; do
    run "$INSTALL_SH" "$option"
    [ "$status" -eq 2 ]
    [[ "$output" == *"option $option requires a value"* ]]
    [[ "$output" != *"unbound variable"* ]]
  done
  [ -z "$(ls -A "$PREFIX" 2>/dev/null)" ]
}

@test "install --prefix with an empty value exits 2 and writes nothing" {
  run "$INSTALL_SH" --prefix= --only=security
  [ "$status" -eq 2 ]
  [[ "$output" == *"--prefix"* ]]
}

@test "install --only naming a category that does not exist exits 2 before installing anything" {
  run "$INSTALL_SH" --prefix "$PREFIX" --only=security,secrity
  [ "$status" -eq 2 ]
  [[ "$output" == *"secrity"* ]]
  [ -z "$(ls -A "$PREFIX" 2>/dev/null)" ]
  run "$INSTALL_SH" --prefix "$PREFIX" --only=
  [ "$status" -eq 2 ]
  [ -z "$(ls -A "$PREFIX" 2>/dev/null)" ]
}

@test "install --prefix takes a value starting with - as its value, and wants an absolute path" {
  run "$INSTALL_SH" --prefix -h --list
  [ "$status" -eq 2 ]
  [[ "$output" == *"--prefix must be an absolute path: -h"* ]]
  [[ "$output" != *"Options:"* ]]
}

# --- the release status ----------------------------------------------------
# A held script (docs/style.md, "Required header": `Status: held` and a `Held-Reason:`) stays in
# the clone and is not installed unless asked for: the toolkit is published in stages.

# held_clone: a clone holding the installer, the library, worktree-helper.sh as it is (released)
# and nuke-merged-branches.sh marked held.
held_clone() {
  CLONE="$TEST_TMPDIR/clone"
  mkdir -p "$CLONE/bin" "$CLONE/scripts/git"
  cp "$INSTALL_SH" "$CLONE/bin/"
  cp -R "$UTILIFEX_REPO_ROOT/lib" "$CLONE/"
  cp "$UTILIFEX_REPO_ROOT/scripts/git/worktree-helper.sh" "$CLONE/scripts/git/"
  local text
  text="$(<"$UTILIFEX_REPO_ROOT/scripts/git/nuke-merged-branches.sh")"
  printf '%s\n' "${text/$'\n# Status: released\n'/$'\n# Status: held\n# Held-Reason: under review: deletes branches\n'}" \
    >"$CLONE/scripts/git/nuke-merged-branches.sh"
  chmod +x "$CLONE/scripts/git/"*.sh
  grep -q '^# Held-Reason: under review: deletes branches$' "$CLONE/scripts/git/nuke-merged-branches.sh"
}

@test "install installs released scripts only, and names each held one it skipped and why" {
  held_clone
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/utilifex-git-worktree-helper" ]
  [ ! -e "$PREFIX/utilifex-git-nuke-merged-branches" ]
  [[ "$output" == *"utilifex-git-nuke-merged-branches: under review: deletes branches"* ]]
  [[ "$output" == *"--include-held"* ]]
}

@test "install --include-held installs the held scripts too" {
  held_clone
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --include-held
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/utilifex-git-worktree-helper" ]
  [ -x "$PREFIX/utilifex-git-nuke-merged-branches" ]
}

@test "install --list and --dry-run show each script's status and install nothing" {
  held_clone
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --list
  [ "$status" -eq 0 ]
  [[ "$output" == *"utilifex-git-worktree-helper -> "*"worktree-helper.sh (released)"* ]]
  [[ "$output" == *"nuke-merged-branches.sh (held: under review: deletes branches; not installed without --include-held)"* ]]
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"worktree-helper.sh (released)"* ]]
  [[ "$output" == *"utilifex-git-nuke-merged-branches: under review: deletes branches"* ]]
  [ -z "$(ls -A "$PREFIX")" ]
}

# mark_status FILE STATUS_LINES: rewrite FILE's `# Status: released` line to STATUS_LINES.
mark_status() {
  local text
  text="$(<"$1")"
  printf '%s\n' "${text/$'\n# Status: released\n'/$'\n'"$2"$'\n'}" >"$1"
  chmod +x "$1"
}

# A launcher written while a script was released is this clone's own (its marker line says so);
# once the script is held, a re-run that does not install it removes it, so the held script is
# not left installed. Anyone else's file at that path is never touched.

@test "install removes its own launcher of a script held since it was installed" {
  held_clone
  cp "$UTILIFEX_REPO_ROOT/scripts/git/nuke-merged-branches.sh" "$CLONE/scripts/git/"
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/utilifex-git-nuke-merged-branches" ]
  mark_status "$CLONE/scripts/git/nuke-merged-branches.sh" \
    $'# Status: held\n# Held-Reason: under review: deletes branches'
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git
  [ "$status" -eq 0 ]
  [ ! -e "$PREFIX/utilifex-git-nuke-merged-branches" ]
  [[ "$output" == *"removed its launcher $PREFIX/utilifex-git-nuke-merged-branches"* ]]
  [ -x "$PREFIX/utilifex-git-worktree-helper" ]
}

@test "install --include-held keeps the launcher of a held script" {
  held_clone
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --include-held
  [ "$status" -eq 0 ]
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --include-held
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/utilifex-git-nuke-merged-branches" ]
}

@test "install leaves another's file at a held script's launcher path, and --dry-run removes nothing" {
  held_clone
  printf '#!/bin/sh\n# not ours\n' >"$PREFIX/utilifex-git-nuke-merged-branches"
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git
  [ "$status" -eq 0 ]
  [ "$(<"$PREFIX/utilifex-git-nuke-merged-branches")" = $'#!/bin/sh\n# not ours' ]
  rm "$PREFIX/utilifex-git-nuke-merged-branches"
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --include-held
  [ "$status" -eq 0 ]
  run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git --dry-run
  [ "$status" -eq 0 ]
  [ -x "$PREFIX/utilifex-git-nuke-merged-branches" ]
}

# A status that is neither `released` nor `held`, or none, is an error naming the file
# (docs/style.md, "Required header"), never read as either state: not installed, not called
# held, and the run exits 2 after installing the rest.

@test "install exits 2 naming a script whose Status is misspelt or missing, and installs the rest" {
  held_clone
  cp "$UTILIFEX_REPO_ROOT/scripts/git/nuke-merged-branches.sh" "$CLONE/scripts/git/"
  local status_line
  for status_line in '# Status: relesed' '# Stat: released'; do
    mark_status "$CLONE/scripts/git/nuke-merged-branches.sh" "$status_line"
    run "$CLONE/bin/install.sh" --prefix "$PREFIX" --only=git
    [ "$status" -eq 2 ]
    [[ "$output" == *"$CLONE/scripts/git/nuke-merged-branches.sh"* ]]
    [[ "$output" == *"Status"* ]]
    [[ "$output" != *"utilifex-git-nuke-merged-branches: "* ]]
    [ ! -e "$PREFIX/utilifex-git-nuke-merged-branches" ]
    [ -x "$PREFIX/utilifex-git-worktree-helper" ]
    cp "$UTILIFEX_REPO_ROOT/scripts/git/nuke-merged-branches.sh" "$CLONE/scripts/git/"
  done
}
