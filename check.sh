#!/bin/bash
# What the Go extractor costs per file: a small, a medium and a large generated source, base and PR turn by turn on one machine.
TURNS=${TURNS:-6}
set -euo pipefail
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
step() { echo "== $(date '+%T') $*"; }
step "the machine, part ${PART:-1}"
nproc; grep -m1 'model name' /proc/cpuinfo; free -m | sed -n 1,2p; go version
NEW=$(git rev-parse 'HEAD^'); git fetch -q origin +refs/heads/main:refs/remotes/origin/main
BASE=$(git merge-base "$NEW" origin/main)
[ "$BASE" != "$NEW" ] || { echo "RESULT BAD $NEW is already on main"; exit 1; }
echo "commits under test: base = $BASE, pr = $NEW"; git log --no-merges --format='  %h %s' "$BASE..$NEW" | head -40
W=$(mktemp -d /tmp/gate.XXXXXX)
git worktree add -q --detach "$W/base" "$BASE"; git worktree add -q --detach "$W/pr" "$NEW"
cat > "$W/judge.py" <<'END_OF_JUDGE'
"""The rule, fixed before the run: the median of the PR turns at most 1.10 times the median of the base turns. Above it: FAIL if every PR turn is above
every base turn, otherwise NOT DECIDED. A wait whose two medians are below 50 ms fails only if it is also at least 10 ms slower; above 1.10 but less is REPORTED."""
import statistics, sys

VERDICTS = []


def judge(name, base, pr, unit, wait=False, room=0.0):
    a, b = statistics.median(base), statistics.median(pr)
    f = b / a if a else (1.0 if not b else float('inf'))
    over = f > 1.10 and b - a > room
    if wait and a < .05 and b < .05 and over and round(b - a, 4) < .010:
        word = 'REPORTED'
    elif not over:
        word = 'PASS'
    else:
        word = 'FAIL' if min(pr) > max(base) else 'NOT DECIDED'
    VERDICTS.append(word)
    print(f'RESULT {name}: {word}, base {a:.6g} -> pr {b:.6g} {unit}, factor {f:.3f}, at most 1.10; turn by turn base {base}, pr {pr}', flush=True)


def wrong(name, text):
    VERDICTS.append('FAIL')
    print(f'RESULT {name}: FAIL, {text}', flush=True)


def end(extra_ok=True):
    word = 'FAIL' if 'FAIL' in VERDICTS else 'NOT DECIDED' if 'NOT DECIDED' in VERDICTS or not VERDICTS else 'PASS'
    print(f'RESULT overall: {word}, {len(VERDICTS)} lines, {VERDICTS.count("PASS")} pass, {VERDICTS.count("REPORTED")} reported', flush=True)
    sys.exit(0 if word == 'PASS' else 1)
END_OF_JUDGE
for v in base pr; do
  cat > "$W/$v/internal/parser/languages/zz_gate_large_bench_test.go" <<'END_OF_GO'
package languages

import (
	"fmt"
	"strings"
	"testing"
)

// 1200 functions that call package functions, parameters and local variables, about 25,000 lines.
func gateLargeGoSource() []byte {
	var b strings.Builder
	b.WriteString("package gen\n\nimport (\n\t\"context\"\n\t\"fmt\"\n\t\"strings\"\n)\n\n")
	for i := 0; i < 1200; i++ {
		fmt.Fprintf(&b, "type T%d struct{ name string }\n\nfunc (t *T%d) Run(ctx context.Context, run func(string) error) error {\n", i, i)
		fmt.Fprintf(&b, "\thelper%d := func(s string) string { return strings.ToUpper(s) }\n\tvalue := helper%d(t.name)\n", i, i)
		fmt.Fprintf(&b, "\tif err := run(value); err != nil {\n\t\treturn fmt.Errorf(\"run: %%w\", err)\n\t}\n")
		fmt.Fprintf(&b, "\tfor _, part := range strings.Split(value, \",\") {\n\t\tvalue = next%d(helper%d(part))\n\t}\n", i, i)
		fmt.Fprintf(&b, "\tcheck := next%d\n\t_ = check(value)\n\treturn ctx.Err()\n}\n\nfunc next%d(s string) string { return s }\n\n", i, i)
	}
	return []byte(b.String())
}

func BenchmarkGoExtractor_Large(b *testing.B) {
	src := gateLargeGoSource()
	e := NewGoExtractor()
	for b.Loop() {
		if _, err := e.Extract("gen.go", src); err != nil {
			b.Fatal(err)
		}
	}
}
END_OF_GO
  step "build the test program of $v"
  (cd "$W/$v/internal/parser/languages" && go test -trimpath -c -o "$W/$v.test" .)
done
step "the turns, $TURNS of each"
for i in $(seq 1 "$TURNS"); do
  if [ $((i % 2)) = 1 ]; then order="base pr"; else order="pr base"; fi
  for v in $order; do
    step "turn $i $v"
    (cd "$W/$v/internal/parser/languages" && "$W/$v.test" -test.run '^$' -test.bench 'BenchmarkGoExtractor_(Small|Medium|Large)$' -test.benchtime 3s -test.benchmem) | tee -a "$W/$v.txt"
  done
done
step "the rule"
export W
python3 - <<'END_OF_PY'
import os, re
exec(open(os.environ['W'] + '/judge.py').read())
rows = {}
for v in ('base', 'pr'):
    for line in open(f"{os.environ['W']}/{v}.txt"):
        m = re.match(r'BenchmarkGoExtractor_(\w+?)(?:-\d+)?\s+\d+\s+([\d.]+) ns/op(?:.*?)\s+(\d+) B/op\s+(\d+) allocs/op', line)
        if m:
            for unit, x in zip(('ns/op', 'B/op', 'allocs/op'), m.groups()[1:]):
                rows.setdefault((m[1], unit), {}).setdefault(v, []).append(float(x))
for (size, unit), r in sorted(rows.items()):
    judge(f'{size}, {unit}', r['base'], r['pr'], unit)
if len(rows) != 9:
    wrong('the benchmarks', f'only {len(rows)} of 9 lines have numbers')
end()
END_OF_PY
