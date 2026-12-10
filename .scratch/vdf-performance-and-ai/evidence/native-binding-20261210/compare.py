"""Compare VDF sample data between database exports, matched by file name.

Usage: python3 compare.py <reference export.json> <candidate export.json> [label]
Reports, per file present in both with full samples: identical samples, and for
differing files the mean absolute per-pixel difference across samples.
"""
import base64
import json
import os
import sys


def load(path):
    entries = json.load(open(path))["Entries"]
    out = {}
    for e in entries:
        gray = {k: v for k, v in (e.get("grayBytes") or {}).items() if v}
        out[os.path.basename(e["Path"])] = (gray, e.get("PHashes") or {}, e.get("Flags"))
    return out


def mean_abs_diff(a, b):
    da, db = base64.b64decode(a), base64.b64decode(b)
    if len(da) != len(db):
        return None
    return sum(abs(x - y) for x, y in zip(da, db)) / len(da)


ref, cand = load(sys.argv[1]), load(sys.argv[2])
label = sys.argv[3] if len(sys.argv) > 3 else "candidate"
common = [n for n in ref if n in cand]
both_full = [n for n in common if len(ref[n][0]) >= 20 and len(cand[n][0]) >= 20]
identical = phash_identical = 0
worst = []
for n in both_full:
    rg, rp, _ = ref[n]
    cg, cp, _ = cand[n]
    if rg == cg:
        identical += 1
    else:
        keys = sorted(set(rg) & set(cg))
        diffs = [d for d in (mean_abs_diff(rg[k], cg[k]) for k in keys) if d is not None]
        pos_match = sorted(rg) == sorted(cg)
        worst.append((max(diffs) if diffs else -1, sum(diffs) / len(diffs) if diffs else -1, pos_match, n))
    if rp == cp:
        phash_identical += 1
print(f"[{label}] files in both: {len(common)}; both with 20 samples: {len(both_full)}")
print(f"[{label}] identical gray samples: {identical}/{len(both_full)}; identical pHashes: {phash_identical}/{len(both_full)}")
only_ref = [n for n in common if len(ref[n][0]) >= 20 and len(cand[n][0]) < 20]
only_cand = [n for n in common if len(cand[n][0]) >= 20 and len(ref[n][0]) < 20]
print(f"[{label}] full only in reference: {len(only_ref)}; full only in candidate: {len(only_cand)}")
for w in sorted(worst, reverse=True)[:8]:
    print(f"[{label}]   differs: max mean|d|={w[0]:.2f} avg={w[1]:.2f} same positions={w[2]} {w[3][:90]}")
