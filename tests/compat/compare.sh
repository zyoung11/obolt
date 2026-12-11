#!/usr/bin/env bash
# L4 compatibility harness: cross read/write between Go and obolt,
# plus byte-level comparison after stripping trailing zero padding.
set -u
cd "$(dirname "$0")"

GODRIVER=godriver/godriver
OFILL=odinfill/odinfill
WORK=l4work
PASS=0
FAIL=0

mkdir -p "$WORK"
rm -f "$WORK"/*.db "$WORK"/*.json

echo "[i] building the drivers"
odin build odinfill -o:speed -out:"$OFILL" || exit 1
(cd godriver && go build -o godriver .) || exit 1

strip_zeros() {
	python3 -c '
import sys
data = open(sys.argv[1], "rb").read()
open(sys.argv[2], "wb").write(data.rstrip(b"\0"))
' "$1" "$2"
}

norm_state() {
	jq -S 'walk(if type == "null" then [] else . end)' "$1"
}

norm_buckets() {
	jq -S 'walk(if type == "null" then [] else . end) | {buckets}' "$1"
}

check() {
	local name=$1
	if [ "$2" = 0 ]; then
		echo "PASS $name"
		PASS=$((PASS + 1))
	else
		echo "FAIL $name"
		FAIL=$((FAIL + 1))
	fi
}

state_compare() {
	local name=$1 db_a=$2 db_b=$3
	"$GODRIVER" dump "$db_a" "$WORK/state_a.json" || return 1
	"$GODRIVER" dump "$db_b" "$WORK/state_b.json" || return 1
	diff <(norm_state "$WORK/state_a.json") <(norm_state "$WORK/state_b.json") > "$WORK/diff.txt"
}

byte_compare() {
	local name=$1 db_a=$2 db_b=$3
	strip_zeros "$db_a" "$WORK/a.strip"
	strip_zeros "$db_b" "$WORK/b.strip"
	local ma mb
	ma=$(md5sum "$WORK/a.strip" | cut -d" " -f1)
	mb=$(md5sum "$WORK/b.strip" | cut -d" " -f1)
	[ "$ma" = "$mb" ]
}

echo "== direction 1: Go writes, obolt reads =="
"$GODRIVER" run "$WORK/d1_go.db" ops_full.json
"$OFILL" dump "$WORK/d1_go.db" "$WORK/d1_ob.json"
"$GODRIVER" dump "$WORK/d1_go.db" "$WORK/d1_gg.json"
diff <(norm_state "$WORK/d1_ob.json") <(norm_state "$WORK/d1_gg.json") > "$WORK/d1.diff"
check direction_1 $?

echo "== direction 2: obolt writes, Go reads =="
"$OFILL" run "$WORK/d2_od.db" ops_full.json
"$OFILL" dump "$WORK/d2_od.db" "$WORK/d2_od.json"
"$GODRIVER" dump "$WORK/d2_od.db" "$WORK/d2_gg.json"
diff <(norm_state "$WORK/d2_od.json") <(norm_state "$WORK/d2_gg.json") > "$WORK/d2.diff"
check direction_2 $?

echo "== direction 3: Go writes, obolt writes, Go verifies =="
"$GODRIVER" run "$WORK/d3.db" ops_a.json
"$OFILL" run "$WORK/d3.db" ops_b.json
"$GODRIVER" run "$WORK/d3_oracle.db" ops_full.json
state_compare direction_3 "$WORK/d3.db" "$WORK/d3_oracle.db"
check direction_3 $?
byte_compare direction_3_bytes "$WORK/d3.db" "$WORK/d3_oracle.db"
check direction_3_bytes $?

echo "== direction 4: obolt writes, Go writes, obolt verifies =="
"$OFILL" run "$WORK/d4.db" ops_a.json
"$GODRIVER" run "$WORK/d4.db" ops_b.json
"$OFILL" run "$WORK/d4_oracle.db" ops_full.json
"$OFILL" dump "$WORK/d4.db" "$WORK/d4_od.json"
"$OFILL" dump "$WORK/d4_oracle.db" "$WORK/d4o_od.json"
diff <(norm_state "$WORK/d4_od.json") <(norm_state "$WORK/d4o_od.json") > "$WORK/d4.diff"
check direction_4 $?
byte_compare direction_4_bytes "$WORK/d4.db" "$WORK/d4_oracle.db"
check direction_4_bytes $?

echo "== byte-level comparison: identical op sequence =="
"$GODRIVER" run "$WORK/bg.db" ops_full.json
"$OFILL" run "$WORK/bo.db" ops_full.json
byte_compare bytes "$WORK/bg.db" "$WORK/bo.db"
check byte_compare $?

echo "== page size and freelist interop =="
# The hashmap freelist picks spans in map iteration order, so bbolt itself is
# not reproducible there. Those cases compare bucket data only. Array cases
# compare the full state and the file bytes.
for cfg in "512 array" "8192 array" "4096 hashmap" "8192 hashmap"; do
	set -- $cfg
	ps=$1
	ft=$2
	name="page_${ps}_flist_${ft}"
	rm -f "$WORK/${name}_go.db" "$WORK/${name}_od.db" "$WORK/${name}_go2.db"
	"$GODRIVER" run "$WORK/${name}_go.db" ops_full.json "$ps" "$ft" || exit 1
	"$OFILL" run "$WORK/${name}_od.db" ops_full.json "$ps" "$ft" || exit 1
	"$GODRIVER" dump "$WORK/${name}_go.db" "$WORK/${name}_gg.json" || exit 1
	"$OFILL" dump "$WORK/${name}_od.db" "$WORK/${name}_ob.json" || exit 1
	if [ "$ft" = hashmap ]; then
		diff <(norm_buckets "$WORK/${name}_gg.json") <(norm_buckets "$WORK/${name}_ob.json") > "$WORK/${name}_diff.txt"
		check "${name}_data" $?
	else
		diff <(norm_state "$WORK/${name}_gg.json") <(norm_state "$WORK/${name}_ob.json") > "$WORK/${name}_diff.txt"
		check "${name}_state" $?
		"$GODRIVER" run "$WORK/${name}_go2.db" ops_full.json "$ps" "$ft" || exit 1
		byte_compare "${name}_go_repeatable" "$WORK/${name}_go.db" "$WORK/${name}_go2.db"
		check "${name}_go_repeatable" $?
		byte_compare "${name}_bytes" "$WORK/${name}_go.db" "$WORK/${name}_od.db"
		check "${name}_bytes" $?
	fi
done

echo "== cross write with a foreign page size and freelist =="
for cfg in "512 array" "8192 hashmap"; do
	set -- $cfg
	ps=$1
	ft=$2
	name="cross_${ps}_${ft}"
	rm -f "$WORK/${name}.db" "$WORK/${name}_oracle.db"
	"$GODRIVER" run "$WORK/${name}.db" ops_a.json "$ps" "$ft" || exit 1
	"$OFILL" run "$WORK/${name}.db" ops_b.json "$ps" "$ft" || exit 1
	"$GODRIVER" run "$WORK/${name}_oracle.db" ops_full.json "$ps" "$ft" || exit 1
	if [ "$ft" = hashmap ]; then
		"$GODRIVER" dump "$WORK/${name}.db" "$WORK/${name}_a.json" || exit 1
		"$GODRIVER" dump "$WORK/${name}_oracle.db" "$WORK/${name}_o.json" || exit 1
		diff <(norm_buckets "$WORK/${name}_a.json") <(norm_buckets "$WORK/${name}_o.json") > "$WORK/${name}_diff.txt"
		check "${name}_data" $?
	else
		state_compare "$name" "$WORK/${name}.db" "$WORK/${name}_oracle.db"
		check "$name" $?
		byte_compare "${name}_bytes" "$WORK/${name}.db" "$WORK/${name}_oracle.db"
		check "${name}_bytes" $?
	fi
done

echo ""
echo "total: $((PASS + FAIL)), pass: $PASS, fail: $FAIL"
[ "$FAIL" = 0 ]