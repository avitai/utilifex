#!/usr/bin/env bats
# Unit tests for lib/bash/headers.sh: the shell's reader of a script's header, which reads it as
# src/utilifex/headers.py does (tests/lib/test_headers.py): the first value of a field in the
# first 60 lines, from a `#` comment or a docstring line.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib headers.sh
}

teardown() { utilifex_test_teardown; }

@test "header_field reads a field of a shell header, the first value standing" {
  printf '%s\n' '#!/usr/bin/env bash' '# Purpose: tidy up  ' '# Status: held' \
    '# Held-Reason: new: not yet reviewed' '# Status: released' >"$TEST_TMPDIR/x.sh"
  local value
  header_field value "$TEST_TMPDIR/x.sh" Status
  assert_equal "$value" "held"
  header_field value "$TEST_TMPDIR/x.sh" Held-Reason
  assert_equal "$value" "new: not yet reviewed"
  header_field value "$TEST_TMPDIR/x.sh" Purpose
  assert_equal "$value" "tidy up"
}

@test "header_field reads a field of a Python docstring, a raw one included" {
  printf '%s\n' '#!/usr/bin/env python3' 'r"""Purpose: flatten.' '' 'OS: both' 'Status: released' \
    '"""' >"$TEST_TMPDIR/x.py"
  local value
  header_field value "$TEST_TMPDIR/x.py" Status
  assert_equal "$value" "released"
  header_field value "$TEST_TMPDIR/x.py" Purpose
  assert_equal "$value" "flatten."
}

@test "header_field returns 1 with an empty value for a missing field or file" {
  printf '%s\n' '#!/usr/bin/env bash' '# Purpose: x' >"$TEST_TMPDIR/x.sh"
  local value=stale
  run header_field value "$TEST_TMPDIR/x.sh" Status
  [ "$status" -eq 1 ]
  header_field value "$TEST_TMPDIR/x.sh" Status || :
  assert_equal "$value" ""
  run header_field value "$TEST_TMPDIR/absent.sh" Status
  [ "$status" -eq 1 ]
}

@test "header_field reads only the first 60 lines, as headers.py does" {
  {
    printf '#!/usr/bin/env bash\n'
    for _ in $(seq 1 59); do printf 'echo\n'; done
    printf '# Status: held\n'
  } >"$TEST_TMPDIR/x.sh"
  local value
  run header_field value "$TEST_TMPDIR/x.sh" Status
  [ "$status" -eq 1 ]
}
