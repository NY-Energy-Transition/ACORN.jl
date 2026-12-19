"""Yearly totals side by side for several sienna_ny results folders.

Usage: uv run python scripts/compare_runs.py label=<results dir> [label=<results dir> ...]

Rows: the number of steps, the objective summed over steps (each step's objective covers its whole horizon, so with a
48 h horizon and a 24 h interval every hour is counted about twice), run time, steps not solved to optimality, shedding
by zone, New York's hydrogen generation by zone (co2_by_unit.csv, the units whose type in unit_summary.csv is hydrogen)
and its peak (zonal.nc, or for results written before schema version 3, the ThermalStandard units in results.nc whose
names start with Hydrogen_), gas generation (New York's gas units, whichever fuel they burn), fossil CO2 and, for
results with biogenic CO2 (schema version 5), biogenic CO2, imports and exports in total, imports per Source that
imports, and the share curtailed by type. For a run with neighbors "nodes", the imports and exports include each
region's hourly net flow into New York from neighbors.csv, and a row per region that imports; for PJM_East and PJM_Rest,
a "PJM" row also gives the imports in their summed hourly net flow, which can be compared with the PJM row of a run from
before PJM was split.
"""
import json
import sys
from pathlib import Path

import pandas as pd
import xarray as xr

from psi_tables import read_table


def hydrogen_peak(R):
    """New York's largest hourly hydrogen generation (MW), or None if the folder has neither zonal.nc nor the table."""
    if (R / "zonal.nc").exists():
        with xr.open_dataset(R / "zonal.nc") as ds:
            ny = ds.zone.values[ds.zone_in_new_york.values == 1]
            return float(ds.generation_mw.sel(type="hydrogen", zone=ny).sum("zone").max())
    th = read_table(R, "ActivePowerVariable__ThermalStandard")
    if th is None:
        return None
    return th[th.name.str.startswith("Hydrogen_")].groupby("DateTime").value.sum().max()


def summary(R):
    r = {}
    t = json.loads((R / "timing.json").read_text())
    r["steps"] = t["steps"]
    r["objective (summed over steps), $M"] = t["objective_total"] / 1e6
    r["execute, min"] = t["execute_seconds"] / 60
    st = pd.read_csv(R / "optimizer_stats.csv")
    term = [c for c in st.columns if "termination" in c.lower()]
    if term:                    # MOI TerminationStatusCode as an integer; 1 = OPTIMAL
        s = st[term[0]].astype(str).str.strip()
        r["steps not optimal"] = int((~s.isin(["1", "OPTIMAL"])).sum())
    u = pd.read_csv(R / "unserved_summary.csv").set_index("zone")
    r["shed, MWh"] = u.unserved_mwh.sum()
    for z in u.index[u.unserved_mwh > 0]:
        r[f"shed {z}, MWh / h / peak MW"] = f"{u.unserved_mwh[z]:.0f} / {u.hours[z]} / {u.peak_mw[z]:.0f}"
    co2 = pd.read_csv(R / "co2_by_unit.csv")
    # The hydrogen units by their type, whatever they burn: with hydrogen_fuel "rng" their fuel is rng, as is that of
    # New York's gas units with ny_gas_fuel "rng"
    if (R / "unit_summary.csv").exists():
        co2 = co2.merge(pd.read_csv(R / "unit_summary.csv", usecols=["unit", "type"]), on="unit", how="left")
    else:       # results before schema version 3, which have no rng
        co2["type"] = co2.fuel.where(co2.fuel == "hydrogen", "")
    h2 = co2[co2.type == "hydrogen"]
    r["hydrogen, GWh"] = h2.generation_mwh.sum() / 1e3
    for z, g in h2.groupby("zone"):
        r[f"hydrogen {z}, GWh"] = g.generation_mwh.sum() / 1e3
    r["hydrogen peak, MW"] = hydrogen_peak(R)
    gas = co2.fuel.isin(["Natural Gas", "NG", "rng"]) & (co2.type != "hydrogen")
    r["gas, GWh"] = co2[gas].generation_mwh.sum() / 1e3
    r["fossil CO2, Mt"] = co2.co2_t.sum() / 1e6
    if "co2_biogenic_t" in co2:
        r["biogenic CO2, Mt"] = co2.co2_biogenic_t.sum() / 1e6
    ties = pd.read_csv(R / "ties.csv")
    r["imports, GWh"] = ties.import_mw.sum() / 1e3
    r["exports, GWh"] = ties.export_mw.sum() / 1e3
    for s, x in ties.groupby("source"):
        if x.import_mw.sum() > 0:
            r[f"{s.removeprefix('Source_')} import, GWh"] = x.import_mw.sum() / 1e3
    if (R / "neighbors.csv").exists():        # neighbors "nodes": ties.csv lists the HQ Sources only
        nb = pd.read_csv(R / "neighbors.csv")
        net = nb.net_export_to_ny_mw
        r["imports, GWh"] += net.clip(lower=0).sum() / 1e3
        r["exports, GWh"] += (-net).clip(lower=0).sum() / 1e3
        for g, x in nb.groupby("region"):
            if x.net_export_to_ny_mw.clip(lower=0).sum() > 0:
                r[f"{g} import (hourly net), GWh"] = x.net_export_to_ny_mw.clip(lower=0).sum() / 1e3
        pjm = nb[nb.region.isin(["PJM_East", "PJM_Rest"])].groupby("DateTime").net_export_to_ny_mw.sum()
        if pjm.clip(lower=0).sum() > 0:
            r["PJM import (hourly net), GWh"] = pjm.clip(lower=0).sum() / 1e3
    c = pd.read_csv(R / "curtailment_summary.csv").groupby("type")[["available_mwh", "curtailed_mwh"]].sum()
    for k in c.index:
        r[f"curtailed {k}, %"] = 100 * c.curtailed_mwh[k] / c.available_mwh[k]
    return r


def main(argv):
    runs = dict(a.split("=", 1) for a in argv)
    out = pd.DataFrame({label: summary(Path(path)) for label, path in runs.items()})
    with pd.option_context("display.float_format", "{:,.1f}".format, "display.width", 200):
        print(out.to_string())


if __name__ == "__main__":
    main(sys.argv[1:])
