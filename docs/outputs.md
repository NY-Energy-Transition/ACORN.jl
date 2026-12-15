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

where `<batch>` is the batch spec's `name`: `test_run_options` for `batch/examples/test_run.toml`, or a name such as
`current_policy` for a batch of GenX's Current Policy portfolios.

PowerSimulations works in a staging folder beside the year's folder, `<OUTPUT_DIR>/.<year>.partial/`. When the run has
written every output, it moves them into `<OUTPUT_DIR>/<year>/`, replacing an earlier run of that year, and deletes the
staging folder with PowerSimulations' data store. A run that fails leaves the earlier results in place and the staging
folder for inspection. A run stops with an error before building the system if `<OUTPUT_DIR>/<year>/` exists, isn't
empty and has no `timing.json`, so that it never deletes a folder it didn't write.

## Files

Times are 2019 timestamps whatever the simulated year (`DateTime`, one row per simulated hour), since ACORN labels every
input series with 2019 timestamps. Power is in MW and energy in MWh unless a column's name says otherwise. NY zones are
A to K; with `neighbors: "nodes"`, the neighbor regions are ISONE, PJM_East, PJM_Rest and IESO.

| File | Written | One row per | Columns |
|---|---|---|---|
| `timing.json` | always | | `schema_version`, `run_name`, `climate_scenario`, `year`, steps, horizon and interval, solver and MIP gap, build, execute and solve seconds, `objective_total`, `flexible_demand_shifted_mwh` (by component, the energy flexible demand moved out of its hour, earlier or later), `peak_memory_gb` (the Julia process's peak resident memory, `Sys.maxrss()`, in GB of 2^30 bytes; results written before it was added lack it), `stage_seconds` and `stage_peak_memory_gb` (for `packages`, `system`, `build`, `execute` and `post_process`: each stage's own seconds, the first starting at the script's first line, and the process's peak memory up to the stage's end), `julia_threads`, `solver_package_version` (HiGHS.jl's or Gurobi.jl's), and the run's options, including `warm_start`, `branch_flow_limits`, `branch_formulation` (`StaticBranch` or `StaticBranchUnbounded`), `threads` and `time_limit`; results written before these fields and options were added lack them |
| `status.json` | always | | `run_status`, PowerSimulations' final status |
| `simulation.log` | always | | PowerSimulations' log |
| `optimizer_stats.csv` | always | step | PowerSimulations' optimizer statistics: objective, termination status, solve time, MIP gap |
| `branches.csv` | always | branch | `branch`, `kind`, `from_bus`, `to_bus`, `from_zone`, `to_zone`, `rating_mw`, `hourly_rating`, `hours_at_limit` |
| `branch_flows.csv` | always | hour | `DateTime`, then one column per branch: flow from its from-bus to its to-bus |
| `zone_flows.csv` | always | hour | `DateTime`, then one column per pair of zones or regions that a branch or link connects, `<from>-><to>`: net flow from the first to the second |
| `ties.csv` | always | hour and `Source` | `DateTime`, `source`, `bus`, `zone`, `import_mw`, `export_mw`, `import_cap_mw`, `export_cap_mw` |
| `interfaces.csv` | always | hour and interface | `DateTime`, `interface`, `flow_mw`, `lb_mw`, `ub_mw`, `slack_up_mw`, `slack_down_mw` |
| `unserved_by_zone.csv` | always | hour | `DateTime`, one column per NY zone (then per neighbor region), `reference_bus_unserved_mw`, `reference_bus_excess_mw` |
| `unserved_by_bus.csv` | always | hour and shed unit, hours with shedding only | `DateTime`, `unit`, `bus`, `zone`, `shed_mw` |
| `unserved_summary.csv` | always | NY zone, plus one row for the reference-bus slack | `zone`, `unserved_mwh`, `hours`, `peak_mw`, `longest_run_h` |
| `unserved_summary_neighbors.csv` | `neighbors: "nodes"` | neighbor region | as `unserved_summary.csv` |
| `shed_units.csv` | `zonal_shedding` | shed unit | `unit`, `bus`, `zone`, `peak_load_mw` |
| `co2_by_unit.csv` | always | fossil or hydrogen unit | `unit`, `zone`, `fuel`, `generation_mwh`, `fuel_mmbtu`, `co2_t` |
| `co2_hourly_by_zone.csv` | always | hour | `DateTime`, then one column per zone: CO2 in tonnes |
| `curtailment_by_unit.csv` | always | unit | `unit`, `type`, `zone`, `bus`, `pmax_mw`, `available_mwh`, `dispatched_mwh`, `curtailed_mwh`, `hours_curtailed`, `curtailed_share` |
| `curtailment_hourly.csv` | always | hour, zone and type | `DateTime`, `zone`, `type`, `available_mw`, `dispatched_mw`, `curtailed_mw` |
| `curtailment_summary.csv` | always | zone and type | `zone`, `type`, `available_mwh`, `dispatched_mwh`, `curtailed_mwh`, `hours_curtailed`, `curtailed_share` |
| `hydro_energy_periods.csv` | `hydro_energy_periods` | large hydro unit and period | `unit`, `period`, `hours`, `energy_mwh`, `pmax_mw` |
| `flexible_demand.csv` | `flexible_demand` with a fraction above 0 (the default) | flexible demand device (load bus and component) | `device`, `component`, `bus`, `zone`, `capacity_mw`, `fraction`, `max_advance_hours`, `max_delay_hours`, `deferred_mwh`, `added_mwh`, `backlog_end_mwh` |
| `neighbors.csv` | `neighbors: "nodes"` | hour and region | `DateTime`, `region`, `load_mw`, `thermal_mw`, `wind_mw`, `solar_mw`, `hydro_mw`, `storage_discharge_mw`, `storage_charge_mw`, `shed_mw`, `net_export_to_ny_mw`, `net_export_to_neighbors_mw` (PJM_East's flow to PJM_Rest, and its negative for PJM_Rest) |
| `neighbor_ties.csv` | `neighbors: "nodes"` | hour and border branch or link | `DateTime`, `region`, `tie`, `kind`, `ext_bus`, `ny_bus`, `rating_mw`, `flow_to_ny_mw` |
| `ptdf.csv` | `price_duals` | branch | `branch`, then one column per bus number: the branch's PTDF |
| `interface_branches.csv` | `price_duals` | interface and branch | `interface`, `branch`, `direction` |

The docstrings of `export_network_flows` and `export_curtailment` (`src/post_process.jl`), `export_neighbors`
(`src/neighbors.jl`), `write_price_inputs` (`src/network_options.jl`) and `export_flexible_demand`
(`src/flexible_demand.jl`) define each column.

PowerSimulations' own tables (its variables, auxiliary variables, parameters, duals and expressions) are in one NetCDF
file, `results.nc`. Each table is one (time × component) array named `<key>_UC`, where `<key>` is PowerSimulations' name
for the table, such as `ActivePowerVariable__ThermalStandard`. Characters in the name other than letters, digits and
underscores become `_`. The array's components (units, branches or buses) are its coordinate `<name>_component`, and the
array's attributes `key` and `kind` give PowerSimulations' key and the kind of table (`variable`, `aux_variable`,
`parameter`, `dual` or `expression`). A component without a value in an hour is NaN. A table with no rows, or with
columns other than `DateTime`, `name` and `value`, is written as `<key>_UC.csv` instead. The file's attributes give
`schema_version`, `run_name` and `year`. In Python, xarray reads each array as a (time × component) table:

```python
import xarray as xr
ds = xr.open_dataset("results.nc")
ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()        # time x component
```

With flexible demand on, `results.nc` also holds five arrays whose components are the flexible demand devices,
`flex_<component>_<bus>` (`src/flexible_demand.jl` gives the formulation):

| Array | Unit | Value in each hour |
|---|---|---|
| `FlexLoadDeferred__ShiftablePowerLoad_UC` | MW | load taken out of the hour (served later, or already served earlier), d_t |
| `FlexLoadAdded__ShiftablePowerLoad_UC` | MW | load added in the hour, r_t |
| `FlexLoadBacklog__ShiftablePowerLoad_UC` | MWh | backlog at the end of the hour, s_t: positive is load owed, negative is load served early |
| `ActivePowerTimeSeriesParameter__ShiftablePowerLoad_UC` | MW | the device's flexible profile, f_t, the most it can take out of the hour |
| `FlexBusLoadParameter__ShiftablePowerLoad_UC` | MW | the bus's load before shifting (net of distributed PV and small hydro, at least 0), L_t |

A bus's load after shifting is L_t minus the sum of its devices' d_t plus the sum of their r_t.

`scripts/psi_tables.py` reads a table in the long form PowerSimulations exports (`DateTime`, `name`, `value`), from
`results.nc`, from a `<key>_UC.csv` beside it, or from the CSV files of version 1. In Julia,
`ds = NCDataset("results.nc")` opens the file and `ds["ActivePowerVariable__ThermalStandard_UC"][:, :]` reads one
array as (component × time), since NCDatasets reverses the file's dimension order.

A batch job also writes `job.json`, `log.txt.gz`, and `DONE` or `FAILED` to its folder (`batch/README.md`), gzips the
CSV files larger than 5 MB, and with `PACK_FLOAT32=1` stores `results.nc`'s tables as float32.

## Changes

Version 2 writes PowerSimulations' tables to `results.nc`. Version 1 wrote them as CSV files, `<key>_UC.csv`, in long
form (`DateTime`, `name`, `value`), and a batch job packed them into `results.nc`.

Version 1 replaced `runs/<run>/output/<year>/<run>_<year>/results/`, to which PowerSimulations added `-2`, `-3`, ...
when a year was run again.
