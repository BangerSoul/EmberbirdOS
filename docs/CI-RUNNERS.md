# CI runners for the X2 build

This page records what the repository can actually run on, measured rather than assumed,
and how `guest-build.yml` chooses. The short version: **no runner registered on this
repository can build the guest today**, and that is a capacity fact, not a configuration
mistake that YAML can fix.

## What this repository has (checked 2026-11-30)

| Runner | Disk | RAM | vCPU | Can build X2? |
|---|---|---|---|---|
| `ubuntu-latest` (GitHub-hosted standard) | 14 GB SSD | 16 GB | 4 | **No** — the sync alone is ~250 GB cold |
| GitHub larger runner 8-core | 300 GB SSD | 32 GB | 8 | Only with a paid plan and a card on the account |
| GitHub larger runner 16-core | 600 GB SSD | 64 GB | 16 | Same billing gate |
| Any self-hosted runner | — | — | — | **None registered**: `GET /repos/BangerSoul/EmberbirdOS/actions/runners` returns `total_count: 0` |
| Namespace (`nscloud-*` labels) | provider-defined NVMe | provider-defined | provider-defined | Unverified: whether the Namespace GitHub App is installed cannot be read with this token (`GET /user/installations` → 403, needs an app-authorized token) |

The repository is public, so standard runners are free and unmetered — and still 14 GB.
A runner's label proves nothing about its disk, so the workflow never reads capacity from
the label.

## How the workflow chooses

`guest-build.yml` has a `plan` job that measures `df` on the directory the build writes
to, `/proc/meminfo`, and `nproc`, then hands the numbers to `tools/ci/runner-plan.py`:

```bash
python3 tools/ci/runner-plan.py --disk-gb 320 --mem-gb 32 --cpus 8 --seeded \
    --partitions systemimage,vendorimage --json
```

The planner owns the floors, and its tests pin them to the recipe's own defaults
(`tools/guest-build/build-from-manifest.sh`: 250 GB cold, 120 GB when the workspace
already owns a `.repo`, 15 GB RAM hard cut):

- **cold** workspace: ~250 GB free on the build filesystem;
- **seeded** workspace (a warm builder or Crave node): ~120 GB, because the sync is a
  delta and `out/` is the new cost;
- below 16 GB RAM the build is killed, so 15 GB is a refusal and 16 GB is the target.

A 14 GB runner is refused in about 15 seconds with the shortfall and the class that
would have been enough — instead of dying hours later inside `repo sync`.

## Several builders: what works and what does not

Disk is per machine. Three 300 GB runners are three 300 GB builds; they are never one
900 GB build. So "more builders" helps only when each builder can hold the whole tree
and the work splits along something a machine can build alone.

Partitions are that split. AOSP builds `systemimage`, `vendorimage`, `productimage`, …
as independent `make` targets, so each can be built on its own machine:

```yaml
# workflow_dispatch
mode: build-from-manifest
runner_label: <a label whose machines each clear the floor>
partitions: systemimage,vendorimage
```

The planner returns one shard per partition, the matrix runs one job per shard, and
`collect-shards` records every shard's files with SHA-256 in `merge-manifest.json`.

**Merging is a hand-off, not a claim.** Assembling one flashable image from those shards
needs `lpmake`/`simg2img` from a real AOSP checkout; no job runs it, so no job says the
image was merged. The manifest says so in `merge_status`, in the same spirit as the X2
record: a merge nobody ran is not evidence.

## Source sync and disk hygiene

- `repo sync` now carries `--prune` on every plain sync: remote-tracking refs whose
  branches were deleted upstream are dropped, so a long-lived builder stops carrying
  dead refs and their packs. The lock pins immutable SHAs/tags, so nothing pinned
  depends on a ref that pruning removes.
- The pre-seeded path is unchanged: `resync.sh` on Crave, a targeted sync of only the
  delta projects when the seed lacks them, and a scoped repair for drifted paths.
- A cold 250 GB floor is the honest number for a runner that has never synced; a
  builder meant to be reused should keep its `.repo` and pay the 120 GB seeded floor.

## To make the build possible

1. A runner with ≥ 250 GB free on its build filesystem and ≥ 16 GB RAM. Either
   - self-hosted: register it with the label named in `runner_label` (the workflow
     supports any label), or
   - Namespace: install the GitHub App and create a profile whose local NVMe clears the
     floor, then pass its `nscloud-...` label, or
   - GitHub larger runners: needs a paid plan and a card; the 8-core shape has 300 GB.
2. A Windows 11 host with WHPX + QEMU for X3–X5 (see `WINDOWS-HOST-INTEGRATION.md`).
3. Crave remains the documented path that has produced builds
   (`docs/M2-CRAVE-BUILD.md`), with a pre-seeded tree.
