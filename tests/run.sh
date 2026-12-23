#!/bin/sh
# Runs each test in its own process, four at a time, the longest first.
cd "$(dirname "$0")/.." || exit 1
out=$(mktemp -d) || exit 1
awk '/^class /{c=$2; sub(/\(.*/,"",c)} /^    def test_/{n=$2; sub(/\(.*/,"",n); print "tests.test_macq." c "." n}' \
  tests/test_macq.py |
  awk '/twenty/{first = $0; next} {rest = rest $0 "\n"} END{printf "%s\n%s", first, rest}' > "$out/list"
xargs -n 1 -P 4 sh -c 'python3 -m unittest "$1" > "$0/$1" 2>&1 || cp "$0/$1" "$0/$1.failed"' "$out" < "$out/list"
total=$(wc -l < "$out/list" | tr -d ' ')
failed=$(find "$out" -name '*.failed' | wc -l | tr -d ' ')
[ "$failed" = 0 ] || cat "$out"/*.failed
echo "$total tests, $failed failed; slowest:"
grep -H '^Ran 1 test in' "$out"/tests.* | sed 's/.*\///; s/:Ran 1 test in//' | sort -k2 -rn | head -4
rm -r "$out"
[ "$failed" = 0 ]
