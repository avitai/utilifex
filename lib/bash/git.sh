# shellcheck shell=bash
#
# git.sh: the repository checks the git scripts make before they change anything.
#
# Idempotent. Needs log.sh (fail, which needs json.sh). Each check that fails ends the run
# with fail, exit 2, and a message naming what is missing.
#
# API:
#   git_require_work_tree      inside a work tree; not a bare repository, not inside .git
#   git_require_repository     inside any repository, a bare one or .git included
#   git_require_remote NAME    a remote named NAME is configured (git remote get-url -- NAME)
#   git_tree_is_clean          0 when `git status --porcelain=v2 --branch` prints its branch
#                              headers and nothing else, 1 when it prints a change or an
#                              untracked file; fail when git status fails or prints no
#                              "# branch.oid" header (git 2.11 or later)

[[ -n ${_UTILIFEX_GIT_LOADED:-} ]] && return 0
_UTILIFEX_GIT_LOADED=1

git_require_work_tree() {
  local inside rc=0
  # Outside a repository git prints its own "fatal:" line and exits 128; inside .git it
  # prints "false" and exits 0, so the answer is read as well as the status.
  inside="$(git rev-parse --is-inside-work-tree)" || rc=$?
  if ((rc != 0)) || [[ $inside != true ]]; then
    fail "not inside a git work tree"
  fi
}

git_require_repository() {
  local rc=0
  # Outside a repository git prints its own "fatal:" line and exits 128.
  git rev-parse --git-dir >/dev/null || rc=$?
  ((rc == 0)) || fail "not inside a git repository"
}

git_require_remote() {
  local rc=0
  git remote get-url -- "$1" >/dev/null || rc=$?
  # git-remote(1), EXIT STATUS: "can't find the remote in question, the exit status is 2".
  case "$rc" in
    0) ;;
    2) fail "no remote named '$1'" ;;
    *) fail "git remote get-url failed (exit $rc)" ;;
  esac
}

# git_tree_is_clean reads `git status --porcelain=v2 --branch`, whose header lines (git-status(1),
# "Porcelain Format Version 2": "If --branch is given, a series of header lines are printed",
# the first "# branch.oid <commit> | (initial)") are there for a clean tree too: a git that exits
# 0 printing nothing is not taken for a clean tree. Every line that is not a header names a
# change or an untracked file.
git_tree_is_clean() {
  local porcelain rc=0 line headed=0 changed=0
  porcelain="$(git status --porcelain=v2 --branch)" || rc=$?
  ((rc == 0)) || fail "git status failed (exit $rc)"
  while IFS= read -r line; do
    case "$line" in
      '# branch.oid '*) headed=1 ;;
      '# '*) ;;
      ?*) changed=1 ;;
    esac
  done <<<"$porcelain"
  ((headed == 1)) || fail "git status printed no branch header; cannot tell whether the tree is clean"
  ((changed == 0))
}
