# ACORN.jl

**ACORN (A Climate-informed Operational Reliability Network)**

ACORN.jl is the Sienna implementation of ACORN, an hourly production-cost model of the New York State grid, written
in Julia.

## Purpose

ACORN simulates the operation of New York's grid one weather year at a time. For a given fleet of generators and storage
and a given network, it finds the least-cost hourly dispatch for that year's load and wind, solar and hydro output,
solving a sequence of optimization problems on a rolling horizon with PowerSimulations.jl. It represents New York's
transmission system by a reduced network, with a DC power flow and limits on the flows between zones. The neighboring
systems (ISO-NE, PJM, IESO and Hydro-Québec) supply imports at fixed prices and take exports, up to their tie limits; as
an option, ISO-NE, PJM and IESO are instead modeled by their own load and generators. The results give unserved energy,
generation by type, storage, flows on interfaces and ties, curtailment, CO2 and, as an option, prices, by zone and by
unit.

ACORN builds on [nygrid2sienna](https://github.com/NatLabRockies/nygrid2sienna).

## Journal reference

None yet.

## Data reference

The repository includes one example run (`runs/test_run`) and the series for one weather year (1983, in
`time_series/historical/`). The series for other years and for the future climate scenarios come from outside the
repository. [docs/inputs.md](docs/inputs.md) describes each input and its source.

- Network, generators and load: nygrid2sienna, a translation into Sienna of the Anderson Energy Lab's
  [NYgrid](https://github.com/AndersonEnergyLab-Cornell/NYgrid) model. `THIRD_PARTY_NOTICES.md` lists the code and
  data taken from them.
- Climate scenarios and weather, used by the load model and for the transmission ratings: Jones, A. D., Rastogi, D.,
  Vahmani, P., Stansfield, A., Reed, K., Thurber, T., Ullrich, P., and Rice, J. S. (2022). IM3/HyperFACETS
  Thermodynamic Global Warming (TGW) Simulation Datasets [Data set]. https://doi.org/10.57931/1885756
- Load and renewable series: the 1983 example series come from britols/sienna_ny. For other years,
  [NYLoadModel.jl](https://github.com/acorn-model/NYLoadModel.jl), a separate package, writes the baseline,
  residential, commercial and EV load.

## Installation

### Dependencies

| Package | Version | Repository Link | DOI |
|-------|---------|-----------------|-----|
| Julia | 1.12 | https://julialang.org | -- |
| PowerSystems.jl | 5.5.0 | https://github.com/Sienna-Platform/PowerSystems.jl | -- |
| PowerSimulations.jl | 0.33.5 | https://github.com/Sienna-Platform/PowerSimulations.jl | -- |
| HydroPowerSimulations.jl | 0.14.3 | https://github.com/Sienna-Platform/HydroPowerSimulations.jl | -- |
| StorageSystemsSimulations.jl | 0.15.1 | https://github.com/Sienna-Platform/StorageSystemsSimulations.jl | -- |
| Gurobi.jl (Gurobi 13.0.2) | 1.9.2 | https://github.com/jump-dev/Gurobi.jl | -- |
| HiGHS.jl | 1.22.2 | https://github.com/jump-dev/HiGHS.jl | -- |

`Manifest.toml` locks every Julia package. Gurobi needs a license; HiGHS needs none. The preprocessing and analysis
scripts need Python 3.12 or later with [uv](https://docs.astral.sh/uv/) (`uv.lock` locks their packages). The run
scripts need `jq`, and `run_simulation_parallel.sh` also needs GNU parallel.

### Instructions

If you have a Gurobi license, save `gurobi.lic` in your home directory. Then:

```
git clone https://github.com/acorn-model/ACORN.jl.git
cd ACORN.jl
julia --project=. -e 'using Pkg; Pkg.instantiate()'
uv sync   # only for the Python tools: preprocessing and analysis scripts
```

The load model is the separate package [NYLoadModel.jl](https://github.com/acorn-model/NYLoadModel.jl),
installed on its own; its README shows how it writes ACORN's load files. Releases up to v0.6.0 include it as the
submodule `ny-load-model/`; to use one, check out its tag and then the submodule:
`git checkout v0.6.0 && git submodule update --init`.

The Julia tests are the scripts `tests/test_*.jl`, run one at a time (`julia --project=. tests/test_floors.jl`). The
Python tests run with `uv run --with pytest pytest tests`.

## Getting Started

### Run the example

1. In `config.env`, set `RUN_NAME="test_run"`.
2. In `runs/test_run/simulation.json`, set `"sim_years": 1983`, the one year whose series the repository holds.
   Without a Gurobi license, also add `"solver": "highs"`. For a quick check, `"max_steps": 3` runs only the first
   three days.
3. From the repository root, run `./run_simulation.sh` (on Windows, see [docs/running.md](docs/running.md)).

The results are written to `runs/test_run/output/historical/1983/`. To run several years in parallel, use
`./run_simulation_parallel.sh "" <number of jobs>` (`""` uses the run's own `simulation.json`).
[docs/running.md](docs/running.md) covers Windows, batch runs and the analysis scripts.

### Set up a run

Copy `runs/test_run` to `runs/<name>`, set `RUN_NAME` to `<name>` (and `CLIMATE_SCENARIO` to its series folder in
`time_series/`) in `config.env`, and edit:

- `config/gen/`: the generators and storage;
- `config/grid/`: the network, interfaces and ties;
- `config/load/`: how each load component is spread over the buses;
- `simulation.json`: the years to simulate and the options (below).

The hourly series go in `time_series/<CLIMATE_SCENARIO>/`, one file per series and year.
[docs/inputs.md](docs/inputs.md) describes every table and series.
[ny-energy-transition](https://github.com/vsrikrish/ny-energy-transition) builds runs and their series from GenX
capacity-expansion solutions.

### Options

These are the main keys of `simulation.json`; [docs/options.md](docs/options.md) describes all of them.
`runs/test_run/simulation.json` sets every required key, including `base_power` and `fuel_price_file`.

| Key | Default | What it sets |
|---|---|---|
| `sim_years` | required | the years to simulate: `1983`, `[1994, 2012]` or `{"start": 1982, "end": 2018}` |
| `horizon` | required | the hours each optimization looks ahead (48 in `test_run`) |
| `interval` | required | the hours between the starts of successive optimizations (24 in `test_run`) |
| `load_scaling` | required | multipliers for the four load components: baseline, residential, commercial and EV |
| `interconnect_prices` | required | the price of imports from each neighbor, in $/MWh |
| `load_shed_penalty` | required | the cost of unserved energy at the `Shed_` units (`zonal_shedding`), in $/MWh |
| `neighbors` | `"sources"` | `"nodes"` represents ISO-NE, PJM and IESO by their own load and generators |
| `zonal_shedding` | `false` | `true` lets energy go unserved at each load bus; `neighbors: "nodes"` needs it |
| `thermal_formulation` | `"basic_dispatch"` | thermal units run at or above Pmin; docs/options.md gives the alternatives |
| `flexible_demand` | on | lets 20% of EV load move up to 6 hours earlier or later, and 10% of heat-pump load 4 hours |
| `hydro_energy_periods` | `false` | `true` limits large hydro's energy per period (a quarter-month) instead of hourly |
| `transmission_ratings` | `"static"` | `"dynamic"` scales interface and line limits by hourly, weather-dependent ratings |
| `tie_limits` | `"static"` | `"hourly"` reads hourly import and export limits for the ties |
| `overlap_days` | `0` | days of the previous year run first, so the year starts from a warmed-up state |
| `hydrogen_fuel` | `"hydrogen"` | `"rng"` counts the hydrogen units' fuel as renewable natural gas in the CO2 outputs |
| `ny_gas_fuel` | `"gas"` | `"rng"` has New York's gas units burn renewable natural gas at `rng_fuel_price` ($/MMBtu) |
| `price_duals` | `false` | `true` records each zone's hourly price (LMP) |
| `results_detail` | `"zonal"` | `"full"` also writes PowerSimulations' own result tables |
| `solver` | `"gurobi"` | or `"highs"` |

### Outputs

Each year's results are in `runs/<RUN_NAME>/output/<CLIMATE_SCENARIO>/<YEAR>/`:

- `zonal.nc`: hourly results by zone, such as generation by type, storage, load, flows, unserved energy, CO2 and costs;
- `unit_summary.csv`: each unit's totals for the year;
- CSV files of the flows on branches, interfaces and ties, unserved energy, curtailment and CO2 by unit;
- `timing.json`: the run's settings and solve times, and the results schema version.

[docs/outputs.md](docs/outputs.md) describes every file.

### Further documentation

The [documentation site](https://acorn-model.github.io/ACORN.jl/) holds these pages and the package's
docstrings.

- [docs/tutorial.md](docs/tutorial.md): three days of the example run from Julia, from checking its options and input
  files to querying its results;
- [docs/options.md](docs/options.md): every `simulation.json` key;
- [docs/inputs.md](docs/inputs.md): run folders, network, fuel prices, time series and data sources;
- [docs/running.md](docs/running.md): the run scripts, Windows, batch runs, analysis scripts and known issues;
- [docs/outputs.md](docs/outputs.md): the results files;
- [docs/neighbors.md](docs/neighbors.md): the neighbors as load and generators, with the decisions behind them;
- [batch/README.md](batch/README.md): batch runs on SLURM clusters and AWS Batch;
- [docs/package.md](docs/package.md): design note on ACORN as a package that extends Sienna.

## Contribution Guidelines

To report a bug or propose a change, open an issue or a pull request at
https://github.com/acorn-model/ACORN.jl.

## API Reference

The documentation site's API page lists the docstrings of the package `ACORN`. The model script,
`src/FULL_SIMULATION.jl`, builds and solves a year; its own functions are documented in its source files, where the
docstrings in `src/post_process.jl` describe the output files and those in `src/network_options.jl` the network
options. Each script in `preprocessing/`, `scripts/` and `batch/` gives its usage in its docstring or header.
`docs/make.jl` builds the site; its header gives the commands.

## License

ACORN.jl is licensed under the BSD 3-Clause License (`LICENSE`). The code and data taken from nygrid2sienna and NYgrid
keep their own licenses, listed in `THIRD_PARTY_NOTICES.md`.
