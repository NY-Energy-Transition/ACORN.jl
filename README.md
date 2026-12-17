# ACORN.jl

**ACORN (A Climate-informed Operational Reliability Network)**

ACORN.jl is the Sienna implementation of ACORN, an hourly production-cost model of the New York State grid, written
in Julia with PowerSimulations.jl 0.33.5. Until 2026-12-13 the repository was named sienna_ny. It is a fork of
[britols/sienna_ny](https://github.com/britols/sienna_ny) that adds model options set in `simulation.json`,
weather-dependent transmission ratings (`preprocessing/`), the output files listed under Outputs, scripts for batch
runs (`batch/`) and for analysis (`scripts/`), and the load model as a git submodule (`ny-load-model/`).

## Purpose

ACORN simulates the grid one weather year at a time. It is built on
[nygrid2sienna](https://github.com/NatLabRockies/nygrid2sienna) and the PowerSystems.jl example [Build a System using
.csv files](https://sienna-platform.github.io/PowerSystems.jl/v5.5.0/how_to/build_system_with_files/). For each year,
`src/FULL_SIMULATION.jl` builds the system from a run's configuration files and the year's time series. It then solves
a sequence of optimization problems that minimize operating cost, each looking `horizon` hours ahead and each starting
`interval` hours after the one before (both set in `simulation.json`).

- Network: the reduced NYgrid network from nygrid2sienna, with a DC power flow (PTDF). Lines inside New York have no
  rating of their own; flows inside the state are limited by 13 interfaces (`IF_1` to `IF_13`), described below. With
  the neighbors as Sources (the default), the network ends at New York's border buses: the ISO-NE, PJM and IESO buses
  and the branches to them are not built (`external_buses`). Where they are built, the border branches to each neighbor
  except HQ also form an import corridor (`IF_<area>_corridor`), limited to the sum of that neighbor's tie limits, and
  `IF_14` limits the flow between PJM's two regions, PJM_East and PJM_Rest.
- Neighboring systems: PJM, NEISO, IESO and HQ, each a `Source` that imports and exports up to its tie limits, at the
  prices set in `simulation.json`. With the option `neighbors: "nodes"`, NEISO, PJM and IESO are instead load and
  generators on their external buses, joined to New York by the border branches and the links in `hvdc_config.csv`.
- Supply: fossil-fuel units (priced with weekly fuel prices), nuclear and hydrogen units (all three are ThermalStandard
  units in the model), hydro, wind, solar, storage and pumped storage, from the run's `config/gen/` tables.
- Load: four components (baseline, residential, commercial and EV) by zone, spread over the buses. By default, part of
  the EV and residential load can be served up to 6 hours (EV) or 4 hours (residential) earlier or later
  (`flexible_demand`).
- Weather: the climate scenario and weather year set the load and renewable series and, as an option, hourly ratings
  of the interfaces and border lines.
- Outputs: hourly results by zone (generation by type, storage, load, flexible demand, imports, exports and flows
  between zones, unserved energy, CO2, fuel, costs, reserves and, as an option, prices) in `zonal.nc`; flows on
  branches, interfaces and ties, unserved energy, curtailment and CO2 emissions in CSV files; and, as an option,
  PowerSimulations' own tables. With `neighbors: "nodes"`, `zonal.nc` and `unit_summary.csv` also give the CO2 of
  NEISO, PJM and IESO, from their units with a fuel price (gas and coal, as genx-tools writes them); their biomass
  units have a constant cost and burn no fuel in the model, so it is not counted. With `"sources"`, ACORN counts no
  CO2 for the imports.

## Journal reference

None yet.

## Data reference

The repository holds the inputs for one run and one weather year: the configuration in `runs/test_run/config/`, the
historical series for 1983 in `time_series/historical/`, the weekly fuel prices and the conductor table. Series for
other weather years and for the future climate scenarios, the TGW weather and the hourly tie limits come from outside
the repository.

- The network, generator and load configuration builds on nygrid2sienna, a translation into Sienna of the
  [NYgrid](https://github.com/AndersonEnergyLab-Cornell/NYgrid) model of the Anderson Energy Lab at Cornell.
  nygrid2sienna's README notes that the network does not represent the actual transmission network. For how its 2040
  renewable and load profiles were made, it points to Liu et al., "Heterogeneous Vulnerability of Zero-Carbon Power
  Grids under Climate-Technological Changes" ([arXiv:2307.15079](https://arxiv.org/abs/2307.15079)), and to the
  scripts in [ny-clcpa2050](https://github.com/AndersonEnergyLab-Cornell/ny-clcpa2050). `THIRD_PARTY_NOTICES.md`
  lists the code and data taken from nygrid2sienna and reproduces nygrid2sienna's and NYgrid's licenses.
- The renewable and load series in `time_series/historical/` come from britols/sienna_ny; the repository does not
  document how they were made. The load model in `ny-load-model/` writes baseline, residential and commercial load
  series from NYISO's historical zonal load, NREL's ResStock and ComStock load profiles, and zonal temperatures that
  [acorn-julia](https://github.com/srikrishnan-lab/acorn-julia) computes from the TGW simulations (below); its README
  gives the commands. It has no EV component, so `load_ev_<YEAR>.csv` must come from another source.
- The fuel prices in `time_series/fuelPriceWeekly_2023.csv` are weekly, in $/MMBtu, for natural gas (zones A to E, F
  to I, J and K), fuel oils 2 and 6 (upstate and downstate) and coal, with 2019 dates. They are nygrid2sienna's
  `Data/fuelPriceWeekly_2019.csv` with each natural gas column and the coal column set to one price for all 53 weeks
  (3.5695 to 4.3897 $/MMBtu for natural gas, by zone group, and 2.2 for coal), whose source is not documented.
  `src/parsing_utils.jl` assigns the columns to zones and fuels as nygrid2sienna does. The hydrogen units' fuel price
  and heat rate are columns of `config/gen/hydrogen_config.csv`. Each nuclear unit's marginal cost, in $/MWh, is the
  `COST_1` column of `config/gen/nuclear_config.csv`, and a run stops if the column is missing or a unit has no value.
  In `test_run` it is the cost of GenX's nuclear resources in the inputs_p3 Current Policy case: the uranium price
  (0.82 $/MMBtu) times the heat rate (10.45 MMBtu/MWh), plus variable O&M (2.47 $/MWh for the existing units, 2.86 $/MWh
  for new ones), about 11.04 $/MWh for the existing units and 11.43 $/MWh for the new ones.
- Weather-dependent transmission ratings need hourly weather from the TGW simulations, which
  `preprocessing/make_ratings.py` reads from the directory given as `--source-arg root=<TGW directory>` (one folder
  per experiment, such as `historical_1980_2019`). The climate scenario names (`historical`, `rcp45cooler`, ...) are
  those of the TGW experiments.

  Jones, A. D., Rastogi, D., Vahmani, P., Stansfield, A., Reed, K., Thurber, T., Ullrich, P., and Rice, J. S. (2022).
  IM3/HyperFACETS Thermodynamic Global Warming (TGW) Simulation Datasets [Data set].
  https://doi.org/10.57931/1885756
- The conductor data in `preprocessing/data/conductor_types.csv` are `Data/Cablemodel.csv` from ny-clcpa2050.
- Hourly tie limits (`tie_limits_<YEAR>.csv`, for `"tie_limits": "hourly"`) and tie schedules
  (`tie_schedule_<YEAR>.csv`, for `"source_schedules": "fixed"`) are made outside this repository.

## Installation

### Dependencies

The model needs Julia 1.12 (`Manifest.toml` was written with Julia 1.12.6). The Python tools need Python 3.12 or
later. The shell run scripts need `jq`, and `run_simulation_parallel.sh` also needs GNU parallel.

The model's direct Julia dependencies are below, with the versions locked in `Manifest.toml`; it also uses the
standard libraries Dates and Logging.

| Package | Version | Repository Link | DOI |
|-------|---------|-----------------|-----|
| CSV.jl | 0.10.16 | https://github.com/JuliaData/CSV.jl | -- |
| DataFrames.jl | 1.8.1 | https://github.com/JuliaData/DataFrames.jl | -- |
| Gurobi.jl | 1.9.2 | https://github.com/jump-dev/Gurobi.jl | -- |
| HiGHS.jl | 1.22.2 | https://github.com/jump-dev/HiGHS.jl | -- |
| HydroPowerSimulations.jl | 0.14.3 | https://github.com/Sienna-Platform/HydroPowerSimulations.jl | -- |
| InfrastructureSystems.jl | 3.3.2 | https://github.com/Sienna-Platform/InfrastructureSystems.jl | -- |
| JSON.jl | 0.21.4 | https://github.com/JuliaIO/JSON.jl | -- |
| JuMP.jl | 1.30.0 | https://github.com/jump-dev/JuMP.jl | -- |
| MbedTLS_jll | 2.28.1010+0 | https://github.com/JuliaBinaryWrappers/MbedTLS_jll.jl | -- |
| PowerNetworkMatrices.jl | 0.19.0 | https://github.com/Sienna-Platform/PowerNetworkMatrices.jl | -- |
| PowerSimulations.jl | 0.33.5 | https://github.com/Sienna-Platform/PowerSimulations.jl | -- |
| PowerSystems.jl | 5.5.0 | https://github.com/Sienna-Platform/PowerSystems.jl | -- |
| StorageSystemsSimulations.jl | 0.15.1 | https://github.com/Sienna-Platform/StorageSystemsSimulations.jl | -- |
| TimeSeries.jl | 0.25.2 | https://github.com/JuliaStats/TimeSeries.jl | -- |

Gurobi.jl runs Gurobi 13.0.2 (from `Gurobi_jll`), which needs a license; HiGHS needs none.

These are the Python dependencies in `pyproject.toml`, with the versions locked in `uv.lock`:

| Package | Version | Repository Link | DOI |
|-------|---------|-----------------|-----|
| ipykernel | 7.2.0 | https://github.com/ipython/ipykernel | -- |
| jupyter | 1.1.1 | https://github.com/jupyter/jupyter | -- |
| matplotlib | 3.10.8 | https://github.com/matplotlib/matplotlib | -- |
| numpy | 2.4.4 | https://github.com/numpy/numpy | -- |
| ny-load-model | 0.1.0 (submodule at commit cbd71e5) | https://github.com/NY-Energy-Transition/ny-load-model | -- |
| pandas | 3.0.2 | https://github.com/pandas-dev/pandas | -- |
| pyarrow | 24.0.0 | https://github.com/apache/arrow | -- |
| scipy | 1.17.1 | https://github.com/scipy/scipy | -- |
| seaborn | 0.13.2 | https://github.com/mwaskom/seaborn | -- |
| xarray | 2026.4.0 | https://github.com/pydata/xarray | -- |

### Instructions

There is no release yet, so install from a clone of the repository. The load model, `ny-load-model/`
([NY-Energy-Transition/ny-load-model](https://github.com/NY-Energy-Transition/ny-load-model)), is a git
submodule: clone with

```
git clone --recurse-submodules https://github.com/NY-Energy-Transition/ACORN.jl.git
```

or run `git submodule update --init` in an existing clone.

If you have a Gurobi license, save your `gurobi.lic` in your home directory before the installation. Without one, set
`"solver": "highs"` in the run's `simulation.json`.

To install the Julia packages, open `julia` in the repository root, enter package mode with `]`, then activate the
project and install the versions locked in `Manifest.toml`:

```julia
]
activate .
instantiate
```

The tests of `full_load_dispatch`'s floors run with `julia --project=. tests/test_floors.jl`, those of
`hydrogen_fuel`'s CO2 accounting with `julia --project=. tests/test_hydrogen_fuel.jl`, those of the emissions
attribution with `julia --project=. tests/test_regional_co2.jl`, and those of the neighbors' monthly load factors with
`julia --project=. tests/test_neighbor_load.jl`.

To install the Python packages (for preprocessing, the analysis scripts and the load model), run `uv sync`. It also
installs the load model as the `ny_load_model` package. The Python tests run with `uv run --with pytest pytest tests`.

## Getting Started

### Repository structure

```
config.env                   run name and climate scenario for the run scripts
run_simulation.sh            runs each year of a run in turn
run_simulation_parallel.sh   runs years in parallel, one year per job
run_simulation*.ps1          the same two scripts for Windows
src/                         the model: FULL_SIMULATION.jl and the files it includes
runs/
    <run_name>/
        simulation.json      the run's parameters and options
        config/
            gen/             generator and storage tables
            grid/            buses, branches, interfaces and interconnects
            load/            how each load component is spread over the buses
        output/              results, one folder per climate and year (not tracked by git)
time_series/
    fuelPriceWeekly_2023.csv
    <climate_scenario>/      hourly series, one file per series and year
preprocessing/               weather-dependent transmission ratings
docs/                        design documents
ny-load-model/               the load model (git submodule)
scripts/                     analysis of results folders, and one-off cluster jobs
batch/                       batch runs on SLURM clusters and AWS Batch
tests/                       Python and Julia tests
```

### Set up a run

`config.env` defines the directories used by `./run_simulation.sh`:

- `RUN_NAME`: the run folder, `runs/<RUN_NAME>`;
- `CLIMATE_SCENARIO`: the series folder, `time_series/<CLIMATE_SCENARIO>`.

Leave the other variables in `config.env` as they are (a comment there marks them "Not recommended to change").

A test run is in `runs/test_run`. You can create as many runs as you like: copy `runs/test_run` and change it as
needed. A run has the generator, network and load tables in `config/gen`, `config/grid` and `config/load`, and the
parameters for `src/FULL_SIMULATION.jl` in `simulation.json` (below). The network tables in `config/grid` should
rarely change, apart from expanding connections.

The interfaces in `config/grid/interfaceflow_limits.csv` (limits in MW, with the zones each crosses) and
`interfaceflow_mapping.csv` (each interface's branches, with the sign that counts flow in the named direction) are
nygrid2sienna's for 2040 and later (`Data/clcpa2040/config`: the 2040 limits on the 2030 mapping), `IF_1` to `IF_12`:
the zonal interfaces from A-B to I-K and `IF_12`, E-F and E-G together. A limit of -9999 leaves that direction
unlimited. nygrid2sienna's interfaces 13 to 15, its ties to ISO-NE, IESO and PJM, are left out: the ties' limits are
the Sources' (`tie_limits`). `IF_13` is ACORN's own: the branch from Long Island to New York City (79-82), which
nygrid2sienna's network lacks, limited to 175 MW each way. `IF_14` (`PJM_East-PJM_Rest`) is outside New York: the six
branches between the external buses of PJM_East (124, 125) and PJM_Rest (132, 134, 138), limited to the capacity of
GenX's line between the two regions, 10,778 MW each way in `test_run` (9,980 MW existing plus the 798 MW that GenX's
least-cost solution builds). PJM_East and PJM_Rest are zones of `bus_config.csv`. `IF_14` is built only with the
external buses, and its limits stay static even with `transmission_ratings: "dynamic"`.

In `test_run`, the links in `config/grid/hvdc_config.csv`, built only with `neighbors: "nodes"`, have NYISO's
transfer capabilities. NYISO's Technical Bulletin 223 (recertified 2026-09-08,
https://www.nyiso.com/documents/20142/2931465/TB-223.pdf) gives Neptune 660 MW (page 1) and HTP 660 MW (page 2), each
for imports to New York only, and Linden VFT (`VFT`) 315 MW in both directions (page 1), so Neptune's and HTP's
`Pmin` is 0. `NPX1385CSC` (21-80) stands for two ties between Connecticut and Long Island, both at bus 80 (Northport)
in the network: the Cross-Sound Cable, 330 MW in both directions (TB-223, page 1), and the 1385 Northport-Norwalk
cable, 200 MW in both directions. TB-223 does not cover the 1385 cable; its transfer capability is from NYISO's
transfer limitations report of 2026-12-15 (`SCH - NPX_1385`, https://mis.nyiso.com/public/pdf/ttcf/20261215ttcf.pdf,
page 3). `NPX1385CSC`'s limits are ±530 MW, their sum.

`runs/test_run/simulation.json` sets `sim_years` to 1982 through 2018, but the repository's series cover 1983 only.
To run `test_run`, set `RUN_NAME="test_run"` in `config.env` and change `sim_years` to `1983`.

sienna_ny reads no GenX output. [ny-energy-transition](https://github.com/vsrikrish/ny-energy-transition) builds runs
from a GenX capacity-expansion solution, with GenX's new capacity sited at buses, GenX's gas fleet and hourly tie
limits. It writes the run folder and its series in the formats described here, and pins a commit of sienna_ny.

### Run the model

Run the simulation from the repository root:

```
./run_simulation.sh
```

`run_simulation.sh` calls `src/FULL_SIMULATION.jl` once for each year in `sim_years`. The script reads
`runs/<RUN_NAME>/simulation.json`; to use another file, pass its path: `./run_simulation.sh <simulation.json>`.

The repository is also the Julia package `ACORN`, which for now runs the same script: with the environment variables
of `config.env` set, `julia --project=. scripts/run_year.jl <simulation.json> <year>` runs one year, as
`ACORN.run_script(<simulation.json>, <year>)` does from Julia. `docs/package.md` describes the plan for the package.

The model can also run in parallel, one year per job. `run_simulation_parallel.sh` takes the path to `simulation.json`
(`""` for the run's own) and the number of jobs, and runs the jobs with GNU parallel. To run 4 years in parallel:

```
./run_simulation_parallel.sh "" 4
```

### Run on Windows

From a command prompt in the repository root:

```
powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
powercfg /setactive SCHEME_MIN   # High performance
.\run_simulation.ps1
```

To run in parallel, from a command prompt:

```
cd <path to sienna_ny>
powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\run_simulation_parallel.ps1
```

`run_simulation_parallel.ps1` runs 8 jobs at once by default (`-Jobs` sets another number) and writes each year's log
to `<OUTPUT_DIR>\logs\year_<YEAR>.log`. Set Gurobi's threads with the `threads` key in `simulation.json` (see Known
issues).

On Windows the model needs the package `MbedTLS_jll`. `Project.toml` lists it (held at 2.28.1010 by its compat
entry), so `instantiate` installs it. To add it to an environment that lacks it, use package mode:

```julia
]
activate .
add MbedTLS_jll
```

or start Julia with the project and add it there:

```
julia --project=.
]
add MbedTLS_jll
```

### Run parameters in simulation.json

`src/FULL_SIMULATION.jl` reads these keys from `simulation.json`:

- `sim_years`: the years to simulate, as one year (`1983`), a list (`[1994, 2012, 2013]`) or a range
  (`{"start": 1982, "end": 2018}`).
- `horizon`: how many hours ahead each optimization looks (48 in `test_run`).
- `interval`: the hours from the start of one optimization to the start of the next (24 in `test_run`).
- `base_power`: Sienna's base power in MVA for the system and its generators (usually `100`).
- `load_scaling`: multipliers for the four load series in `time_series/<CLIMATE_SCENARIO>`: `base` for
  `load_baseline_<YEAR>.csv`, `res` for `load_resstock_<YEAR>.csv`, `com` for `load_comstock_<YEAR>.csv` and `ev` for
  `load_ev_<YEAR>.csv`.
- `ny_load_multiplier`: a number that multiplies New York's load after `load_scaling`, so that a sensitivity run can
  change the load by a share without restating a run's levels: 1.05 raises every hour's load at every New York bus by
  5%. Distributed solar, small hydro and the neighbors' load are unchanged. Default 1.0.
- `interconnect_prices`: the cost of importing energy from the neighboring systems, in $/MWh, one price per system
  (the `interface` column of `config/grid/external_interconnects.csv`: PJM, NEISO, IESO, HQ), the same in every hour;
  a negative price is set to 0. Raise or lower them to test how much the results depend on imports. In `test_run`
  they are 50 $/MWh, below the hydrogen units' marginal cost (about 178 $/MWh), so the model uses imports, up to the
  tie limits and transmission limits, before the hydrogen units. The run prints the import prices and the hydrogen
  units' marginal costs at startup.
- `load_shed_penalty`: in $/MWh. With `zonal_shedding`, it is the cost of unserved load at the `Shed_<bus>` units;
  without `interface_penalty`, it also sets the cost of interface slack. Without `zonal_shedding`, unserved load falls
  to the PTDF reference bus (the network slack that PowerSimulations adds) at PowerSimulations' own fixed cost.
- `fuel_price_file`: the fuel price file, relative to the repository root: `time_series/fuelPriceWeekly_2023.csv` in
  `test_run`.

The remaining keys are optional, and each has the default given below. With every key at its default, the model is
britols/sienna_ny's, except for the storage options (`storage_discharge_cost` and `storage_reservation`), the network
(`external_buses`), flexible demand (`flexible_demand`) and the cost of wind and solar, which is 0 $/MWh as in NYgrid
(britols/sienna_ny's 1 $/MWh counts as a value of their output, which made wasting energy pay).
`src/network_options.jl` describes the network options.

- `transmission_ratings`: `"static"` (default) or `"dynamic"`. `"dynamic"` scales the limits of the internal
  interfaces and the ratings of the lines that have their own rating (three border lines) by hourly ratios in
  `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv` (in `time_series/<CLIMATE_SCENARIO>`, from
  `preprocessing/make_ratings.py`).
- `tie_limits`: `"static"` (default) or `"hourly"`. `"hourly"` sets hourly tie limits (import and export caps per
  Source) from `tie_limits_<YEAR>.csv` (MW columns `<Source>_import` and `<Source>_export`). With
  `neighbors: "nodes"`, which builds no Sources for ISO-NE, PJM and IESO, the file's columns for those Sources cap the
  flows on the regions' border branches and links, with a slack at `interface_penalty` (the `Ties_*` interfaces in
  `docs/neighbors.md`).
- `neighbor_tie_caps`: `"hourly"` (default) or `"static"`. With `neighbors: "nodes"` and `tie_limits: "hourly"`,
  `"static"` builds no `Ties_*` interfaces, so the flows to ISO-NE, PJM and IESO are limited by the border branches'
  ratings, the corridors and the links' limits (`hvdc_config.csv`); the HQ Sources keep their hourly caps.
- `source_schedules`: `"none"` (default) or `"fixed"`. `"fixed"` fixes the flow of each Source with a column in
  `tie_schedule_<YEAR>.csv` (`datetime` as in `tie_limits_<YEAR>.csv`, then MW per Source, such as `Source_HQ_D_48`;
  positive into New York, negative out of it) to that column in every hour. Its flow costs nothing, and its
  `tie_limits` caps no longer apply; a schedule above its static caps in `external_interconnects.csv` is followed,
  with a warning. Sources without a column are unchanged. With `neighbors: "nodes"`, only the HQ Sources remain.
- `export_price`: what an export earns, in $/MWh (default 0.01, so the model exports only output it cannot use in NY).
  The run warns if it is above the cheapest import price, because the model could then import power and export it
  again for a profit, to the same neighbor or another, up to the tie limits and transmission limits.
- `internal_interface_slack`: `false` makes `IF_1` to `IF_14` hard limits; the import corridors keep their slack.
  Default `true`.
- `interface_penalty`: the cost of interface slack, in $/MWh. Without it, `load_shed_penalty` is applied to a per-unit
  slack, so an overload costs `load_shed_penalty / base_power` $/MWh (50 $/MWh in `test_run`).
- `zonal_shedding`: `true` adds a `Shed_<bus>` unit at every load bus at `load_shed_penalty` $/MWh, so load can go
  unserved inside a zone when a binding interface limits that zone's imports. The `Shed_` units appear among the
  ThermalStandard results. Default `false`.
- `thermal_formulation`: `"basic_dispatch"` (default; every ThermalStandard unit, which includes the nuclear and
  hydrogen units, runs at or above Pmin), `"dispatch_no_min"` (continuous, 0 to Pmax), `"basic_uc"` (on/off
  binaries) or `"full_load_dispatch"` (below). Use one of the last three when units should be able to produce nothing
  in some hours, such as a large gas fleet kept for reliability.
  - `"full_load_dispatch"` runs each thermal unit without a floor from 0 to Pmax, as `"dispatch_no_min"` does, but
    prices each MWh at the unit's heat rate at full output, `HeatRateLM_1 + HeatRateLM_0 / Pmax`, times its fuel
    price, and the outputs count fuel and CO2 at that rate; the run stops if a unit's rate is not positive. Under
    `"dispatch_no_min"`, the objective charges only `HeatRateLM_1`. Units that must keep running (nuclear, for now)
    can be held at a floor (`output_floor`, `ny_output_floor`) with ramp limits (`floor_ramp`). The formulation has no
    start costs and no minimum up or down times (`src/model/full_load_dispatch.jl`).
- `output_floor`, with `"full_load_dispatch"`: `"practice"` (default), `"engineering"` or `"none"`. A unit's floor, the
  smallest fraction of its Pmax that it produces in any hour, is its value in the column `floor_practice` or
  `floor_engineering` of `nuclear_config.csv` (unless `ny_output_floor` is set) or the neighbors' `thermal_config.csv`;
  a table without the column, or an empty cell, gives no floor. The practice floor is the output a plant runs at in
  operation: its available capacity (an availability factor below 1, for refueling outages) less any output it can
  shed while still running. The engineering floor, the lowest output a unit can hold, is for sensitivity runs. Which
  to use is a modeling choice: the PTDF and the interfaces model the network, so a floor binds only in hours when a
  surplus of other supply reaches the unit with no binding constraint between them. Each nonzero floor in a run's
  tables needs its source cited beside it, in a source column or the run's README.
- `ny_output_floor`, with `"full_load_dispatch"`: a number from 0 to 1, the floor of every New York nuclear unit (each
  row of `nuclear_config.csv`) as a fraction of its Pmax, in place of `output_floor`'s column; 0 gives them no floor.
  With `neighbors: "nodes"`, the units of ISO-NE, PJM and IESO keep their floors from `output_floor`'s column. A
  floor of 1.0 reproduces the fixed New York nuclear output of ny-clcpa2050's MATLAB model: a unit with a floor starts
  the simulation at its Pmax, so each New York nuclear unit then produces its Pmax in every hour and never ramps.
  `timing.json` records each unit's floor. Without the key, `output_floor` sets New York's floors too.
- `floor_ramp`, with `"full_load_dispatch"`: the most the output of a unit with a floor changes in an hour, by unit
  type, in fractions of Pmax. `{"nuclear": {"up": 0.25, "down": 0.25}}` gives the `Ramp_Up_Percentage` and
  `Ramp_Dn_Percentage` of nuclear in the GenX cases that ny-energy-transition builds runs from (`Thermal.csv`). A unit
  with a floor whose type has no entry keeps its table's ramp limit (`maxRamp10`). Default: no entries.
- `source_reservation`: `false` drops the binary variable that prevents a Source from importing and exporting in the
  same hour. Default `true`.
- `storage_discharge_cost`: the cost of discharging storage, in $/MWh, standing for wear (default 1). Storage then
  cycles only when the price difference between hours covers it, and charging and discharging in the same hour,
  which wastes energy, always costs something.
- `storage_reservation`: `true` adds the binary variable that prevents a storage unit from charging and discharging
  in the same hour, which makes every step a mixed-integer problem. Default `false`: with a positive
  `storage_discharge_cost` the binaries are not needed, and every step is a linear problem unless
  `source_reservation` or `thermal_formulation` adds binaries of its own.
- `hydro_energy_periods`: `true` holds the large hydro units named in `hydro_periods_<YEAR>.csv` to an energy per
  period instead of an hourly limit. The file has a `datetime` column and, per unit, the period of each hour (for the
  Niagara and St. Lawrence plants, the 48 quarter-months of the year). A unit's energy in a period is its
  `hydro_<YEAR>.csv` series times Pmax, summed over the period's hours; Pmax is raised to the unit's largest period mean
  when that is higher. Before the simulation, each period's energy is split across its hours by peak shaving against
  New York's net load (load less available wind and utility-scale solar). Each such unit is a `HydroTurbine` fed by a
  `HydroReservoir` whose level is energy (HydroPowerSimulations' `HydroEnergyModelReservoir`). Each step's share of a
  period flows into the reservoir in the step's first hour of that period, so a step can use the energy that earlier
  steps of the period left unused but not the energy of later steps. In the last hour of each period the reservoir
  empties, and whatever is left is spilled; it spills at no other time. `hydro_energy_periods.csv` in the results lists
  each period's hours and energy; with `results_detail: "full"`, `results.nc` holds the reservoirs' levels (MWh) in
  `EnergyVariable__HydroReservoir_UC` and their spills (per unit of the 100 MW base) in
  `WaterSpillageVariable__HydroReservoir_UC`. Default `false`: every large hydro unit is limited hour by hour by its
  series.
- `flexible_demand`: the part of the EV (`ev`) and residential (`res`) load that the model can serve earlier or later
  than its series gives, as in GenX's flexible demand. The `res` component is the load that residential heat pumps add
  (ResStock), so it takes NYSERDA's figures for residential heating. With the default values:

  ```json
  "flexible_demand": {
    "ev":  {"fraction": 0.20, "max_advance_hours": 6, "max_delay_hours": 6},
    "res": {"fraction": 0.10, "max_advance_hours": 4, "max_delay_hours": 4}
  }
  ```

  At each load bus, the flexible load of a component in each hour is `fraction` times the component's part of the bus's
  load (before distributed PV and small hydro are subtracted). The model can defer it by up to `max_delay_hours` hours
  or serve it up to `max_advance_hours` hours early, with no loss of energy. The load a component adds at a bus in any
  hour is at most its largest flexible load there over the run, and the components at a bus together take out at most
  the bus's load net of distributed PV and small hydro, so that no bus's load goes below 0. A `fraction` of 0 turns a
  component off; the windows are whole numbers of hours shorter than `horizon`. Without the `flexible_demand` key, and
  for any component or field it leaves out, the model uses the values above: NYSERDA's for 2040 in its Current Policy
  case, as the GenX team passed them on. NYSERDA gives the same values for 2050. Flexible demand is therefore on unless
  `simulation.json` sets both fractions to 0. For 2030 and 2035 NYSERDA gives EV charging 0.125 with 6-hour windows and
  residential heating "0.033%" with 4-hour windows. As written that is a fraction of 0.00033; if the percent sign is a
  slip, it is 0.033. Within a step, the windows are cut at the end of the horizon, so no load is still owed, or served
  early, at the horizon's end. Load still owed at the end of a step's interval must be added within `max_delay_hours`
  hours of the next step's start, and load served early must be taken out within `max_advance_hours` hours. Load
  deferred late in an interval, whose window reaches past the interval's end, can therefore be added up to
  `max_delay_hours` - 1 hours later than its window allows; load served early can be taken out up to
  `max_advance_hours` - 1 hours later. Each MWh taken out of its hour, whether it is served later or was served earlier,
  costs 0.01 $/MWh (`FLEX_SHIFT_COST`), so that the model does not move load between hours of equal cost.
  `src/flexible_demand.jl` gives the formulation; `flexible_demand.csv` in the results lists the flexible devices, one
  per load bus and component, with the energy each shifted.
- `solver` (`"gurobi"`, the default, or `"highs"`), `mip_gap` (default 0.01), `time_limit` (seconds, default 10000)
  and `threads` (default: the solver's own).
- `start_step`, `max_steps`: simulate a window of the year, in steps of `interval` hours (`start_step` defaults to 1).
- `overlap_days`: n, a whole number of days from 0 to 31 (default 0); 24n must be a multiple of `interval` and at least
  `horizon` - `interval` (otherwise the run stops and says how many days it needs). With n above 0, a year run on its
  own, as when the years of a climate experiment run in parallel, starts n days before 1 January, on the last n days of
  the previous year's series, and its last steps look ahead into the next year's series, both from the run's series
  folder (`<name>_<YEAR - 1>.csv` and `<name>_<YEAR + 1>.csv`). The year then starts from the state that these warm-up
  steps leave (storage levels, flexible demand's backlog and the other states that PowerSimulations carries from one
  step to the next) instead of the initial values, and 31 December gets a step of its own: with horizon 48 and interval
  24 the year has 365 steps, where without the option it has 364 and the outputs end at 30 December 23:00, since 31
  December falls only in the last step's horizon. No step starts after 31 December, since such a step cannot change the
  year's results; the next year's hours serve only as the horizon of the year's last steps. Every output covers the
  year's hours only, and `timing.json` records the overlap (`docs/outputs.md`).

  If the folder has none of a neighboring year's seven core series (`hydro`, `wind`, `solar` and the four `load_`
  series), as for the first or last year of a climate experiment, there is no overlap on that side: the run prints a
  note and `timing.json` records null for that year. The run stops if the folder has some but not all of them, or has
  all of them but lacks that year's file of another series the run reads (such as `tie_limits` or `hydro_periods`). With
  `start_step` above 1, the simulation starts n days before the window, taking any of those days that fall before 1
  January from the previous year's series (or starting on 1 January if the folder has none). The fuel prices, which one
  file gives for every weather year, wrap around: the days before 1 January take the file's December prices and the days
  after 31 December its January prices. With `hydro_energy_periods`, each neighboring year's periods are numbered apart
  from the year's, so the previous year's last quarter-month does not merge with the year's own, and the reservoirs
  still start the year empty. Only the year's periods can raise a unit's Pmax, and an overlap period whose mean is above
  Pmax has its energy cut to Pmax in each of its hours. Each flexible demand device's capacity and each `Shed_` unit's
  size are the largest values over the overlap's hours and the year's.
- `warm_start`: `true` gives the solver the previous step's solution as a starting point. With HiGHS, that start
  discards the basis HiGHS would otherwise reuse from the previous solve, which made each linear step 5 to 10 times
  slower. Gurobi uses the start values (its `Start` attribute) only in mixed-integer problems; with them it was not
  measured. Default `false`.
- `branch_flow_limits`: `"auto"` (default) or `"always"`. A branch with no rating in the network data gets 99999 MW,
  which never binds. With `"auto"`, `transmission_ratings: "static"` and `price_duals: false`, the branches are
  built unrated and have no flow limits; each branch with a rating in the network data gets an interface of its own,
  `BR_<branch>`, that limits its flow to that rating without slack, like the branch's own limits
  (`branch_rating_interfaces` in `src/network_options.jl`). The branches' flows are still computed and stored, and
  the interface limits, which sum them, still apply. The branches' limit constraints hold most of the model's
  nonzeros, and dropping them made each linear step 3 to 5 times faster with HiGHS, with the same objective from the
  same starting state. `"always"`, `transmission_ratings: "dynamic"` and `price_duals: true` keep the branches' own
  limits: `"dynamic"` scales the rated lines' ratings by hour, and `price_duals` records the duals of the limit
  constraints.
- `monitored_branches`: `"limited"` (default) or `"all"`. With `"limited"`, PowerSimulations builds flows only for the
  monitored branches (`monitored_branch_set` in `src/network_options.jl`). These are the branches whose flows a
  constraint other than a 99999 MW limit uses, the branches that join two zones or regions, and the circuits in parallel
  with another. The first group is every branch with a rating in the network data, every branch of an interface (the
  `BR_` interfaces, `IF_1` to `IF_14`, the corridors and the `Ties_` interfaces) and every branch with an hourly rating.
  The other branches, unrated and within one zone or region, stay in the PTDF network and still carry flow; the option
  relies on the PTDF network model, the only one ACORN builds. `branch_flows.csv` still has every branch: the
  unmonitored branches' flows are computed from the PTDF and the buses' net injections, and the run applies the same
  computation to the monitored branches, compares it with their built flows and warns if the two differ by more than
  0.000001 MW. `results.nc` (`results_detail: "full"`) has the monitored branches' flows only. If the built model lacks
  the flow of a branch that a constraint uses, the run stops after the build, before the first step. With no branch
  limits (the default, in which the `BR_` interfaces hold the ratings), the solver gets the same model either way, and
  `"limited"` saves only time outside the solver. In a 21-day test of the GenX least-cost run with `neighbors: "nodes"`
  (Gurobi on one thread, every step solved from scratch), a step took 17.4 s instead of 21.9 s: 9.6 s instead of 13.9 s
  outside the solver, and 7.8 s instead of 8.0 s in it. With branch limits, `"limited"` also leaves out the 99999 MW
  limits of the unmonitored branches, which never bind, and with `price_duals` their duals, which would be 0. The model
  is then smaller, so the solver can stop at a different solution than with `"all"`, both within `mip_gap` of the
  optimum. `"all"` builds every branch's flow.
- `price_duals`: `true` records balance, branch and interface duals, adds each zone's hourly LMP to `zonal.nc`, and
  writes `ptdf.csv` and `interface_branches.csv`; with `results_detail: "full"`, `scripts/nodal_prices.py` turns them
  into hourly nodal and zonal prices. Default `false`.
- `results_detail`: `"zonal"` (default) or `"full"`. Every run writes `zonal.nc` (hourly results by zone),
  `unit_summary.csv` and ACORN's CSV files. `"full"` also writes PowerSimulations' own tables to `results.nc`, which
  `scripts/nodal_prices.py` needs; for a year of a 2040 portfolio, `results.nc` takes about 37 MB.
- `hydrogen_fuel`: `"hydrogen"` (default) or `"rng"`, the fuel of New York's hydrogen units in the CO2 outputs. With
  `"rng"` they burn renewable natural gas: `zonal.nc` and `co2_by_unit.csv` label their fuel `rng`, and their CO2, at
  EPA's 52.07 kg/MMBtu for biogas, is biogenic, in `co2_biogenic_t` and not in `co2_t`. The dispatch is the same
  either way. The neighbors' hydrogen units burn no fuel in the model, so the option does not touch them, and New
  York's imports carry no RNG CO2.
- `neighbors`: `"sources"` (default) or `"nodes"`. `"nodes"` builds ISO-NE, PJM (as PJM_East and PJM_Rest) and IESO as
  load and generators on their external buses, from the tables in `config/neighbors/` and the `neighbor_*_<YEAR>.csv`
  series, builds the links in `config/grid/hvdc_config.csv`, and keeps only the HQ rows of `external_interconnects.csv`
  as Sources. Only New York's load, wind and solar set the reserve requirements, and only New York's units provide
  reserves. It needs `zonal_shedding: true`, and shedding at the external buses is reported separately from New York's.
  `docs/neighbors.md` describes the inputs and outputs.
- `neighbor_ev`: `false` (default) or `true`, for `neighbors: "nodes"` (with `"sources"` it has no effect). `true`
  adds each region's EV load from `neighbor_ev_<YEAR>.csv` (in MW, with the columns of `neighbor_load_<YEAR>.csv`) to
  its buses, in the same shares, without the monthly load factors (`docs/neighbors.md`).
- `neighbor_renewables`: `"units"` (default) or `"bus"`, for `neighbors: "nodes"`. `"bus"` builds each external bus's
  wind units as one wind unit, its solar units as one solar unit and its hydro units as one hydro unit, with the
  units' summed `Pmax` and their capacity factors averaged weighted by `Pmax` (`docs/neighbors.md`). `zonal.nc` and
  `unit_summary.csv` report the merged wind and solar units as the types `wind` and `solar`.
- `external_buses`: `false` (default) or `true`, for `neighbors: "sources"`; `"nodes"` always builds the external
  buses. `true` builds the ISO-NE, PJM and IESO buses, the branches to them and the corridors, as britols/sienna_ny
  does. Nothing is injected at those buses when the Sources sit on New York's, so their branches carry only loop flow
  from New York's own dispatch, and the lowest of NYgrid's ratings on the border branches (29-37 at 200 MW, 66-134 at
  315 MW and 48-100 at 450 MW) then limit transfers inside New York, such as from Niagara to New York City.

### Time series

A run's series are in `time_series/<CLIMATE_SCENARIO>`, where the climate scenario is one of `historical`,
`rcp45cooler`, `rcp45hotter`, `rcp85cooler` and `rcp85hotter`; each scenario changes the weather, so each has its own
series. Each weather year has these files:

- `hydro_<YEAR>.csv`, `solar_<YEAR>.csv` and `wind_<YEAR>.csv`: renewable output, by generator. The large hydro
  series (the Niagara and St. Lawrence plants) come from collaborators' process-based model, which includes the
  treaty and operating limits on New York's withdrawals;
- `load_baseline_<YEAR>.csv`, `load_resstock_<YEAR>.csv`, `load_comstock_<YEAR>.csv` and `load_ev_<YEAR>.csv`: the
  four load components, by zone;
- for the options that use them, `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv`, written by
  `preprocessing/make_ratings.py` (`uv run python -m preprocessing.make_ratings --help`; its docstring has examples),
  `tie_limits_<YEAR>.csv`, `tie_schedule_<YEAR>.csv` and `hydro_periods_<YEAR>.csv`.

There is no leap day: every file has exactly 8760 rows. The renewable series are capacity factors: to recover a unit's
available generation, multiply its series by its Pmax in the run's `config/gen` tables. Because the series are
capacity factors, runs with different capacities can share them and differ only in Pmax; the hourly variability comes
from the weather, not the capacity.

> [!WARNING]
> The model labels every file in `time_series` with 2019 timestamps, whatever year it holds. For example, a run for
> the year 2000 reads the `_2000.csv` files and labels their hours with 2019 timestamps, so for the model it is always
> 2019. With `overlap_days`, the hours taken from the neighboring years are labeled with the hours just before and
> after 2019 (late December 2018 and early January 2020), and no output holds them.

The load model in `ny-load-model/` also writes the load configs (`config/load/`). Its baseline series are at the load
level of its last training year (2019 with the commands in its README), so `load_scaling` 1.0 for `base` keeps that
level. It writes the residential and commercial series either with the electrification level built in, with
`load_scaling` 1.0 for `res` and `com`, or at full adoption (level 1), with the levels in `load_scaling` (see
`ny-load-model/README.md`). Its `scripts/hopper/build_tgw.sbatch` writes the series of every TGW experiment at full
adoption.

### Outputs

Each year's results are in `runs/<RUN_NAME>/output/<CLIMATE_SCENARIO>/<YEAR>/`, and a batch job's in
`<RESULTS_ROOT>/<batch>/<run>/<variant>/<climate>/<year>/`. Running a year again replaces its folder once the new run
has written all its outputs. `docs/outputs.md` describes the layout and every file (results schema version 5, which
`timing.json` records).

Each year's results folder holds `zonal.nc`, the hourly results by zone, and `unit_summary.csv`, each unit's totals
(`docs/outputs.md` lists their arrays and columns). It also holds `optimizer_stats.csv`, `branches.csv`,
`branch_flows.csv`, `zone_flows.csv`, `ties.csv`, `interfaces.csv`, `unserved_by_zone.csv`, `unserved_by_bus.csv`,
`unserved_summary.csv`, `co2_by_unit.csv`, `co2_hourly_by_zone.csv`, `curtailment_by_unit.csv`,
`curtailment_hourly.csv`, `curtailment_summary.csv` and `timing.json`, `shed_units.csv` when `zonal_shedding` is true,
and `flexible_demand.csv` when flexible demand is on. With `neighbors: "nodes"`, it also holds `neighbors.csv`,
`neighbor_ties.csv` and `unserved_summary_neighbors.csv` (see `docs/neighbors.md`). With `results_detail: "full"`, it
also holds `results.nc`, PowerSimulations' own tables. The docstrings of `export_network_flows` and `export_curtailment`
in `src/post_process.jl` and of `export_flexible_demand` in `src/flexible_demand.jl` describe every file except
`shed_units.csv`, `timing.json`, `zonal.nc` and `unit_summary.csv`, which `docs/outputs.md` describes.

Curtailment is available energy that the model did not use. For wind, utility-scale solar and large hydro, available
energy is the hourly capacity factor times Pmax, and curtailment is that minus dispatch. Distributed solar and small
hydro are not dispatched: `FULL_SIMULATION.jl` subtracts them from the bus loads before the optimization. In hours
when they exceed a zone's gross load, the zone's bus loads are set to 0 and the excess is lost. That loss appears
with type `behind_meter` in `curtailment_hourly.csv` and `curtailment_summary.csv`.

### Analysis scripts and batch runs

`scripts/plot_zone_flows.py` draws a week of zone-to-zone flows. For comparing results folders,
`scripts/compare_runs.py` gives yearly totals side by side, `scripts/shed_compare.py` lists shedding events by zone
and the interfaces at a limit during shedding, and `scripts/pockets.py` finds the groups of zones that binding limits
(interfaces and branch ratings) cut off from each other. `scripts/co2_attribution.jl` splits the emissions embodied in
New York's consumption, at average intensities, between New York's own units and its imports, gives New York's
emissions under several accounting conventions, and writes `co2_summary.csv`, `co2_hourly.csv` and
`co2_accounting.csv` beside a year's `zonal.nc` (`docs/outputs.md`). Each script's docstring or header gives its
usage.

`batch/` runs sets of jobs on Hopper (the Srikrishnan lab's SLURM cluster), Spiedie (Binghamton) and AWS Batch
(see `batch/README.md`); `scripts/hopper/` holds the one-off Hopper scripts for line ratings and timing.

## Neighboring systems

By default (`neighbors: "sources"`), the model does not represent the generation and load of the neighboring systems.
Each neighbor works like a generator with no ramp or Pmin constraints. Exports are a last resort to absorb excess supply
(overgeneration), not a way to earn revenue. The simulation needs the flexibility of exports: under the default
`thermal_formulation`, every ThermalStandard unit (the fossil-fuel, nuclear and hydrogen units) runs at or above its
Pmin, and when load is below their combined output at Pmin, the problem is infeasible without exports.

The option `neighbors: "nodes"` represents ISO-NE, PJM and IESO by their own load and generators on their external
buses, from inputs that ny-energy-transition writes; Hydro-Québec stays a Source. `docs/neighbors.md` describes the
model, its input files and the decisions behind it. A transfer between two buses of one region flows partly through
New York, so where a region's generators are at different buses from its load, the border branches can reach their
ratings and force redispatch or load shedding in the region and in New York. Each run prints the flow on each border
branch that the placement implies, and warns when one exceeds half the branch's rating. The option has been tested
only on synthetic fleets, over 3 days.

## Known issues

- The `-GurobiThreads` option of `run_simulation_parallel.ps1` sets the environment variable `GUROBI_THREADS`, which
  `src/FULL_SIMULATION.jl` does not read, so it does not change Gurobi's threads.

## License

ACORN.jl is licensed under the BSD 3-Clause License (`LICENSE`). The code and data taken from nygrid2sienna, and
through it from NYgrid, remain under their own licenses; `THIRD_PARTY_NOTICES.md` lists them.

## Contribution Guidelines

To propose a change, open a pull request at https://github.com/NY-Energy-Transition/ACORN.jl.

## API Reference

There is no API documentation site. The code is documented in its files:

- `src/network_options.jl`: the `simulation.json` options this fork adds, with their defaults, and docstrings for the
  functions that attach hourly ratings and tie limits and add the `Shed_` units;
- `src/FULL_SIMULATION.jl`: the steps that build and solve a year, with comments;
- `src/post_process.jl`: docstrings for the output files;
- `preprocessing/`: module docstrings;
- `preprocessing/ratings.py`: the rating method and how it differs from ny-clcpa2050's MATLAB code;
- `preprocessing/make_ratings.py`: the command line, with examples;
- `batch/README.md`, and the docstrings of `batch/manifest.py` (the spec keys) and the other batch scripts;
- `scripts/*.py`: each script's docstring;
- `ny-load-model/README.md`: the load model.
