#!/usr/bin/env bash
# cache-push.sh PATH...: push store paths to the homelab Attic cache.
#
# The cache is a home server behind a VPN port, and it is sometimes down
# for a while (restarts, moves): retry for about an hour before failing,
# rather than throw away the hours of build behind the paths. Attic skips
# what an earlier attempt already uploaded. Needs $ATTIC_TOKEN.
#
# One path at a time (--jobs 1): the attic client holds a path in memory
# while it uploads it (1.08 GB peak for a 1 GiB path, measured). Pushing a
# 7.4 GB base and a 6.6 GB ISO at once took a 16 GB runner down
# ("The runner has received a shutdown signal"), twice on 2026-12-16.
set -euo pipefail

if [ $# -eq 0 ]; then
  echo "cache-push: nothing to push"
  exit 0
fi
if [ -z "${ATTIC_TOKEN:-}" ]; then
  echo "cache-push: no ATTIC_TOKEN, not pushing" >&2
  exit 0
fi

conf=$(mktemp -d)
trap 'rm -rf "$conf"' EXIT
mkdir -p "$conf/attic"
(
  umask 077
  printf 'default-server = "neels"\n\n[servers.neels]\nendpoint = "https://cache.neels.dev:60719"\ntoken = "%s"\n' \
    "$ATTIC_TOKEN" > "$conf/attic/config.toml"
)

printf 'pushing %s\n' "$@"
waits=(60 120 240 480 900 900 900) # ~1 h in all
for attempt in $(seq 0 ${#waits[@]}); do
  if XDG_CONFIG_HOME=$conf nix shell --inputs-from . nixpkgs#attic-client -c attic push --jobs 1 cache "$@"; then
    exit 0
  fi
  if [ "$attempt" -eq ${#waits[@]} ]; then
    echo "cache-push: giving up after $((attempt + 1)) attempts" >&2
    exit 1
  fi
  echo "push failed (attempt $((attempt + 1))), retrying in ${waits[$attempt]} s"
  sleep "${waits[$attempt]}"
done
