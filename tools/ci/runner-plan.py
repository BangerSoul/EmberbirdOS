#!/usr/bin/env python3
"""Decide what a given runner can build, and how to split it across builders.

WHY THIS EXISTS
    ``tools/guest-build/build-from-manifest.sh`` already gates on disk and RAM, but the
    workflow that drives it had its own copy of the numbers (~300 GB / 16 GB) and neither
    place knew how many PARTITIONS a machine could produce. That left three questions
    answered by prose in a comment: which runner class is enough, how much disk each
    builder needs, and whether several builders are worth using.

    This module is the one place those are answered, as data, from MEASURED capacity -
    never from a label. A self-hosted or provider label means nothing on its own:
    ``runs-on: nscloud-...`` says nothing about the NVMe behind it, and a "larger
    runner" is a billing feature, not a guarantee. So the planner takes the numbers the
    host actually reports (``df``, ``/proc/meminfo``, ``nproc``) and decides.

WHAT IT DOES NOT DO
    It does not merge partitions. Building several partition images on several builders
    is mechanical; merging them into one flashable image needs ``lpmake``/``simg2img``
    from a real AOSP checkout, so the merge step stays a recorded hand-off - the shard
    images plus a manifest - rather than a claim this tool cannot verify.

COST MODEL (measured from docs/M2-CRAVE-BUILD.md and job history)
    * COLD floor: a from-scratch ``repo sync`` + build needs ~250 GB.
    * SEEDED floor: a tree that already owns ``.repo`` only needs the delta + ``out/``
      - the runbook's own number is 120 GB (job 301901: 204 GB free on a 132 GB tree
      was buildable; the old ~300 GB gate rejected it).
    * RAM floor: 16 GB. The build is killed under it, so below 15 the answer is "no".
    * Each builder is independent. Partition shards do NOT share a filesystem: two
      builders with 300 GB each are two 300 GB builds, never one 600 GB one.

Usage::

    python3 tools/ci/runner-plan.py --disk-gb 14 --mem-gb 16 --cpus 4
    python3 tools/ci/runner-plan.py --disk-gb 320 --mem-gb 32 --cpus 8 --seeded \
        --partitions systemimage,vendorimage --json

Exit status: 0 when the plan is feasible, 1 when the runner cannot build (with the
shortfall in the message). ``--check`` prints only the verdict, for a preflight step.
"""

from __future__ import annotations

import argparse
import json
import sys

#: Disk a builder needs when the workspace is cold (full sync + build), in GB.
COLD_FLOOR_GB = 250
#: Disk a builder needs when the workspace already owns a `.repo` (delta + out/).
SEEDED_FLOOR_GB = 120
#: RAM below this kills an AOSP build; 16 is the practical floor, 15 the hard cut.
MEM_FLOOR_GB = 15
#: RAM the build is designed for - reported, not enforced, so the plan can say "tight".
MEM_COMFORT_GB = 16

#: Known runner classes, for messages only. The decision never trusts these: they exist
#: so a refusal can name what WOULD have been enough instead of saying "not enough".
RUNNER_CLASSES = {
    "github-standard": {"cpus": 4, "mem_gb": 16, "disk_gb": 14,
                        "note": "GitHub-hosted ubuntu-latest (public repo): 4 vCPU/16 GB/14 GB SSD"},
    "github-larger-8": {"cpus": 8, "mem_gb": 32, "disk_gb": 300,
                        "note": "GitHub larger runner 8-core: needs a paid plan and a card; 300 GB SSD"},
    "github-larger-16": {"cpus": 16, "mem_gb": 64, "disk_gb": 600,
                         "note": "GitHub larger runner 16-core: 600 GB SSD"},
    "github-larger-32": {"cpus": 32, "mem_gb": 128, "disk_gb": 1200,
                         "note": "GitHub larger runner 32-core: 1200 GB SSD"},
}

#: Partition image targets a shard may build. Each is an independent `make` target in an
#: AOSP tree, which is why one builder per partition is possible at all.
PARTITION_TARGETS = (
    "systemimage",
    "systemextimage",
    "vendorimage",
    "odmimage",
    "productimage",
    "bootimage",
)


def disk_floor_gb(seeded: bool) -> int:
    return SEEDED_FLOOR_GB if seeded else COLD_FLOOR_GB


