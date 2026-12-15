"""Read PowerSimulations' tables from an ACORN results folder (docs/outputs.md).

With "results_detail": "full", ACORN writes them to results.nc, one (time x component) array per table, named after
PowerSimulations' key with the stage appended (ActivePowerVariable__ThermalStandard_UC); a table with no rows, or in
another form, is <key>_UC.csv beside it. Results written before schema version 2 have every table as a long CSV,
<key>_UC.csv, which batch/pack_results.py packs into results.nc. read_table reads all of these. A run with the default
"results_detail", "zonal", writes no tables, and read_table returns None.
"""
import fnmatch
import re
from pathlib import Path

import pandas as pd
import xarray as xr


def _array_name(key, stage):
    return re.sub(r"[^A-Za-z0-9_]", "_", f"{key}_{stage}")


def read_table(results, key, stage="UC"):
    """Table `key` in long form (DateTime, name, value), or None if the folder has neither its array nor its CSV."""
    results = Path(results)
    nc = results / "results.nc"
    if nc.exists():
        with xr.open_dataset(nc) as ds:
            name = _array_name(key, stage)
            wide = ds[name].to_pandas() if name in ds else None
        if wide is not None:
            wide.index.name, wide.columns.name = "DateTime", "name"
            return wide.stack().dropna().rename("value").reset_index()
    f = results / f"{key}_{stage}.csv"
    return pd.read_csv(f, parse_dates=["DateTime"]) if f.exists() else None


def table_keys(results, pattern, stage="UC"):
    """Keys of the tables whose key matches the glob `pattern`, such as "ActivePowerReserveVariable__*"."""
    results = Path(results)
    keys = {f.name.removesuffix(f"_{stage}.csv") for f in results.glob(f"*_{stage}.csv")}
    nc = results / "results.nc"
    if nc.exists():
        with xr.open_dataset(nc) as ds:
            keys |= {v.attrs.get("key") or v.attrs.get("source_file", "").removesuffix(f"_{stage}.csv")
                     for v in ds.data_vars.values() if v.ndim == 2}
    return sorted(k for k in keys if fnmatch.fnmatchcase(k, pattern))
