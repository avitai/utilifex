#!/usr/bin/env bash
#
# Regenerate each NAME.json here from NAME.nft: nft itself loads the ruleset in a new
# network namespace owned by a new user namespace (unshare -rn, no root needed where the
# kernel allows unprivileged user namespaces) and prints it with `nft -j list ruleset`, the
# form firewall-auditor.sh reads. The JSON files are committed, so the tests never need nft.
# Run it by hand after changing a .nft file; the tests do not call it.
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
for source in *.nft; do
  # shellcheck disable=SC2016 # $1 is the inner sh's first argument, expanded there
  unshare -rn sh -c 'nft -f "$1" && nft -j list ruleset' sh "$source" >"${source%.nft}.json"
done
