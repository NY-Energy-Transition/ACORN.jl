"""Read PowerSimulations' tables from an ACORN results folder (docs/outputs.md).

ACORN writes them to results.nc, one (time x component) array per table, named after PowerSimulations' key with the
stage appended (ActivePowerVariable__ThermalStandard_UC). Results written before schema version 2 have them as long
CSVs, <key>_UC.csv, or .csv.gz after batch/pack_results.py; read_table reads either.
"""
import fnmatch
import re
from pathlib import Path

import pandas as pd
import xarray as xr


def _array_name(key, stage):
    return re.sub(r"[^A-Za-z0-9_]", "_", f"{key}_{stage}")


def read_table(results, key, stage="UC"):
    """Table `key` in long form (DateTime, name, value), or None if the run didn't write it."""
    results = Path(results)
    nc = results / "results.nc"
    if nc.exists():
        with xr.open_dataset(nc) as ds:
            name = _array_name(key, stage)
            if name not in ds:
                return None
            wide = ds[name].to_pandas()
        wide.index.name, wide.columns.name = "DateTime", "name"
        return wide.stack().dropna().rename("value").reset_index()
    for f in (results / f"{key}_{stage}.csv", results / f"{key}_{stage}.csv.gz"):
        if f.exists():
            return pd.read_csv(f, parse_dates=["DateTime"])
    return None


def table_keys(results, pattern, stage="UC"):
    """Keys of the tables whose key matches the glob `pattern`, such as "ActivePowerReserveVariable__*"."""
    results = Path(results)
    nc = results / "results.nc"
    if nc.exists():
        with xr.open_dataset(nc) as ds:
            keys = [v.attrs.get("key") or v.attrs.get("source_file", "").removesuffix(f"_{stage}.csv")
                    for v in ds.data_vars.values() if v.ndim == 2]
    else:
        keys = [re.sub(rf"_{stage}\.csv(\.gz)?$", "", f.name) for f in results.glob(f"*_{stage}.csv*")]
    return sorted(k for k in keys if fnmatch.fnmatchcase(k, pattern))
