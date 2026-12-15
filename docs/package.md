# ACORN.jl as a package that extends Sienna (design)

Status: proposed, not implemented. Vivek decided on 2026-12-13 that ACORN.jl becomes a Julia package that extends
Sienna, using Sienna "for as much as possible": functions that bring climate and weather data into a Sienna system and
"set up an OPF model specifically in Sienna", with a default setup for New York. New York is the only region
for now; making the package independent of region comes later. This document maps the current code onto that package,
records what the pinned Sienna versions already provide, and sets the order of work. Line numbers refer to
`derating-genx-ties` at commit 0d555a9.

## What the code does now

`src/FULL_SIMULATION.jl` is a script of 781 lines that runs at top level. It reads `simulation.json` and six
environment variables (`RUN_DIR`, `PROJECT_DIR`, `TIMESERIES_DIR`, `OUTPUT_DIR`, `RUN_NAME`, `CLIMATE_SCENARIO`), builds
a PowerSystems `System` from the CSV files in the run's `config/`, attaches one weather year's series, and runs a
PowerSimulations simulation of daily problems. It includes three files of helpers: `parsing_utils.jl` (the component
builders), `network_options.jl` (hourly ratings and tie limits, shedding units, interface models and the two workarounds
for PowerSimulations 0.33.5) and `post_process.jl` (the output files).

| Part | Lines of `FULL_SIMULATION.jl` | Specific to New York |
|---|---|---|
| Options: `simulation.json`, environment variables, solver | 65-114, 626-645 | no |
| Reading the run's CSV files | 125-142 | no |
| Weekly fuel prices on the 2019 calendar | 145-151 | the price columns (`NG_A2E` ... `coal_NY`) |
| Prime mover and fuel maps | 153-167 | NYgrid's names |
| Network: one area per zone, buses, lines and transformers | 172-207 | in the data only |
| Internal interfaces `IF_*` | 216-225 | in the data only |
| Neighbors as Sources, and corridor interfaces | 227-316 | in the data only |
| Thermal, hydro, nuclear, hydrogen, storage, wind and solar units | 318-478 | `_fuel_price_column` (parsing_utils.jl) |
| Bus load, net of distributed PV and small hydro | 480-543 | no |
| Reserves and shedding units | 17-60, 545-555 | no |
| Hourly interface, line and tie ratings | 557-581 | no |
| Template, simulation and outputs | 648-781 and post_process.jl | no |

Most of the code is general; New York enters through the files in `runs/test_run/config/`, the fuel-price columns and
a few maps. The Python in `preprocessing/` computes weather-dependent ratings from TGW (`ratings.py`,
`make_ratings.py`, `weather/tgw.py`), `batch/` runs years on clusters and AWS, and `scripts/` analyzes outputs.

Mapping the code turned up five problems, each to be fixed in its own PR:
- `Statistics` is loaded but not listed in `Project.toml`. A package must list it.
- `add_reserves` runs after distributed PV and small hydro are netted from load, so the "gross load" in its comment
  is net load.
- The hydrogen units' comment gives a ramp of 38.4% of capacity per hour, but the code uses 10%.
- `test_run`'s `thermal_config.csv` has a header and no rows, so `test_run` never uses fuel prices or fossil emissions.
- `hvdc_config.csv` is read but its links are not built; three HVDC Sources stand in for them.

## What Sienna provides

The versions in `Manifest.toml` are PowerSystems 5.5.0, PowerSimulations 0.33.5, HydroPowerSimulations 0.14.3,
StorageSystemsSimulations 0.15.1, InfrastructureSystems 3.3.2 and PowerNetworkMatrices 0.19.0. Everything below was
read in their source unless marked otherwise.

The parts of Sienna that ACORN uses now or should adopt:
- Building the System: PowerSystems' table parser (`PowerSystemTableData`) exists in 5.5, but its docstring says it
  "is planned for deprecation" and that "users are recommended to write their own custom Julia code to import data".
  It also reads a single generator table, builds no interfaces or Sources, and takes a scalar fuel price. ACORN keeps
  its own builders, the approach PowerSystems' how-to on building a System from CSV files describes.
- Time series: `SingleTimeSeries` with `transform_single_time_series!` is already the approach. To adopt:
  `add_time_series!` given several components stores one shared copy (for the fuel-price series that the units of a
  zone and fuel share), and `with_units_base` replaces the global switches of the units base (in the script itself, in
  `add_reserves`, `attach_tie_limits!` and `add_shed_units!`, and in `post_process.jl`).
- Interfaces: `TransmissionInterface` with `ConstantMaxInterfaceFlow`, or `VariableMaxInterfaceFlow` for hourly
  limits. Both 0.33.5 bugs the repository works around are in the source (`services_constructor.jl` and
  `add_constraint_dual.jl`), and the first is unchanged in 0.38.5 (read on GitHub), so the workarounds stay, in one
  file that checks the PowerSimulations version before applying them.
