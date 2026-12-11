#!/usr/bin/env bash
# L5 differential fuzz harness: replay one command file into both
# databases, record per-step state, compare states and final bytes.
set -u
cd "$(dirname "$0")"

GODRIVER=../godriver/godriver
OFILL=../odinfill/odinfill
WORK=fuzzwork
N=${FUZZ_OPS:-300}
mkdir -p "$WORK"
rm -f "$WORK"/*

echo "[i] building the drivers"
odin build ../odinfill -o:speed -out:"$OFILL" || exit 1
(cd ../godriver && go build -o godriver .) || exit 1

strip_zeros() {
	python3 -c '
import sys
data = open(sys.argv[1], "rb").read()
open(sys.argv[2], "wb").write(data.rstrip(b"\0"))
' "$1" "$2"
}

PASS=0
FAIL=0
if [ "$#" -ge 1 ]; then
	seeds="$*"
else
	seeds="1 2 3 4 5"
fi

for seed in $seeds; do
	rm -f "$WORK/g.db" "$WORK/o.db" "$WORK/g.states" "$WORK/o.states" "$WORK/g.strip" "$WORK/o.strip"
	python3 gen.py "$seed" "$WORK/cmds.jsonl" "$N"
	"$GODRIVER" fuzzrun "$WORK/g.db" "$WORK/cmds.jsonl" "$WORK/g.states" || exit 1
	"$OFILL" fuzzrun "$WORK/o.db" "$WORK/cmds.jsonl" "$WORK/o.states" || exit 1
	if diff <(jq -c -S 'walk(if type == "null" then [] else . end)' "$WORK/g.states") <(jq -c -S 'walk(if type == "null" then [] else . end)' "$WORK/o.states") > "$WORK/states_diff_$seed.txt"; then
		echo "PASS seed $seed states"
		PASS=$((PASS + 1))
	else
		echo "FAIL seed $seed states"
		FAIL=$((FAIL + 1))
	fi
	strip_zeros "$WORK/g.db" "$WORK/g.strip"
	strip_zeros "$WORK/o.db" "$WORK/o.strip"
	ma=$(md5sum "$WORK/g.strip" | cut -d" " -f1)
	mb=$(md5sum "$WORK/o.strip" | cut -d" " -f1)
	if [ "$ma" = "$mb" ]; then
		echo "PASS seed $seed bytes"
		PASS=$((PASS + 1))
	else
		echo "FAIL seed $seed bytes"
		FAIL=$((FAIL + 1))
	fi
done

echo ""
echo "total: $((PASS + FAIL)), pass: $PASS, fail: $FAIL"
[ "$FAIL" = 0 ]