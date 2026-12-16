"""Reference outputs: short windows of runs/test_run (1983), run with HiGHS on one thread.

    python3 tests/reference/reference.py run OUT [--case NAME ...] [--window NAME ...] [--julia "julia"]
                                                 [--separate SCRIPT]
    python3 tests/reference/reference.py check OUT
    python3 tests/reference/reference.py save OUT

`run` runs each case of cases.json in each window into OUT/<case>_<window>/ (the run's simulation.json, env.txt,
log.txt and output/1983/), `check` compares the outputs in OUT with expected/, and `save` replaces expected/ with them.
By default one Julia process runs every case (run_cases.jl), so that the packages load and compile once; with
`--separate SCRIPT` (such as src/FULL_SIMULATION.jl), each case runs in a Julia process of its own, as
`julia SCRIPT simulation.json 1983`. A run of the same model, Manifest and machine gives the same output files byte for
byte, except the three that record run times (optimizer_stats.csv, simulation.log and timing.json); `check` reports
any other file that differs, and for each run with a differing file it also compares the steps' objectives and the
units' totals in unit_summary.csv.
"""
import argparse
import csv
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
YEAR = 1983
# Files that record run times, so differ between runs of the same model
TIMED = {"optimizer_stats.csv", "simulation.log", "timing.json"}


def load_cases():
    spec = json.loads((HERE / "cases.json").read_text())
    return spec["common"], spec["windows"], spec["cases"]