- Line ratings: an hourly `dynamic_line_ratings` series with `StaticBranch`, as now.
- Neighbors: `Source` with `ImportExportSourceModel`. Its `ImportExportCost` also takes hourly offer curves, so hourly
  neighbor prices need no new formulation.
- Reserves: `VariableReserve` with a `requirement` series, and `RangeReserve`.
- Hydro and storage: `HydroDispatchRunOfRiver`, as now. HydroPowerSimulations also has `HydroDispatchRunOfRiverBudget`,
  which limits energy with a budget series, and models of pumped storage; either could carry climate-driven hydrology
  later.
- Simulation: `ProblemTemplate`, `NetworkModel` (PTDF, copper plate or area balance) and `SimulationSequence`.
  `SimulationPartitions` could replace the `start_step` and `max_steps` window and split a year across jobs.
- Outputs: `export_realized_results` writes every realized table. Its file names lack the `_UC` suffix that
  `scripts/` and `batch/pack_results.py` read, so adopting it renames the files.

Sienna does not do the following, so ACORN does:
- Anything with weather or climate: reading TGW, capacity factors, load from temperature, ratings from weather and
  thermal derating.
- Load at a bus as a sum of components, each scaled, net of distributed PV and small hydro by each bus's hourly share
  of its zone's load.
- Thermal derating under dispatch. PowerSimulations limits a thermal unit's output by a `max_active_power` series only
  under fixed output and the unit commitment formulations. Its dispatch formulations (`ThermalStandardDispatch`,
  `ThermalCompactDispatch` and the generic dispatch constructors, which `basic_dispatch` uses) add no such
  limit, so a derating series would be ignored without an error. ACORN needs its own constraint for them, or derating
  must require `basic_uc`.
- New York's rules: the map from zone and fuel to price column, the interconnect prices, CO2 factors, and the output
  files by zone, interface and tie.

Not adopted: PowerSystemCaseBuilder, which builds a System once, serializes it and reuses it, a pattern ACORN can copy
without the dependency; and PowerAnalytics, which is not in the Manifest and whose built-in metrics in version 1.6.0
(read on GitHub: power, production cost, storage, curtailment and capacity factor) include no branch or interface
flows.

## Package layout

```
ACORN.jl/
  Project.toml          Sienna packages pinned exactly, with HiGHS and RenewableCF; NYLoadModel, Gurobi and NCDatasets
                        as weak dependencies
  src/ACORN.jl
    config.jl           RunConfig: every simulation.json key, typed, with the defaults at 0d555a9
    calendar.jl         the 2019 calendar rule, used by every reader and writer
    tables.jl           reading and checking the run's CSV files
    build/              network, interfaces, neighbors and fleet: build_system(tables, config)
    climate/            series attached to a System: capacity factors, hydro, bus loads, ratings, tie limits, derating
    model/              reserves, shedding, template and simulation: run_year(config, paths, year)
    patches/            the PowerSimulations 0.33.5 workarounds
    outputs/            the output files
    ny/                 New York's maps and the default run
  ext/                  ACORNGurobiExt, ACORNNYLoadModelExt, ACORNNCDatasetsExt
  data/ny/              runs/test_run's configuration
  scripts/run_year.jl   the command line that run_simulation.sh and batch/ call
```

The public functions, to be settled PR by PR, would be:
- `read_config(path)` returns a `RunConfig`, and `read_tables(run_dir)` the run's tables;
- `build_system(tables, config)` returns the System without series;
- `attach_capacity_factors!(sys, cf)`, `attach_hydro!(sys, flows)`, `attach_load!(sys, components, configs; scaling)`,
  `attach_ratings!(sys, interfaces, lines)`, `attach_tie_limits!(sys, caps)` and `attach_thermal_derating!(sys,
  factors)` each take a table with an hourly time column and one column per zone, unit or site;
- `build_template(sys, config)` and `build_simulation(sys, template, config; dir)`;
- `run_year(config, paths, year)` does all of the above and writes the outputs;
- `ny_default()` gives the paths of the New York run shipped with the package.

`simulation.json` keeps its keys, so existing runs and ny-energy-transition's `workflow/build_run.sh` keep working. The
paths now read from environment variables become arguments, and `scripts/run_year.jl` reads the environment variables
for `batch/`. The CSV files keep their names and columns, written down as a versioned schema.

## Load, capacity factors and weather

ACORN and the packages that make its series use one table format: an hourly time column and one column per zone (load)
or unit (capacity factors), as in the series files now. ACORN reads such tables from files or takes them in memory.
- NYLoadModel is a weak dependency. It brings Lux, Zygote, Optimisers, Parquet2 and XLSX, which a run from existing
  series should not have to load. Its extension builds the load components from temperature in memory. The git
  submodule `ny-load-model/` and the `ny-load-model` entry in `pyproject.toml` go once the extension works; since
  2026-12-13 the load model's main language is Julia, with the Python version kept for parity checks.
