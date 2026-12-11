import json
import random
import sys

seed = int(sys.argv[1])
out = sys.argv[2]
n = int(sys.argv[3]) if len(sys.argv) > 3 else 300
rng = random.Random(seed)

bucket_names = ["b0", "b1", "b2", "b3"]
existing = []
keys = {}
ops = []


def rand_key():
    return "key%08d" % rng.randrange(10000)


def rand_val():
    return bytes(rng.randrange(256) for _ in range(8)).hex()


def emit_put():
    b = rng.choice(existing)
    k = rand_key()
    v = rand_val()
    keys.setdefault(b, {})[k] = v
    ops.append({"op": "put", "bucket": b, "key": k, "val": v})


def emit_mk():
    cands = [b for b in bucket_names if b not in existing]
    b = rng.choice(cands)
    existing.append(b)
    ops.append({"op": "mk", "bucket": b, "key": "", "val": ""})


for i in range(n):
    if not existing:
        emit_mk()
        continue
    r = rng.random()
    if r < 0.45:
        emit_put()
    elif r < 0.65:
        cands = [b for b in existing if keys.get(b)]
        if cands:
            b = rng.choice(cands)
            k = rng.choice(list(keys[b]))
            ops.append({"op": "get", "bucket": b, "key": k, "val": keys[b][k]})
        else:
            emit_put()
    elif r < 0.80:
        cands = [b for b in existing if keys.get(b)]
        if cands:
            b = rng.choice(cands)
            k = rng.choice(list(keys[b]))
            del keys[b][k]
            ops.append({"op": "delete", "bucket": b, "key": k, "val": ""})
        else:
            emit_put()
    elif r < 0.95:
        if any(b not in existing for b in bucket_names):
            emit_mk()
        else:
            emit_put()
    else:
        if len(existing) > 1:
            b = rng.choice(existing)
            existing.remove(b)
            keys.pop(b, None)
            ops.append({"op": "rm", "bucket": b, "key": "", "val": ""})
        else:
            emit_put()

with open(out, "w") as f:
    for o in ops:
        f.write(json.dumps(o) + "\n")