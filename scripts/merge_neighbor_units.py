"""Write a copy of a run with its neighbor units merged at each bus, to time the merged units against the original.

Usage: python3 scripts/merge_neighbor_units.py [--exact] <data root> <run> <new run> <series folder>
                                               <new series folder> <year>...

runs/<new run>/ is a copy of runs/<run>/ whose config/neighbors/ tables hold, at each bus:
  thermal    one unit per fuel and unit type, with a gas steam turbine counted as a combustion turbine: Pmax, Pmin and
             the ramp columns summed, the heat-rate columns and COST_1 weighted by Pmax. With --exact, one unit per
             fuel, fuel_price_column, HeatRateLM_1, HeatRateLM_0 and COST_1 instead, so that the merged units cost
             what their members did and the dispatch is unchanged
  wind       one unit (onshore and offshore together) and solar one unit (utility and distributed PV together): Pmax
             summed and the capacity factor weighted by Pmax
Every merged unit keeps its largest member's other columns (its UnitType or technology, used to report it).
  hydro      one unit, merged the same way
  storage    one unit: EndCap and EndEnergyCap summed (with --exact, storage is not merged)
<new series folder> gets neighbor_wind_<year>.csv, neighbor_solar_<year>.csv and neighbor_hydro_<year>.csv with the
merged units' capacity factors, from the files in <series folder>. Both folders are relative to the data root. List
the new series folder after the original in a batch spec's series (batch/examples/neighbor_merge_test.toml), so that
its files replace the original ones; with overlap_days, give the years before and after as well.
"""
import csv
import re
import shutil
import sys
from collections import defaultdict
from pathlib import Path

SUMMED = {"Pmax", "Pmin", "maxRampAgc", "maxRamp10", "maxRamp30", "maxRamp60"}
FUEL_LABEL = {"Natural Gas": "gas", "Coal": "coal", "Uranium": "nuclear", "Biomass": "biomass", "Hydrogen": "hydrogen"}
TYPE_LABEL = {"Combined Cycle": "cc", "Combustion Turbine": "ct", "Steam Turbine": "st", "Nuclear": ""}


def label(table, value):
    return table.get(value, re.sub(r"[^a-z0-9]+", "_", value.lower()).strip("_"))


def read(path):
    with open(path, newline="") as f:
        reader = csv.DictReader(f)
        return reader.fieldnames, list(reader)


