"""Tests for the batch tools: spec expansion and the input check (batch/manifest.py), resubmission ranges
(batch/collect.py), and staging and peak memory (batch/job.py)."""
import importlib.util
import json
import shlex
import sys
from pathlib import Path

import pytest

BATCH = Path(__file__).resolve().parents[1] / "batch"


def load(name):
    spec = importlib.util.spec_from_file_location(name, BATCH / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


manifest = load("manifest")


def spec(**kw):
    base = dict(name="b", years="1982-1984", climates=["historical", "rcp85cooler"],
                runs=[dict(name="r1"), dict(name="r2", series=["runs/{run}/ts/{climate}"], solver="gurobi")],
                variants=[dict(name="base"), dict(name="v", series_add=["extra/{year}"], options={"max_steps": 1},
                                                   solver="highs")])
    base.update(kw)
    return base


def test_every_combination_once_with_its_series_and_solver():
    rows = manifest.expand(spec())
    assert len(rows) == 2 * 2 * 2 * 3
    assert [r["job"] for r in rows] == list(range(24))
    outs = {r["out"] for r in rows}
    assert len(outs) == 24 and "b/r2/v/rcp85cooler/1984" in outs
    r = next(r for r in rows if r["run"] == "r2" and r["variant"] == "v" and r["climate"] == "rcp85cooler")
    assert json.loads(r["series"]) == ["runs/r2/ts/rcp85cooler", f"extra/{r['year']}"]
    assert json.loads(r["options"]) == {"max_steps": 1}
    assert r["solver"] == "highs"                                    # the variant's solver wins
    r = next(r for r in rows if r["run"] == "r2" and r["variant"] == "base")
    assert r["solver"] == "gurobi"                                   # then the run's
    r = next(r for r in rows if r["run"] == "r1" and r["variant"] == "base")
    assert r["solver"] == "site" and json.loads(r["series"]) == [f"time_series/{r['climate']}"]


def test_options_merge_batch_then_run_then_variant():
    s = spec(options={"a": 1, "b": 1}, runs=[dict(name="r", options={"b": 2, "c": 2})],
             variants=[dict(name="v", options={"c": 3})])
    (r, *_) = manifest.expand(s)
    assert json.loads(r["options"]) == {"a": 1, "b": 2, "c": 3}


def test_bad_specs_are_refused():
    with pytest.raises(ValueError, match="solver"):
        manifest.expand(spec(solver="cplex"))
    with pytest.raises(ValueError, match="solver key"):
        manifest.expand(spec(options={"solver": "highs"}))
    with pytest.raises(ValueError, match="repeat"):
        manifest.expand(spec(variants=[dict(name="a"), dict(name="a")]))
    with pytest.raises(ValueError, match="no \\[\\[runs\\]\\]"):
        manifest.expand(spec(runs=[]))


def test_manifest_is_written_only_if_its_jobs_pass_the_input_check(tmp_path, monkeypatch):
    """manifest.py runs scripts/check_inputs.jl on the jobs before it writes the manifest and writes nothing if a job
    fails; --no-check skips the check. A Python script stands in for Julia here (tests/test_options.jl tests the check
    itself)."""
    fake = tmp_path / "julia.py"
    fake.write_text("import json, os, sys\n"
                    "script, manifest, root = sys.argv[1:]\n"
                    "rows = open(manifest).read().splitlines()[1:]\n"
                    "log = dict(script=script, rows=len(rows), root=root, project=os.environ['JULIA_PROJECT'])\n"
                    "open(os.environ['FAKE_LOG'], 'w').write(json.dumps(log))\n"
                    "sys.exit(int(os.environ['FAKE_EXIT']))\n")
    monkeypatch.setenv("JULIA_CMD", f"{shlex.quote(sys.executable)} {shlex.quote(str(fake))}")
    log = tmp_path / "log.json"
    monkeypatch.setenv("FAKE_LOG", str(log))
    spec_path = tmp_path / "b.toml"
    spec_path.write_text('name = "b"\nyears = "1983-1984"\n[[runs]]\nname = "r"\n')
    out = tmp_path / "m.csv"
    args = [str(spec_path), "--out", str(out), "--data-root", str(tmp_path)]

    monkeypatch.setenv("FAKE_EXIT", "1")
    with pytest.raises(SystemExit, match="not written"):
        manifest.main(args)
    assert not out.exists()
    called = json.loads(log.read_text())
    assert called["script"] == str(BATCH.parent / "scripts" / "check_inputs.jl")
    assert called["rows"] == 2 and called["root"] == str(tmp_path) and called["project"] == str(BATCH.parent)

    monkeypatch.setenv("FAKE_EXIT", "0")
    manifest.main(args)
    assert len(out.read_text().splitlines()) == 3

    out.unlink()
    log.unlink()
    monkeypatch.setenv("FAKE_EXIT", "1")
    manifest.main(args + ["--no-check"])
    assert out.exists() and not log.exists()


def test_resubmit_ranges():
    collect = load("collect")
    assert collect.ranges([7, 3, 8, 9, 0, 1]) == "0-1,3,7-9"
    assert collect.ranges([]) == ""


def test_peak_memory_of_a_child_killed_by_sigkill():
    """child_peak_memory_gb still counts a child killed by SIGKILL, as Julia is when it exceeds its memory."""
    import subprocess
    job = load("job")
    code = "import os, signal; b = b'x' * (300 * 2**20); os.kill(os.getpid(), signal.SIGKILL)"  # allocates 300 MB
    assert subprocess.run([sys.executable, "-c", code]).returncode == -9
    assert job.child_peak_memory_gb() >= 0.25


def test_overlap_stages_the_neighboring_years(tmp_path):
    """With overlap_days above 0, stage() also copies the series of the years before and after the job's year."""
    job = load("job")
    data = tmp_path / "data"
    (data / "runs" / "r" / "config").mkdir(parents=True)
    (data / "runs" / "r" / "config" / "a.csv").write_text("x\n")
    (data / "runs" / "r" / "simulation.json").write_text(json.dumps({"fuel_price_file": "ts/fuel.csv"}))
    (data / "ts" / "h").mkdir(parents=True)
    (data / "ts" / "fuel.csv").write_text("x\n")
    names = ["load_baseline", "load_resstock", "load_comstock", "load_ev", "wind", "solar", "hydro"]
    for year in (1982, 1983, 1985):                     # 1984 is missing, as after a climate experiment's last year
        for n in names:
            (data / "ts" / "h" / f"{n}_{year}.csv").write_text("x\n")
    row = dict(run="r", year="1983", series=json.dumps(["ts/h"]), options=json.dumps({"overlap_days": 7}))

    work = tmp_path / "w1"
    config, sources = job.stage(row, str(data), work)
    assert job.overlap_days(row, config) == 7
    assert "hydro_1982.csv" in sources and "hydro_1983.csv" in sources and "hydro_1985.csv" not in sources
    assert (work / "series" / "load_ev_1982.csv").exists()
    assert job.neighbor_years(sources, 1983) == [1982]

    row["options"] = json.dumps({})                     # no overlap: the year's files only
    config, sources = job.stage(row, str(data), tmp_path / "w2")
    assert job.overlap_days(row, config) == 0
    assert sorted(sources) == sorted(f"{n}_1983.csv" for n in names)
