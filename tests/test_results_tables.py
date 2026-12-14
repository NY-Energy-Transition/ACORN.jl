"""Tests for reading and packing PowerSimulations' tables: scripts/psi_tables.py and batch/pack_results.py."""
import importlib.util
import sys
from pathlib import Path

import numpy as np
import pandas as pd
import pytest
import xarray as xr

ROOT = Path(__file__).resolve().parents[1]


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[path.stem] = mod
    spec.loader.exec_module(mod)
    return mod


psi_tables = load(ROOT / "scripts" / "psi_tables.py")
pack_results = load(ROOT / "batch" / "pack_results.py")

TIMES = pd.date_range("2019-01-01", periods=3, freq="h")
TABLES = {
    "ActivePowerVariable__ThermalStandard": pd.DataFrame(
        {"DateTime": np.repeat(TIMES, 2), "name": ["gas_a", "gas_b"] * 3, "value": [1.0, 2.0, 3.0, 4.0, 5.0, 6.5]}),
    "ActivePowerReserveVariable__VariableReserve__Spin": pd.DataFrame(
        {"DateTime": TIMES, "name": ["gas_a"] * 3, "value": [0.5, 0.25, 0.0]}),
}


def write_v1(folder):
    """A version-1 results folder: one long CSV per table, and one of ACORN's own files."""
    folder.mkdir()
    for key, df in TABLES.items():
        df.to_csv(folder / f"{key}_UC.csv", index=False)
    pd.DataFrame({"zone": ["A"], "unserved_mwh": [0.0]}).to_csv(folder / "unserved_summary.csv", index=False)
    return folder


def long_sorted(df):
    return df.assign(DateTime=pd.to_datetime(df.DateTime).astype("datetime64[ns]"), name=df.name.astype(str)) \
             .sort_values(["DateTime", "name"]).reset_index(drop=True)[["DateTime", "name", "value"]]


def test_read_table_from_csv_and_packed_file(tmp_path):
    v1 = write_v1(tmp_path / "v1")
    out = tmp_path / "packed"
    stats = pack_results.pack(v1, out)
    assert stats["tables"] == 2 and (out / "results.nc").exists() and (out / "unserved_summary.csv").exists()
    for folder in (v1, out):
        for key, df in TABLES.items():
            pd.testing.assert_frame_equal(long_sorted(psi_tables.read_table(folder, key)), long_sorted(df))
        assert psi_tables.read_table(folder, "FuelCostParameter__ThermalStandard") is None
        assert psi_tables.table_keys(folder, "ActivePowerReserveVariable__*") == \
            ["ActivePowerReserveVariable__VariableReserve__Spin"]


def test_pack_copies_or_recasts_results_nc(tmp_path):
    v1 = write_v1(tmp_path / "v1")
    v2 = tmp_path / "v2"                    # a version-2 folder: results.nc as ACORN writes it, no table CSVs
    pack_results.pack(v1, v2)
    copied = pack_results.pack(v2, tmp_path / "copied")
    assert copied["tables"] == 2 and copied["table_csv_mb"] == 0.0
    assert (tmp_path / "copied" / "results.nc").read_bytes() == (v2 / "results.nc").read_bytes()
    pack_results.pack(v2, tmp_path / "f32", float32=True)
    with xr.open_dataset(tmp_path / "f32" / "results.nc") as ds:
        a = ds["ActivePowerVariable__ThermalStandard_UC"]
        assert a.dtype == np.float32 and float(a.sel(time=TIMES[2]).values[1]) == 6.5


def test_version2_folder_with_a_table_as_csv(tmp_path):
    """ACORN writes a table with no rows as <key>_UC.csv beside results.nc; reading and packing must accept it."""
    v1 = write_v1(tmp_path / "v1")
    v2 = tmp_path / "v2"
    pack_results.pack(v1, v2)
    pd.DataFrame(columns=["DateTime", "name", "value"]).to_csv(v2 / "ActivePowerVariable__HydroDispatch_UC.csv",
                                                                index=False)
    t = psi_tables.read_table(v2, "ActivePowerVariable__HydroDispatch")
    assert t is not None and len(t) == 0 and list(t.columns) == ["DateTime", "name", "value"]
    assert psi_tables.table_keys(v2, "ActivePowerVariable__*") == \
        ["ActivePowerVariable__HydroDispatch", "ActivePowerVariable__ThermalStandard"]
    stats = pack_results.pack(v2, tmp_path / "out")
    assert stats["tables"] == 2 and (tmp_path / "out" / "ActivePowerVariable__HydroDispatch_UC.csv").exists()
    assert (tmp_path / "out" / "results.nc").read_bytes() == (v2 / "results.nc").read_bytes()


def test_zonal_only_folder(tmp_path, capsys):
    """With results_detail "zonal" (schema version 3) a folder has zonal.nc and no tables: packing copies the files
    and writes no results.nc, and read_table finds nothing."""
    v3 = tmp_path / "v3"
    v3.mkdir()
    xr.Dataset({"generation_mw": (("time", "zone"), np.ones((3, 2)))},
               coords={"time": TIMES, "zone": ["A", "B"]}).to_netcdf(v3 / "zonal.nc")
    pd.DataFrame({"unit": ["gas_a"], "type": ["gas_cc"], "generation_mwh": [3.0]}).to_csv(v3 / "unit_summary.csv",
                                                                                         index=False)
    out = tmp_path / "out"
    pack_results.main([str(v3), str(out)])
    assert "no PowerSimulations tables" in capsys.readouterr().out
    assert not (out / "results.nc").exists()
    assert (out / "zonal.nc").read_bytes() == (v3 / "zonal.nc").read_bytes()
    assert (out / "unit_summary.csv").exists()
    assert psi_tables.read_table(v3, "ActivePowerVariable__ThermalStandard") is None
    assert psi_tables.table_keys(v3, "ActivePowerVariable__*") == []
