#!/usr/bin/env bash
# Runs a command that rewrites files, then gives every file whose content did
# not change its old timestamp back, so ninja does not recompile C++ for it.
#
# Usage: keep_mtimes.sh <scratch dir> <file or dir>... -- <command>...
#
# Used by linux/CMakeLists.txt and linux/flutter/CMakeLists.txt: Flutter copies
# the engine headers again for every new app version, and the fvp plugin
# rewrites its version header on every configure. Links are not followed.
set -uo pipefail

scratch="${1:?usage: keep_mtimes.sh <scratch dir> <path>... -- <command>...}"; shift
paths=()
while (($#)) && [[ "$1" != -- ]]; do paths+=("$1"); shift; done
shift

# Saving is best effort: without a saved copy the build is only slower.
saved="$(mktemp -d "$scratch.XXXXXX" 2>/dev/null)" || saved=""
if [[ -n "$saved" ]]; then
  trap 'rm -rf "$saved"' EXIT
  for i in "${!paths[@]}"; do
    [[ -e "${paths[i]}" ]] && cp -a --reflink=auto "${paths[i]}" "$saved/$i" 2>/dev/null
  done
fi

"$@"
rc=$?

if [[ -n "$saved" && $rc == 0 ]]; then
  for i in "${!paths[@]}"; do
    [[ -e "$saved/$i" ]] || continue
    while IFS= read -r -d '' old; do
      new="${paths[i]}${old#"$saved/$i"}"
      cmp -s "$old" "$new" && touch -r "$old" "$new"
    done < <(find "$saved/$i" -type f -print0)
  done
fi
exit $rc
