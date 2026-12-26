#!/bin/sh
# Runs each test in its own process, four at a time, the longest first.
# Stops at the first failure: tests already running finish, no more are started.
cd "$(dirname "$0")/.." || exit 1
out=$(mktemp -d) || exit 1
if [ -z "$MACQ_UNDER_TEST" ]; then  # build once for every test
  sh cli/build.sh "$out/macq" || exit 1
  export MACQ_UNDER_TEST="$out/macq"
fi
awk '/^class /{c=$2; sub(/\(.*/,"",c)} /^    def test_/{n=$2; sub(/\(.*/,"",n); print "tests.test_macq." c "." n}' \
  tests/test_macq.py |
  awk '/twenty/{first = $0; next} {rest = rest $0 "\n"} END{printf "%s\n%s", first, rest}' > "$out/list"
xargs -n 1 -P 4 sh -c '[ -e "$0/stop" ] && exit 0
  python3 -m unittest "$1" > "$0/$1" 2>&1 || { cp "$0/$1" "$0/$1.failed"; : > "$0/stop"; }' "$out" < "$out/list"
total=$(wc -l < "$out/list" | tr -d ' ')
ran=$(find "$out" -name 'tests.*' ! -name '*.failed' | wc -l | tr -d ' ')
failed=$(find "$out" -name '*.failed' | wc -l | tr -d ' ')
[ "$failed" = 0 ] || cat "$out"/*.failed
echo "$ran of $total tests ran, $failed failed; slowest:"
grep -H '^Ran 1 test in' "$out"/tests.* | sed 's/.*\///; s/:Ran 1 test in//' | sort -k2 -rn | head -4
rm -r "$out"
[ "$failed" = 0 ]
