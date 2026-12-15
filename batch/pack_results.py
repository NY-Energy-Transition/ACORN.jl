# /// script
# requires-python = ">=3.11"
# dependencies = ["pandas>=2.2", "xarray>=2024.1", "netCDF4>=1.7"]
# ///
"""Pack an ACORN results folder for storage: PowerSimulations' tables in one NetCDF file, the rest kept as CSV.

Usage: python batch/pack_results.py <results dir> <out dir> [--float32] [--gzip-over-mb 5]

With "results_detail": "full", ACORN writes PowerSimulations' variables, auxiliary variables, parameters, duals and
expressions to results.nc (docs/outputs.md), compressed losslessly with zlib and the shuffle filter. This copies it, or
with --float32 rewrites its tables as float32, which keeps about 7 significant digits. A table ACORN wrote as CSV beside
it (one with no rows, or in another form) is copied like the other files. With the default, "zonal", there is no
results.nc, and zonal.nc is copied like the other files.

Results written before version 2 have each table as a long CSV (DateTime, name, value): 738 MB of the 791 MB that a full
year of a 2040 portfolio (about 240 generating and storage units) wrote. This packs those tables into results.nc with
the array names, coordinates and compression that ACORN uses. Each table becomes one array, named after the CSV's stem
with characters other than letters, digits and underscores replaced by "_", with dimensions (time, <name>_component) and
the original file name in its "source_file" attribute. The year's 738 MB of tables pack into 37 MB, or 18 MB with
--float32.

Every other file (ACORN's own outputs, zonal.nc, optimizer_stats.csv, timing.json, status.json) is copied as it is, and
CSVs larger than --gzip-over-mb are gzipped (pandas reads .csv.gz directly). Subfolders are skipped.

Read back with xarray:
    ds = xarray.open_dataset("results.nc")
    ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()      # time x component
"""
import argparse
import gzip
import re
import shutil
from pathlib import Path

import numpy as np
import pandas as pd
import xarray as xr

LONG_HEADER = "DateTime,name,value"


def is_psi_table(path):
    with open(path) as f:
        return f.readline().strip() == LONG_HEADER


def var_name(stem):
    return re.sub(r"[^A-Za-z0-9_]", "_", stem)


def wide(path):
    df = pd.read_csv(path)
    w = df.pivot(index="DateTime", columns="name", values="value")      # raises if a (time, name) pair repeats
    w.index = pd.to_datetime(w.index)
    return w.sort_index()


def copy_nc(src, nc, float32):
    """Copy ACORN's results.nc, or rewrite it with its float64 tables as float32. Returns the number of tables."""
    with xr.open_dataset(src) as ds:
        tables = [k for k, v in ds.data_vars.items() if v.ndim == 2 and v.dims[0] == "time"]
        if float32:
            ds = ds.load()
            encoding = {k: dict(zlib=True, complevel=4, shuffle=True) for k in tables}
            for k in tables:
                ds[k] = ds[k].astype(np.float32)
            ds.attrs["float_storage"] = "float32"
            ds.to_netcdf(nc, engine="netcdf4", encoding=encoding)
    if not float32:
        shutil.copy2(src, nc)
    return len(tables)


def pack(results, out, float32=False, gzip_over_mb=5.0):
    results, out = Path(results), Path(out)
    out.mkdir(parents=True, exist_ok=True)
    data, encoding, raw_bytes, kept = {}, {}, 0, []
    src_nc = results / "results.nc"
    for path in sorted(results.iterdir()):
        if path == src_nc:
            continue
        if path.suffix == ".csv" and not src_nc.exists() and is_psi_table(path):
            w = wide(path)
            name = var_name(path.stem)
            if name in data:
                raise ValueError(f"two tables map to the variable name {name}")
            comp = f"{name}_component"
            values = w.to_numpy(dtype=np.float32 if float32 else np.float64)
            data[name] = xr.Variable(("time", comp), values, attrs={"source_file": path.name})
            data[comp] = xr.Variable((comp,), w.columns.astype(str).to_numpy())
            data.setdefault("time", xr.Variable(("time",), w.index.to_numpy()))
            if len(data["time"]) != len(w.index) or not (data["time"].values == w.index.to_numpy()).all():
                raise ValueError(f"{path.name} has different hours from the other tables")
            encoding[name] = dict(zlib=True, complevel=4, shuffle=True)
            raw_bytes += path.stat().st_size
        elif path.is_file():
            size_mb = path.stat().st_size / 1e6
            if path.suffix == ".csv" and size_mb > gzip_over_mb:
                with open(path, "rb") as f, gzip.open(out / (path.name + ".gz"), "wb", compresslevel=6) as g:
                    shutil.copyfileobj(f, g)
            else:
                shutil.copy2(path, out / path.name)
            kept.append(path.name)
    nc = out / "results.nc"
    if src_nc.exists():
        n = copy_nc(src_nc, nc, float32)
        return dict(tables=n, table_csv_mb=0.0, netcdf_mb=nc.stat().st_size / 1e6, other_files=len(kept))
    if data:
        ds = xr.Dataset({k: v for k, v in data.items() if k != "time"}, coords={"time": data["time"]})
        ds.attrs["float_storage"] = "float32" if float32 else "float64 (lossless)"
        ds.to_netcdf(nc, engine="netcdf4", encoding=encoding)
    packed = nc.stat().st_size if data else 0
    return dict(tables=sum(1 for k in data if not k.endswith("_component") and k != "time"),
                table_csv_mb=raw_bytes / 1e6, netcdf_mb=packed / 1e6, other_files=len(kept))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("results")
    ap.add_argument("out")
    ap.add_argument("--float32", action="store_true", help="store PowerSimulations tables as float32")
    ap.add_argument("--gzip-over-mb", type=float, default=5.0, help="gzip other CSVs larger than this (default 5)")
    a = ap.parse_args(argv)
    s = pack(a.results, a.out, a.float32, a.gzip_over_mb)
    if s["tables"] == 0:
        print(f"no PowerSimulations tables (as with results_detail \"zonal\"); {s['other_files']} files copied")
        return
    source = f"{s['table_csv_mb']:.0f} MB of CSV" if s["table_csv_mb"] else "ACORN's results.nc"
    print(f"{s['tables']} PowerSimulations tables, {source} -> results.nc {s['netcdf_mb']:.1f} MB; "
          f"{s['other_files']} other files copied")


if __name__ == "__main__":
    main()
