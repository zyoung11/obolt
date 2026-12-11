#!/usr/bin/env bash
# L5 crash-recovery harness: kill the writer at a random moment, reopen,
# verify the watermark and integrity with obolt, then let Go open the file.
set -u
cd "$(dirname "$0")"

WORK=crashwork
ROUNDS=${CRASH_ROUNDS:-20}
mkdir -p "$WORK"
rm -f "$WORK"/*
echo '{"ops":[]}' > "$WORK/empty.json"

echo "[i] building the writers"
odin build writer.odin -file -o:speed -out:writer || exit 1
odin build verify.odin -file -o:speed -out:verify || exit 1

PASS=0
FAIL=0
for r in $(seq 1 "$ROUNDS"); do
	rm -f "$WORK/db"
	./writer "$WORK/db" 1000000 &
	wpid=$!
	sleep "0.0$((RANDOM % 90 + 10))"
	kill -9 "$wpid" 2>/dev/null
	wait "$wpid" 2>/dev/null
	if ./verify "$WORK/db" > "$WORK/verify_$r.log" 2>&1; then
		echo "PASS round $r obolt-verify"
		PASS=$((PASS + 1))
	else
		echo "FAIL round $r obolt-verify"
		FAIL=$((FAIL + 1))
		tail -n 5 "$WORK/verify_$r.log"
	fi
	if ../godriver/godriver run "$WORK/db" "$WORK/empty.json" > "$WORK/go_$r.log" 2>&1; then
		echo "PASS round $r go-open"
		PASS=$((PASS + 1))
	else
		echo "FAIL round $r go-open"
		FAIL=$((FAIL + 1))
		tail -n 3 "$WORK/go_$r.log"
	fi
done

echo ""
echo "total: $((PASS + FAIL)), pass: $PASS, fail: $FAIL"
[ "$FAIL" = 0 ]