def plan(disk_gb: float, mem_gb: float, cpus: int, seeded: bool = False,
         partitions: list[str] | None = None) -> dict:
    """Return the build plan for one runner, and the partition split if asked for.

    Feasibility is per BUILDER. With several partitions, each name is one builder that
    must clear the floor on its own; the returned ``shards`` list is that assignment.
    """
    if cpus < 1:
        raise ValueError("cpus must be >= 1")
    floor = disk_floor_gb(seeded)
    want = [p.strip() for p in (partitions or []) if p.strip()]
    unknown = [p for p in want if p not in PARTITION_TARGETS]
    result: dict = {
        "seeded": bool(seeded),
        "measured": {"disk_gb": round(float(disk_gb), 1), "mem_gb": round(float(mem_gb), 1),
                     "cpus": int(cpus)},
        "floors": {"disk_gb": floor, "mem_gb": MEM_FLOOR_GB},
        "unknown_partitions": unknown,
        "shards": [],
        "make_jobs": max(1, int(cpus)),
        "sync_jobs": max(1, int(cpus)),
    }
    if unknown:
        result.update(feasible=False, reason=(
            "unknown partition target(s): %s (known: %s)"
            % (", ".join(unknown), ", ".join(PARTITION_TARGETS))))
        return result

    shortfalls = []
    if disk_gb < floor:
        shortfalls.append("%.1f GB free, %.0f GB needed (%s tree)"
                          % (disk_gb, floor, "seeded" if seeded else "cold"))
    if mem_gb < MEM_FLOOR_GB:
        shortfalls.append("%.1f GB RAM, %.0f GB needed" % (mem_gb, MEM_FLOOR_GB))
    result["feasible"] = not shortfalls
    if shortfalls:
        result["reason"] = "; ".join(shortfalls)
        result["needs"] = _what_would_do(floor)
        return result

    result["reason"] = "runner clears the floors"
    if mem_gb < MEM_COMFORT_GB:
        result["warning"] = ("%.1f GB RAM is below the %.0f GB the build is tuned for; "
                             "expect OOM kills with %d jobs"
                             % (mem_gb, MEM_COMFORT_GB, result["make_jobs"]))

    if want:
        result["shards"] = [
            {"name": t, "make_target": t, "disk_needed_gb": floor,
             "isolation": "own builder: partitions never share a filesystem"}
            for t in want
        ]
        result["merge"] = ("hand-off: collect each shard's image and record them in a "
                           "merge manifest; assembling them into one flashable image "
                           "needs lpmake/simg2img from a real AOSP checkout")
    else:
        result["shards"] = [{"name": "single", "make_target": "iso_img",
                             "disk_needed_gb": floor,
                             "isolation": "single builder"}]
    return result


def _what_would_do(floor: int) -> list[str]:
    out = []
    for name, spec in RUNNER_CLASSES.items():
        if spec["disk_gb"] >= floor:
            out.append("%s: %s" % (name, spec["note"]))
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="plan a guest build for a measured runner")
    ap.add_argument("--disk-gb", type=float, required=True,
                    help="free GB on the filesystem the build writes to")
    ap.add_argument("--mem-gb", type=float, required=True, help="total RAM in GB")
    ap.add_argument("--cpus", type=int, required=True)
    ap.add_argument("--seeded", action="store_true",
                    help="the workspace already owns a .repo (incremental sync)")
    ap.add_argument("--partitions", default="",
                    help="comma-separated partition targets to build in parallel")
    ap.add_argument("--json", action="store_true", help="print the plan as JSON")
    ap.add_argument("--check", action="store_true",
                    help="print only the verdict; exit 1 when infeasible")
    args = ap.parse_args(argv)

    result = plan(args.disk_gb, args.mem_gb, args.cpus, args.seeded,
                  args.partitions.split(",") if args.partitions else [])

    if args.json:
        print(json.dumps(result, indent=2))
    elif args.check:
        print(("OK" if result["feasible"] else "REFUSED") + ": " + result["reason"])
        for need in result.get("needs", []):
            print("  enough disk: " + need)
    else:
        m = result["measured"]
        f = result["floors"]
        kind = "seeded" if result["seeded"] else "cold"
        print("runner: %s GB disk, %s GB RAM, %s cpus" % (m["disk_gb"], m["mem_gb"], m["cpus"]))
        print("floors: %s GB disk (%s), %s GB RAM" % (f["disk_gb"], kind, f["mem_gb"]))
        print(("feasible: YES" if result["feasible"] else "feasible: NO") + " - " + result["reason"])
        for shard in result["shards"]:
            print("  shard %-14s target=%-14s disk>=%s GB"
                  % (shard["name"], shard["make_target"], shard["disk_needed_gb"]))
    return 0 if result["feasible"] else 1


if __name__ == "__main__":
    sys.exit(main())
