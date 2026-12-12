"""Tests for preprocessing.weather.tgw on small files laid out as TGW's (run: uv run --with pytest pytest tests)."""
import numpy as np
import pandas as pd
import pytest
import xarray as xr

from preprocessing.weather.tgw import TGW

T0 = pd.Timestamp("1982-01-01")
NY, NX = 2, 3
# start dates of the files: each runs from 01:00 on its start date to 00:00 on the next file's, as TGW's weekly files
STARTS = ["1982-01-01", "1982-12-24", "1983-01-01", "1983-07-01", "1984-01-01"]


def write_file(path, first, last):
    """One file with hours first..last: T2 is 273.15 K + (hours since 1982) / 1000 + the cell's flat index, U10 3 and
    V10 4 m/s, SWDOWN the hour of day."""
    time = pd.date_range(first, last, freq="h")
    hours = ((time - T0) / pd.Timedelta(hours=1)).to_numpy()
    cell = np.arange(NY * NX, dtype=float).reshape(NY, NX)
    t2 = 273.15 + hours[:, None, None] / 1000 + cell
    shape = (len(time), NY, NX)
    times = np.frombuffer("".join(t.strftime("%Y-%m-%d_%H:%M:%S") for t in time).encode(), dtype="S1")
    lat, lon = np.meshgrid(np.arange(NY) + 40.0, np.arange(NX) - 75.0, indexing="ij")
    dims = ("Time", "south_north", "west_east")
    xr.Dataset({
        "Times": (("Time", "DateStrLen"), times.reshape(len(time), 19)),
        "T2": (dims, t2), "U10": (dims, np.full(shape, 3.0)), "V10": (dims, np.full(shape, 4.0)),
        "SWDOWN": (dims, np.broadcast_to(time.hour.to_numpy()[:, None, None], shape).astype(float)),
        "XLAT": (dims, np.broadcast_to(lat, shape)), "XLONG": (dims, np.broadcast_to(lon, shape)),
    }).to_netcdf(path)


@pytest.fixture(scope="module")
def tgw(tmp_path_factory):
    root = tmp_path_factory.mktemp("tgw")
    hourly = root / "historical_1982_1983" / "hourly"
    hourly.mkdir(parents=True)
    for a, b in zip(STARTS[:-1], STARTS[1:]):
        write_file(hourly / f"tgw_wrf_historical_hourly_{a}_01_00_00.nc", pd.Timestamp(a) + pd.Timedelta(hours=1),
                   pd.Timestamp(b))
    return TGW(root, "historical_1982_1983")


def test_year_reads_midnight_from_last_file_of_year_before(tgw):
    w = tgw.read(1983, np.array([0, 4]))
    assert len(w.time) == 8760 and w.time[0] == pd.Timestamp("1983-01-01 00:00")
    hours = ((w.time - T0) / pd.Timedelta(hours=1)).to_numpy()
    np.testing.assert_allclose(w.t_air_c, hours[:, None] / 1000 + [0, 4], atol=1e-9)
    np.testing.assert_allclose(w.wind_ms, 5.0)
    np.testing.assert_allclose(w.ghi_wm2[:, 0], w.time.hour)


def test_first_year_of_experiment_takes_first_hour_from_one_am(tgw):
    with pytest.warns(UserWarning, match="first hour"):
        w = tgw.read(1982, np.array([5]))
    assert len(w.time) == 8760 and w.time[0] == pd.Timestamp("1982-01-01 00:00")
    assert w.t_air_c[0, 0] == w.t_air_c[1, 0]
    np.testing.assert_allclose(w.t_air_c[1:, 0], np.arange(1, 8760) / 1000 + 5, atol=1e-9)


def test_year_files(tgw):
    names = [p.rsplit("_hourly_", 1)[1][:10] for p in tgw.year_files(1983)]
    assert names == ["1982-12-24", "1983-01-01", "1983-07-01"]
    assert [p.rsplit("_hourly_", 1)[1][:10] for p in tgw.year_files(1982)] == ["1982-01-01", "1982-12-24"]