- RenewableCF is a regular dependency, since it needs only CSV, DataFrames and SolarPosition. ACORN calls it to make
  capacity factors for the run's wind and solar units from weather.
- HiGHS is a regular dependency too, as the default solver and the one the reference outputs use; Gurobi, which needs a
  license, is a weak dependency.
- One TGW reader (NCDatasets) serves ratings, capacity factors and temperature. The ratings code and the Python reader
  in `preprocessing/weather/` move to Julia, checked against `tests/test_ratings.py` and the 1983 ratings from Hopper.

## New York's default setup

`runs/test_run` (128 KB) ships in `data/ny/`. The 1983 series in `time_series/` (27 MB) become a Julia artifact,
downloaded when first used, for the tests and examples. All weather years and TGW experiments, about 27 MB per year,
belong in a separate data deposit with a function that downloads them. The README says the series come from
britols/sienna_ny, and the large hydro series from collaborators' process-based model, but not how the others were
made or under what license; both need checking before the series are redistributed.

## Order of work

Each step is a draft PR stacked on the one before, and through step 8 each must reproduce the reference outputs.
1. Reference outputs from the script at 0d555a9 (next section).
2. Package skeleton: the `ACORN` module includes the current files unchanged, `scripts/run_year.jl` runs it, and
   `Statistics` is added to `Project.toml`.
3. `RunConfig`, paths as arguments, and `with_units_base` in place of the global switches.
4. The builders split out, adding components in the same order, since the order of variables can change which of
   several optimal solutions the solver returns.
5. The functions that attach series, and the calendar module.
6. Template, simulation and the Gurobi extension; the workarounds in `patches/`, with tests.
7. Outputs, with the same file names.
8. New York's defaults in `data/ny/` and the 1983 artifact.
9. Ratings in Julia, checked against the Python code, which is then removed.
10. Thermal derating, with a constraint for the dispatch formulations (off by default).
11. The NYLoadModel extension and the RenewableCF calls; the submodule and the Python load model removed.
12. `batch/` calls `run_year`.

Changes in behavior come after, each in its own PR with new reference outputs and a note on what changed: Source
limits in per unit (they are given times 100 now), one `base_power`, shedding as interruptible load, and the upgrade
from PowerSimulations 0.33.5.

## Reference outputs

The first PR runs `FULL_SIMULATION.jl` at 0d555a9 unchanged, with HiGHS on one thread, and stores its outputs with the
Manifest's hash. It covers three runs:
- `test_run` with the default options;
- `test_run` with the options the experiments use (hourly ratings, hourly tie limits, hard interfaces, zonal shedding
  and price duals), from small synthetic rating and tie files;
- `test_run` with three fossil units and `basic_uc`, since `test_run` has none.

Each run covers two windows of 1983, to be chosen in step 1 from full-year runs: three consecutive daily steps in
winter that include shedding, and the seven daily steps of a week in July. The comparison checks:
- model inputs (every parameter table): relative differences below 1e-12;
- the objective of each step: within the MIP gap;
- totals over the window (generation by type, imports and exports, shedding by zone, CO2, curtailment, interface
  slack): relative differences below 1e-3, or 1 MWh, whichever is larger;
- not hourly dispatch by unit. Every neighbor's price is 50 $/MWh and storage costs nothing, so several dispatches are
  optimal, and the solver may return any of them.

A full 1983 run on Hopper is a second reference (annual totals), rerun before each change in behavior and each
release.
`docs/deferred.md` (section 2) proposes the full-year runs of the timing and memory experiments as this second
reference.

## Risks

- The workarounds override PowerSimulations internals, so an upgrade can break them. The Sienna versions stay pinned
  exactly, and an upgrade is its own PR.
- Units: the interface penalty multiplies a slack in per unit, Source limits are given times 100, and `base_power` is
  a global in some builders and hard-coded as 100 in others.
- The 2019 calendar rule and the UTC convention are spread over Julia and Python; `calendar.jl` gathers them.
- Overhead: in `batch/README.md`'s test on a laptop without the batch image, a one-day job took 6.6 minutes, 1.2 of
  them in the simulation step; the rest was loading packages, compiling, building the model and packing. Precompiling
  the package may shorten the compiling.

## Open decisions

- The repository is still a GitHub fork of britols/sienna_ny. Keep it a fork, or detach it once the package diverges?
- Where all weather years and experiments are deposited: Zenodo, a data repository, or Hopper only.
- When to upgrade Sienna: after the refactor (proposed), or before it.
- Whether the shipped series can be redistributed.
