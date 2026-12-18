#!/usr/bin/env bash
# Replace the body of a post in _posts/ with a Markdown file written elsewhere.
#
# The post keeps its own front matter (title, date, tags). From the source, the
# leading "# Title" line and a date line such as "*December 2026*" right under
# it are dropped, because the post layout prints the title and the date itself.
# Everything else is copied unchanged, so the source stays the place to edit.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 SOURCE.md _posts/YYYY-MM-DD-slug.md" >&2
  exit 2
fi
src=$1
post=$2

if [ ! -f "$src" ]; then
  echo "error: source not found: $src" >&2
  exit 1
fi
if [ ! -f "$post" ]; then
  echo "error: $post does not exist. Create it with its front matter (title, date, tags) first." >&2
  exit 1
fi

# A post whose front matter says "edited_here: true" is written in this repo
# now; an import would replace its body with the old source.
if awk 'NR == 1 { next } /^---[[:space:]]*$/ { exit } { print }' "$post" | grep -q -E '^edited_here:[[:space:]]*true[[:space:]]*$'; then
  echo "error: $post has edited_here: true in its front matter: it is edited in this repo, not imported. Edit it here." >&2
  exit 1
fi

# Jekyll runs Liquid over every post, so a literal {{ or {% breaks the build
# or silently disappears from the page.
if grep -n -E '\{\{|\{%' "$src" >&2; then
  echo "error: the source lines above contain Liquid markers; wrap them in {% raw %} ... {% endraw %}" >&2
  exit 1
fi

# Lines that Markdown would turn into a numbered list (see check-post.sh).
if ! "$(dirname "$0")/check-post.sh" "$src" >&2; then
  if [ "${FORCE:-}" = 1 ]; then
    echo "warning: the source lines above begin with a number and a period inside running text and will show as a numbered list. Imported anyway because FORCE=1: a copy to look at, not to publish." >&2
  else
    echo "error: the source lines above begin with a number and a period inside running text; Markdown turns such a line into a numbered list and drops the number. Re-wrap the line so the number is not first. (FORCE=1 imports anyway, for a preview.)" >&2
    exit 1
  fi
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# Front matter: line 1 through the second "---".
awk 'NR == 1 { print; next } { print } /^---[[:space:]]*$/ { exit }' "$post" > "$tmp"
if [ "$(head -n 1 "$tmp")" != "---" ] || [ "$(grep -c -E '^---[[:space:]]*$' "$tmp")" -ne 2 ]; then
  echo "error: $post has no complete front matter (two --- lines at the top)" >&2
  exit 1
fi

{
  echo
  awk '
    BEGIN { months = "January|February|March|April|May|June|July|August|September|October|November|December" }
    !body && /^[[:space:]]*$/ { next }
    !body && !title && /^# / { title = 1; next }
    !body && title && !dateline && $0 ~ "^\\*(" months ") [0-9][0-9][0-9][0-9]\\*[[:space:]]*$" { dateline = 1; next }
    { body = 1; print }
  ' "$src"
} >> "$tmp"

cat "$tmp" > "$post"
echo "imported $(wc -l < "$src") source lines into $post"
echo "source sha256: $(sha256sum "$src" | cut -d' ' -f1)"
