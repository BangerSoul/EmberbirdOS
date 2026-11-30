#!/usr/bin/env python3
"""Offline tests for ``tools/ci/runner-plan.py``.

WHY THIS EXISTS
    The runner plan is consumed by a workflow that spends hours and hundreds of GB on a
    remote machine. A planner that is wrong in the permissive direction sends the build
    to die inside ``repo sync``; wrong in the strict direction it refuses a runner that
    would have worked (job 301901: 204 GB free on a seeded tree, buildable). Both
    mistakes are cheap to catch here and expensive to catch in CI.

    The last group also pins the planner's floors against the recipe's own numbers:
    ``tools/guest-build/build-from-manifest.sh`` is what actually dies, so its defaults
    are the authority and a drift between the two must go red here.

Usage::  python3 -m pytest tools/checks/test-runner-plan.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
PLANNER_PATH = os.path.join(REPO, "tools", "ci", "runner-plan.py")
RECIPE = os.path.join(REPO, "tools", "guest-build", "build-from-manifest.sh")
WORKFLOW = os.path.join(REPO, ".github", "workflows", "guest-build.yml")

_spec = importlib.util.spec_from_file_location("runner_plan", PLANNER_PATH)
runner_plan = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(runner_plan)


def cli(*args: str):
    return subprocess.run([sys.executable, PLANNER_PATH, *args],
                          capture_output=True, text=True, timeout=60)


# ------------------------------------------------------------------ decisions ----

def test_standard_runner_is_refused_cold():
    res = runner_plan.plan(disk_gb=14, mem_gb=16, cpus=4)
    assert res["feasible"] is False
    assert "250" in res["reason"]
    assert res["shards"] == []
    assert any("github-larger-8" in need for need in res["needs"])


def test_seeded_tree_uses_the_smaller_floor():
    cold = runner_plan.plan(disk_gb=140, mem_gb=16, cpus=4)
    seeded = runner_plan.plan(disk_gb=140, mem_gb=16, cpus=4, seeded=True)
    assert cold["feasible"] is False and cold["floors"]["disk_gb"] == 250
    assert seeded["feasible"] is True and seeded["floors"]["disk_gb"] == 120


def test_ram_floor_is_enforced_even_with_disk():
    res = runner_plan.plan(disk_gb=400, mem_gb=12, cpus=8)
    assert res["feasible"] is False
    assert "RAM" in res["reason"]


def test_larger_runner_plans_a_single_build():
    res = runner_plan.plan(disk_gb=300, mem_gb=32, cpus=8)
    assert res["feasible"] is True
    assert [s["make_target"] for s in res["shards"]] == ["iso_img"]
    assert res["make_jobs"] == 8 and res["sync_jobs"] == 8
    assert "warning" not in res


def test_tight_ram_warns_instead_of_refusing():
    res = runner_plan.plan(disk_gb=300, mem_gb=15.5, cpus=8)
    assert res["feasible"] is True
    assert "below" in res["warning"]


def test_partitions_become_independent_shards():
    res = runner_plan.plan(disk_gb=320, mem_gb=32, cpus=8, seeded=True,
                           partitions=["systemimage", "vendorimage"])
    assert res["feasible"] is True
    assert [s["make_target"] for s in res["shards"]] == ["systemimage", "vendorimage"]
    assert all("never share a filesystem" in s["isolation"] for s in res["shards"])
    assert "merge" in res


def test_each_shard_needs_the_full_floor_not_the_split():
    # 3 builders are 3 x 120 GB, not one 360 GB machine: a 130 GB runner still
    # qualifies per shard, but nothing claims 3 x 130 is a 390 GB disk.
    res = runner_plan.plan(disk_gb=130, mem_gb=32, cpus=8, seeded=True,
                           partitions=["systemimage", "vendorimage", "productimage"])
    assert res["feasible"] is True
    assert len(res["shards"]) == 3
    assert all(s["disk_needed_gb"] == 120 for s in res["shards"])


def test_unknown_partition_is_named():
    res = runner_plan.plan(disk_gb=400, mem_gb=32, cpus=8, partitions=["superimage"])
    assert res["feasible"] is False
    assert "superimage" in res["reason"]
    assert "systemimage" in res["reason"]


# ------------------------------------------------------------------------ CLI ----

def test_cli_exit_codes_and_message():
    ok = cli("--disk-gb", "320", "--mem-gb", "32", "--cpus", "8", "--seeded", "--check")
    assert ok.returncode == 0, ok.stderr
    assert ok.stdout.startswith("OK:")
    bad = cli("--disk-gb", "14", "--mem-gb", "16", "--cpus", "4", "--check")
    assert bad.returncode == 1
    assert "REFUSED" in bad.stdout


def test_cli_human_output_renders():
    # Regression: the human path used %-mapping plus positional args and died with
    # "format requires a mapping" the first time it was run for real.
    out = cli("--disk-gb", "320", "--mem-gb", "32", "--cpus", "8", "--seeded")
    assert out.returncode == 0, out.stderr
    assert "floors: 120 GB disk (seeded)" in out.stdout
    assert "target=iso_img" in out.stdout
    assert "Traceback" not in out.stderr


def test_cli_json_is_machine_readable():
    out = cli("--disk-gb", "320", "--mem-gb", "32", "--cpus", "8", "--seeded",
              "--partitions", "systemimage,vendorimage", "--json")
    assert out.returncode == 0, out.stderr
    doc = json.loads(out.stdout)
    assert doc["feasible"] is True
    assert [s["make_target"] for s in doc["shards"]] == ["systemimage", "vendorimage"]


# ------------------------------------------------- no drift from the real recipe ----

def test_floors_match_the_recipe_defaults():
    with open(RECIPE, encoding="utf-8") as fh:
        text = fh.read()
    assert 'DISK_FLOOR_GB:-250' in text, "cold floor in the recipe moved; update runner-plan.py"
    assert 'DISK_FLOOR_GB:-120' in text, "seeded floor in the recipe moved; update runner-plan.py"
    assert '"$mem_gb" -lt 15' in text, "RAM floor in the recipe moved; update runner-plan.py"


def test_workflow_preflight_runs_the_planner():
    with open(WORKFLOW, encoding="utf-8") as fh:
        text = fh.read()
    assert "tools/ci/runner-plan.py" in text, "guest-build preflight does not use the planner"
    assert "--seeded" in text, "preflight never considers a pre-seeded workspace"
