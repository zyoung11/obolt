#!/usr/bin/env bash
# Performance comparison: bbolt bench CLI against the obench mirror.
# Same workloads, same parameters, same machine.
set -u
cd "$(dirname "$0")"

WORK=benchwork
COUNT=${COUNT:-100000}
BATCH=${BATCH:-0}
KEY=${KEY:-8}
VAL=${VAL:-32}
NOSYNC=${NOSYNC:-0}
IMS=${IMS:-0}

mkdir -p "$WORK"
rm -f "$WORK"/*.db

if [ ! -x "$WORK/bbolt-cli" ]; then
	GOBIN="$PWD/$WORK" go install "go.etcd.io/bbolt/cmd/bbolt@v1.5.0" || exit 1
	mv "$WORK/bbolt" "$WORK/bbolt-cli" || exit 1
fi
(cd obench && odin build . -o:speed) || exit 1

printf '%-12s %-14s %14s %14s %8s\n' "workload" "phase" "bbolt ops/s" "obolt ops/s" "ratio"
for wm in seq rnd; do
	for rm in seq rnd; do
		dbg="$WORK/g_${wm}_${rm}.db"
		dbo="$WORK/o_${wm}_${rm}.db"
		gout=$("$WORK/bbolt-cli" bench --path "$dbg" --write-mode "$wm" --read-mode "$rm" \
			--count "$COUNT" --batch-size "$BATCH" --key-size "$KEY" --value-size "$VAL" \
			--initial-mmap-size "$IMS" 2>/dev/null)
		oout=$(./obench/obench "$dbo" "$wm" "$rm" "$COUNT" "$BATCH" "$KEY" "$VAL" "$NOSYNC" "$IMS")
		gw=$(echo "$gout" | grep '# Write' | sed 's/.*(\([0-9.]*\) op\/sec)/\1/')
		gr=$(echo "$gout" | grep '# Read' | sed 's/.*(\([0-9.]*\) op\/sec)/\1/')
		ow=$(echo "$oout" | awk '/^WRITE/ {print $2 * 1000000000 / $3}')
		or=$(echo "$oout" | awk '/^READ/ {print $2 * 1000000000 / $3}')
		python3 - "$wm" "$rm" "$gw" "$gr" "$ow" "$or" <<'EOF'
import sys
wm, rm, gw, gr, ow, or_ = sys.argv[1:7]
gw, gr = float(gw), float(gr)
ow, or_ = float(ow), float(or_)
print(f"{wm}/{rm:<8} {'write':<14} {gw:>14.0f} {ow:>14.0f} {ow/gw:>8.2f}")
print(f"{wm}/{rm:<8} {'read':<14} {gr:>14.0f} {or_:>14.0f} {or_/gr:>8.2f}")
EOF
	done
done