def synthetic_series(dest):
    """Hourly interface ratings and tie limits for test_run, made up and the same in every run: each internal
    interface between 0.8 and 1 of its limits, each Source's import and export caps between 0.5 and 1 of its static
    caps, on daily and weekly cycles."""
    import math
    hours = 8760
    stamps = [f"2019-{m:02d}-{d:02d} {h:02d}:00:00" for m, days in enumerate(
        (31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31), start=1) for d in range(1, days + 1) for h in range(24)]
    assert len(stamps) == hours
    grid = REPO / "runs" / "test_run" / "config" / "grid"
    with open(grid / "interfaceflow_limits.csv") as f:
        ifaces = [f"IF_{r['index']}" for r in csv.DictReader(f) if r["zones"] != "PJM_East-PJM_Rest"]
    with open(dest / f"interface_ratings_{YEAR}.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["datetime"] + ifaces)
        for t in range(hours):
            w.writerow([stamps[t]] + [round(0.9 + 0.1 * math.cos(2 * math.pi * (t + 3 * i) / 24), 6)
                                      for i in range(len(ifaces))])
    with open(grid / "external_interconnects.csv") as f:
        sources = [(f"Source_{r['name']}_{r['bus_id']}", float(r["if_max_mw"]), -float(r["if_min_mw"]))
                   for r in csv.DictReader(f)]
    with open(dest / f"tie_limits_{YEAR}.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["datetime"] + [f"{s}_{d}" for s, _, _ in sources for d in ("import", "export")])
        for t in range(hours):
            row = [stamps[t]]
            for i, (_, imp, exp) in enumerate(sources):
                a = 0.75 + 0.25 * math.sin(2 * math.pi * (t + 5 * i) / 168)
                row += [round(imp * a, 3), round(exp * (1.5 - a), 3)]
            w.writerow(row)


def prepare(case, window, common, windows, cases, out):
    """The case's folder: simulation.json, and when the case needs them a run folder (config/) and a series folder."""
    c = cases[case]
    d = out / f"{case}_{window}"
    if d.exists():
        shutil.rmtree(d)
    d.mkdir(parents=True)
    config = json.loads((REPO / "runs" / "test_run" / "simulation.json").read_text())
    config.update(common)
    config.update(windows[window])
    config.update(c.get("options", {}))
    config["sim_years"] = YEAR
    (d / "simulation.json").write_text(json.dumps(config, indent=1) + "\n")
    run_dir = REPO / "runs" / "test_run"
    if "replace" in c:
        run_dir = d / "run"
        shutil.copytree(REPO / "runs" / "test_run" / "config", run_dir / "config",
                        ignore=shutil.ignore_patterns(".DS_Store"))
        for target, source in c["replace"].items():
            shutil.copyfile(HERE / source, run_dir / "config" / target)
    series = REPO / "time_series" / "historical"
    if c.get("synthetic_series"):
        series = d / "series"
        series.mkdir()
        for p in sorted((REPO / "time_series" / "historical").glob(f"*_{YEAR}.csv")):
            (series / p.name).symlink_to(p)
        synthetic_series(series)
    env = dict(PROJECT_DIR=str(REPO), RUN_NAME=case, RUN_DIR=str(run_dir), TIMESERIES_DIR=str(series),
               OUTPUT_DIR=str(d / "output"), CLIMATE_SCENARIO="historical")
    (d / "env.txt").write_text("".join(f"{k}={v}\n" for k, v in env.items()))
    return d, env


def run(args):
    common, windows, cases = load_cases()
    out = Path(args.out).resolve()
    folders = [prepare(case, window, common, windows, cases, out)
               for case in args.case or list(cases) for window in args.window or list(windows)]
    julia = shlex.split(args.julia)
    failed = []
    if args.separate:
        for d, env in folders:
            cmd = julia + [str(REPO / args.separate), str(d / "simulation.json"), str(YEAR)]
            print(f"{d.name}: {' '.join(cmd)}", flush=True)
            with open(d / "log.txt", "w") as log:
                status = subprocess.run(cmd, env=dict(os.environ, JULIA_PROJECT=str(REPO), **env), stdout=log,
                                        stderr=subprocess.STDOUT).returncode
            status == 0 or failed.append(d.name)
    else:
        cmd = julia + [str(HERE / "run_cases.jl"), str(YEAR)] + [str(d) for d, _ in folders]
        print(" ".join(cmd), flush=True)
        subprocess.run(cmd, env=dict(os.environ, JULIA_PROJECT=str(REPO)))
        failed = [d.name for d, _ in folders if not (d / "output" / str(YEAR) / "timing.json").is_file()]
    if failed:
        sys.exit(f"failed: {', '.join(failed)}; see log.txt in their folders")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def results(out):
    """Each case and window's output folder in `out`."""
    _, windows, cases = load_cases()
    return {f"{c}_{w}": out / f"{c}_{w}" / "output" / str(YEAR) for c in cases for w in windows}


def digests(folder):
    return {p.name: sha256(p) for p in sorted(folder.iterdir()) if p.is_file() and p.name not in TIMED}


def objectives(folder):
    with open(folder / "optimizer_stats.csv") as f:
        return [float(r["objective_value"]) for r in csv.DictReader(f)]


def read_table(path):
    with open(path) as f:
        return list(csv.DictReader(f))


def save(args):
    out = Path(args.out).resolve()
    expected = HERE / "expected"
    if expected.exists():
        shutil.rmtree(expected)
    for name, folder in results(out).items():
        dest = expected / name
        dest.mkdir(parents=True)
        (dest / "sha256.txt").write_text("".join(f"{h}  {n}\n" for n, h in digests(folder).items()))
        (dest / "objectives.txt").write_text("".join(f"{v!r}\n" for v in objectives(folder)))
        shutil.copyfile(folder / "unit_summary.csv", dest / "unit_summary.csv")
    timing = json.loads((next(iter(results(out).values())) / "timing.json").read_text())
    (expected / "environment.json").write_text(json.dumps({
        "manifest_sha256": sha256(REPO / "Manifest.toml"),
        "solver_package_version": timing["solver_package_version"],
        "julia_threads": timing["julia_threads"],
    }, indent=1) + "\n")
    print(f"Saved {len(results(out))} references in {expected}")


def check(args):
    out = Path(args.out).resolve()
    expected = HERE / "expected"
    env = json.loads((expected / "environment.json").read_text())
    if sha256(REPO / "Manifest.toml") != env["manifest_sha256"]:
        print("Manifest.toml differs from the one the references were made with, so outputs may differ")
    differ = 0
    found = {name: folder for name, folder in results(out).items() if folder.parent.parent.is_dir()}
    if not found:
        sys.exit(f"no runs in {out}")
    for name, folder in found.items():
        if not (expected / name).is_dir():
            differ += 1
            print(f"{name}: no reference in expected/")
            continue
        ref = dict(line.split()[::-1] for line in (expected / name / "sha256.txt").read_text().splitlines())
        got = digests(folder) if folder.is_dir() else {}
        changed = sorted(n for n in set(ref) | set(got) if ref.get(n) != got.get(n))
        if not changed:
            print(f"{name}: identical ({len(ref)} files)")
            continue
        differ += 1
        print(f"{name}: {len(changed)} of {len(ref)} files differ: {', '.join(changed)}")
        if not got:
            continue
        old = [float(v) for v in (expected / name / "objectives.txt").read_text().split()]
        new = objectives(folder)
        rel = [abs(a - b) / max(abs(a), 1.0) for a, b in zip(old, new)]
        print(f"  objectives: {len(old)} steps expected, {len(new)} run; largest relative difference "
              f"{max(rel, default=0.0):.3g}")
        a = {r["unit"]: r for r in read_table(expected / name / "unit_summary.csv")}
        b = {r["unit"]: r for r in read_table(folder / "unit_summary.csv")}
        worst = []
        for unit in sorted(set(a) & set(b)):
            for col, x in a[unit].items():
                try:
                    worst.append((abs(float(x) - float(b[unit][col])), unit, col, x, b[unit][col]))
                except ValueError:
                    continue
        worst.sort(reverse=True)
        for d, unit, col, x, y in worst[:5]:
            d > 0 and print(f"  unit_summary {unit} {col}: {x} expected, {y} run")
    sys.exit(1 if differ else 0)


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="command", required=True)
    r = sub.add_parser("run")
    r.add_argument("out")
    r.add_argument("--case", action="append", help="a case of cases.json (default: all)")
    r.add_argument("--window", action="append", help="a window of cases.json (default: all)")
    r.add_argument("--julia", default="julia", help="the command that runs Julia, for example \"julia +1.12.5\"")
    r.add_argument("--separate", metavar="SCRIPT",
                   help="run each case in a Julia process of its own with this script, relative to the repository")
    for name in ("check", "save"):
        sub.add_parser(name).add_argument("out")
    args = p.parse_args()
    {"run": run, "check": check, "save": save}[args.command](args)


if __name__ == "__main__":
    main()
