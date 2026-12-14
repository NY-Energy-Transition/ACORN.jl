# ACORN's outputs

This document is the results schema, version 2. Each year's `timing.json` records the version in `schema_version`.
A change to the layout, a file's name or a column's name or meaning raises the version, and this document says what
changed.

## Layout

A run writes each simulated year to one folder:

```
<OUTPUT_DIR>/<year>/
```

`config.env` sets `OUTPUT_DIR` to `runs/<run>/output/<climate>`, so a run's results are in
`runs/<run>/output/<climate>/<year>/`. A batch job (`batch/`) writes to

```
<RESULTS_ROOT>/<batch>/<run>/<variant>/<climate>/<year>/
```

where `<batch>` is the batch spec's `name`, for example `current_policy` for the runs of GenX's Current Policy case.

PowerSimulations works in a staging folder beside the year's folder, `<OUTPUT_DIR>/.<year>.partial/`. When the run has
written every output, it moves them into `<OUTPUT_DIR>/<year>/`, replacing an earlier run of that year, and deletes the
staging folder with PowerSimulations' data store. A run that fails leaves the earlier results in place and the
staging folder for inspection. A run refuses to start if `<OUTPUT_DIR>/<year>/` exists, isn't empty and has no
`timing.json`, so that it never deletes a folder it didn't write.

Until version 1, results were in `runs/<run>/output/<year>/<run>_<year>/results/`, and PowerSimulations added `-2`,
`-3`, ... to `<run>_<year>` when a year was run again.

## Files

Times are the hours of ACORN's 2019 calendar, which every input series uses (`DateTime`, one row per simulated hour).
Power is in MW and energy in MWh unless a column's name says otherwise. NY zones are A to K; with `neighbors: "nodes"`,
the neighbor regions are ISONE, PJM and IESO.

| File | Written | One row per | Columns |
|---|---|---|---|
| `timing.json` | always | | `schema_version`, `run_name`, `climate_scenario`, `year`, steps, horizon and interval, solver and MIP gap, build, execute and solve seconds, `objective_total`, and the run's options |
| `status.json` | always | | `run_status`, PowerSimulations' final status |
| `simulation.log` | always | | PowerSimulations' log |
| `optimizer_stats.csv` | always | step | PowerSimulations' optimizer statistics: objective, termination status, solve time, MIP gap |
| `branches.csv` | always | branch | `branch`, `kind`, `from_bus`, `to_bus`, `from_zone`, `to_zone`, `rating_mw`, `hourly_rating`, `hours_at_limit` |
| `branch_flows.csv` | always | hour | `DateTime`, then one column per branch: flow from its from-bus to its to-bus |
| `zone_flows.csv` | always | hour | `DateTime`, then one column per joined pair of zones or regions, `<from>-><to>`: net flow from the first to the second |
| `ties.csv` | always | hour and Source | `DateTime`, `source`, `bus`, `zone`, `import_mw`, `export_mw`, `import_cap_mw`, `export_cap_mw` |
| `interfaces.csv` | always | hour and interface | `DateTime`, `interface`, `flow_mw`, `lb_mw`, `ub_mw`, `slack_up_mw`, `slack_down_mw` |
| `unserved_by_zone.csv` | always | hour | `DateTime`, one column per NY zone (then per neighbor region), `reference_bus_unserved_mw`, `reference_bus_excess_mw` |
| `unserved_by_bus.csv` | always | hour and shed unit, hours with shedding only | `DateTime`, `unit`, `bus`, `zone`, `shed_mw` |
| `unserved_summary.csv` | always | NY zone, and the reference-bus slack | `zone`, `unserved_mwh`, `hours`, `peak_mw`, `longest_run_h` |
| `unserved_summary_neighbors.csv` | `neighbors: "nodes"` | neighbor region | as `unserved_summary.csv` |
| `shed_units.csv` | `zonal_shedding` | shed unit | `unit`, `bus`, `zone`, `peak_load_mw` |
| `co2_by_unit.csv` | always | fossil or hydrogen unit | `unit`, `zone`, `fuel`, `generation_mwh`, `fuel_mmbtu`, `co2_t` |
| `co2_hourly_by_zone.csv` | always | hour | `DateTime`, then one column per zone: CO2 in tonnes |
| `curtailment_by_unit.csv` | always | unit | `unit`, `type`, `zone`, `bus`, `pmax_mw`, `available_mwh`, `dispatched_mwh`, `curtailed_mwh`, `hours_curtailed`, `curtailed_share` |
| `curtailment_hourly.csv` | always | hour, zone and type | `DateTime`, `zone`, `type`, `available_mw`, `dispatched_mw`, `curtailed_mw` |
| `curtailment_summary.csv` | always | zone and type | `zone`, `type`, `available_mwh`, `dispatched_mwh`, `curtailed_mwh`, `hours_curtailed`, `curtailed_share` |
| `hydro_energy_periods.csv` | `hydro_energy_periods` | large hydro unit and period | `unit`, `period`, `hours`, `energy_mwh`, `pmax_mw` |
| `neighbors.csv` | `neighbors: "nodes"` | hour and region | `DateTime`, `region`, `load_mw`, `thermal_mw`, `wind_mw`, `solar_mw`, `hydro_mw`, `storage_discharge_mw`, `storage_charge_mw`, `shed_mw`, `net_export_to_ny_mw` |
| `neighbor_ties.csv` | `neighbors: "nodes"` | hour and border branch or link | `DateTime`, `region`, `tie`, `kind`, `ext_bus`, `ny_bus`, `rating_mw`, `flow_to_ny_mw` |
| `ptdf.csv` | `price_duals` | branch | `branch`, then one column per bus number: the branch's PTDF |
| `interface_branches.csv` | `price_duals` | interface and branch | `interface`, `branch`, `direction` |

The docstrings of `export_network_flows` and `export_curtailment` (`src/post_process.jl`), `export_neighbors`
(`src/neighbors.jl`) and `write_price_inputs` (`src/network_options.jl`) define each column.

PowerSimulations' own tables (its variables, auxiliary variables, parameters, duals and expressions) are in one NetCDF
file, `results.nc`. Each table is one (time × component) array named `<key>_UC`, where `<key>` is PowerSimulations' name
for the table, such as `ActivePowerVariable__ThermalStandard`, with characters other than letters, digits and
underscores replaced by `_`. The array's components (units, branches or buses) are the coordinate `<array>_component`,
and its attributes `key` and `kind` give PowerSimulations' key and the kind of table. A component without a value in an
hour is NaN. A table that has no rows, or more columns than a time and a component, is written as `<key>_UC.csv`
instead. The file's attributes give `schema_version`, `run_name` and `year`. In Python:

```python
import xarray as xr
ds = xr.open_dataset("results.nc")
ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()        # time x component
```

`scripts/psi_tables.py` reads a table in the long form PowerSimulations exports (`DateTime`, `name`, `value`), from
`results.nc` or from the CSV files of version 1. In Julia, `NCDataset("results.nc")` reads the file and
`ds["ActivePowerVariable__ThermalStandard_UC"][:, :]` an array, with NCDatasets' dimensions reversed (component × time).

In version 1, PowerSimulations' tables were CSV files, `<key>_UC.csv`, each with the columns `DateTime`, `name` and
`value`, and a batch job packed them into `results.nc`.

A batch job's folder also holds `job.json`, `log.txt.gz`, and `DONE` or `FAILED` (`batch/README.md`). The job gzips CSV
files larger than 5 MB, and with `PACK_FLOAT32=1` stores `results.nc`'s tables as float32.