def write(path, fields, rows):
    with open(path, "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)


def num(x):
    return format(x, ".10g")


def merge(rows, key, name, size, summed=(), weighted=()):
    """One row per key(row): the largest member's row (by `size`), with `summed` columns added up, `weighted` columns
    averaged with weights `size`, and Name from name(key). Returns the merged rows and each new name's members."""
    groups = defaultdict(list)
    for r in rows:
        groups[key(r)].append(r)
    merged, members = [], {}
    for k in sorted(groups):
        g = groups[k]
        w = [float(r[size]) for r in g]
        total = sum(w)
        out = dict(max(g, key=lambda r: float(r[size])))
        for c in summed:
            if c in out:
                out[c] = num(sum(float(r[c]) for r in g))
        for c in weighted:
            out[c] = num(sum(wi * float(r[c]) for wi, r in zip(w, g)) / total if total > 0
                         else sum(float(r[c]) for r in g) / len(g))
        out["Name"] = name(k)
        merged.append(out)
        members[out["Name"]] = [(r["Name"], wi) for r, wi in zip(g, w)]
    return merged, members


def merge_series(src, dst, members):
    """Write the merged units' capacity factors: each hour's members' factors weighted by their Pmax."""
    with open(src, newline="") as f:
        reader = csv.reader(f)
        header = next(reader)
        col = {h: i for i, h in enumerate(header)}
        missing = sorted({m for ms in members.values() for m, _ in ms} - col.keys())
        if missing:
            sys.exit(f"{src}: no series for {missing}")
        with open(dst, "w", newline="") as g:
            writer = csv.writer(g)
            writer.writerow([header[0]] + list(members))
            for row in reader:
                out = [row[0]]
                for ms in members.values():
                    total = sum(w for _, w in ms)
                    out.append(format(sum(w * float(row[col[m]]) for m, w in ms) / total, ".6f") if total > 0
                               else "0")
                writer.writerow(out)


def main(argv):
    exact = bool(argv) and argv[0] == "--exact"
    if exact:
        argv = argv[1:]
    if len(argv) < 6:
        sys.exit(__doc__)
    root, run, new_run, series_in, series_out = Path(argv[0]), argv[1], argv[2], argv[3], argv[4]
    years = argv[5:]
    src, dst = root / "runs" / run, root / "runs" / new_run
    if dst.exists():
        sys.exit(f"{dst} exists; remove it first")
    shutil.copytree(src, dst)
    nb = dst / "config" / "neighbors"

    # thermal: one unit per bus, fuel and unit type, or with --exact per bus, fuel and cost
    fields, th = read(nb / "thermal_config.csv")
    for r in th:
        if r["FuelType"] == "Natural Gas" and r["UnitType"] == "Steam Turbine":
            r["UnitType"] = "Combustion Turbine"
    weighted = [c for c in fields if c.startswith("HeatRate") or c in ("heat_rate", "COST_1")]

    if exact:
        def key(r):
            return (r["region"], int(r["bus_id"]), r["FuelType"], r["fuel_price_column"],
                    *(float(r[c]) for c in ("HeatRateLM_1", "HeatRateLM_0", "COST_1")))
    else:
        def key(r):
            return r["region"], int(r["bus_id"]), r["FuelType"], r["UnitType"]

    for k, g in _by(th, key).items():
        if len({r["fuel_price_column"] for r in g}) > 1:
            sys.exit(f"thermal units {k} have different fuel_price_column values")
    th, _ = merge(th, key,
                  lambda k: "_".join(p for p in (k[0], label(FUEL_LABEL, k[2]), label(TYPE_LABEL, k[3]), str(k[1]))
                                     if p),
                  "Pmax", summed=SUMMED, weighted=weighted)
    if exact:
        # named by the largest member's unit type and the heat rate, e.g. PJM_Rest_gas_cc_hr6p4_132
        for r in th:
            hr = format(float(r["HeatRateLM_1"]), "g").replace(".", "p")
            r["Name"] = "_".join(p for p in (r["region"], label(FUEL_LABEL, r["FuelType"]),
                                             label(TYPE_LABEL, r["UnitType"]), "hr" + hr, r["bus_id"]) if p)
        if len({r["Name"] for r in th}) < len(th):
            sys.exit("merged thermal units share a name")
    write(nb / "thermal_config.csv", fields, th)

    # wind and solar: one unit of each per bus
    fields, ren = read(nb / "renewable_config.csv")
    ren, ren_members = merge(ren, lambda r: (r["region"], int(r["bus_id"]), r["kind"]),
                             lambda k: f"{k[0]}_{k[2]}_{k[1]}", "Pmax", summed={"Pmax"})
    write(nb / "renewable_config.csv", fields, ren)

    # hydro: one unit per bus
    fields, hy = read(nb / "hydro_config.csv")
    hy, hy_members = merge(hy, lambda r: (r["region"], int(r["bus_id"])), lambda k: f"{k[0]}_hydro_{k[1]}", "Pmax",
                           summed={"Pmax"})
    for r in hy:
        r["plant"] = f"{r['region']} hydro"
    write(nb / "hydro_config.csv", fields, hy)

    # storage: one unit per bus
    if not exact and (nb / "storage_config.csv").exists():
        fields, st = read(nb / "storage_config.csv")
        st, _ = merge(st, lambda r: (r["region"], int(r["bus_id"])), lambda k: f"{k[0]}_storage_{k[1]}", "EndCap",
                      summed={"EndCap", "EndEnergyCap"})
        write(nb / "storage_config.csv", fields, st)
        print(f"storage: {len(st)} units")

    (root / series_out).mkdir(parents=True, exist_ok=True)
    kind = {r["Name"]: r["kind"] for r in ren}
    groups = {k: {n: m for n, m in ren_members.items() if kind[n] == k} for k in ("wind", "solar")}
    groups["hydro"] = hy_members
    for y in years:
        for k, members in groups.items():
            f = root / series_in / f"neighbor_{k}_{y}.csv"
            if not f.exists():
                print(f"{f} not found; skipped")
                continue
            merge_series(f, root / series_out / f.name, members)
    print(f"{dst}: thermal {len(th)} units, wind and solar {len(ren)}, hydro {len(hy)}")


def _by(rows, key):
    groups = defaultdict(list)
    for r in rows:
        groups[key(r)].append(r)
    return groups


if __name__ == "__main__":
    main(sys.argv[1:])
