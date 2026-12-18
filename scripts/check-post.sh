#!/usr/bin/env bash
# Report lines in Markdown files that begin with a number and a period inside
# running text. A wrapped line that happens to begin with "20. " is read as the
# start of a numbered list: the page shows "1." and the number is gone. A real
# list item is numbered 1, or one more than the item before it at the same
# indentation; anything else is reported as FILE:LINE: text. Fenced code is
# left alone. Exit 1 if anything was reported.
set -euo pipefail

if [ $# -eq 0 ]; then
  echo "usage: $0 FILE.md..." >&2
  exit 2
fi

awk '
  FNR == 1 { fence = 0; delete last }
  /^[[:space:]]*(```|~~~)/ { fence = !fence; next }
  fence { next }
  /^[[:space:]]*[0-9]+\. / {
    indent = match($0, /[^[:space:]]/) - 1
    n = $0; sub(/^[[:space:]]*/, "", n); sub(/\..*/, "", n); n += 0
    if (n != 1 && n != last[indent] + 1) { printf "%s:%d: %s\n", FILENAME, FNR, $0; bad = 1; next }
    last[indent] = n
  }
  END { exit bad ? 1 : 0 }
' "$@"
