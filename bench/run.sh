#!/bin/sh
# Head-to-head build benchmark: Cairn vs Hugo on identical content.
#
#   bench/run.sh [pages=5000] [runs=5]
#
# Needs python3 and GNU time. Hugo is picked up from $HUGO or PATH; without it
# only Cairn is measured. Builds Cairn with -Doptimize=ReleaseFast first.
set -eu

PAGES="${1:-5000}"
RUNS="${2:-5}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CAIRN="$ROOT/zig-out/bin/cairn"
HUGO_BIN="${HUGO:-$(command -v hugo || true)}"
SITE="$(mktemp -d "${TMPDIR:-/tmp}/cairn-bench.XXXXXX")"
trap 'rm -rf "$SITE"' EXIT

(cd "$ROOT" && zig build -Doptimize=ReleaseFast)
python3 "$ROOT/bench/gen.py" "$SITE" "$PAGES" >/dev/null

# best_of <label> <clean-dir-or-empty> <command...>: best wall time and its peak RSS
best_of() {
  label="$1"; clean="$2"; shift 2
  best_s=""; best_kb=""
  i=0
  while [ "$i" -lt "$RUNS" ]; do
    [ -n "$clean" ] && rm -rf "$SITE/$clean"
    out="$( { /usr/bin/time -f '%e %M' "$@" >/dev/null 2>"$SITE/.err"; } 2>&1 || true)"
    line="$(tail -n 1 "$SITE/.err")"
    s="${line% *}"; kb="${line#* }"
    if [ -z "$best_s" ] || [ "$(printf '%s\n%s\n' "$s" "$best_s" | sort -g | head -n 1)" = "$s" ]; then
      best_s="$s"; best_kb="$kb"
    fi
    i=$((i + 1))
  done
  printf '%-28s %8ss %8s MB\n' "$label" "$best_s" "$((best_kb / 1024))"
}

echo
echo "$PAGES posts, best of $RUNS runs"
echo "------------------------------------------------------"
best_of "cairn (cold)" public "$CAIRN" build "$SITE" -q
best_of "cairn (no changes)" "" "$CAIRN" build "$SITE" -q
best_of "cairn --minify (cold)" public "$CAIRN" build "$SITE" -q --minify
if [ -n "$HUGO_BIN" ]; then
  best_of "hugo (cold)" public-hugo "$HUGO_BIN" --source "$SITE" --destination "$SITE/public-hugo" --quiet
  best_of "hugo --minify (cold)" public-hugo "$HUGO_BIN" --source "$SITE" --destination "$SITE/public-hugo" --quiet --minify
  echo
  echo "pages written: cairn $(find "$SITE/public" -name '*.html' | wc -l), hugo $(find "$SITE/public-hugo" -name '*.html' | wc -l)"
  echo "binary size:   cairn $(($(wc -c < "$CAIRN") / 1024)) KB, hugo $(($(wc -c < "$HUGO_BIN") / 1024)) KB"
  "$HUGO_BIN" version | cut -d' ' -f1-2
else
  echo "(hugo not found: set HUGO=/path/to/hugo to compare)"
fi
