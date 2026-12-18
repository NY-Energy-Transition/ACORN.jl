# Running ACORN

This page covers the repository's layout, setting up and running a run, Windows, the analysis scripts and batch runs,
and known issues.

## Repository layout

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
docs/                        documentation and design notes
ny-load-model/               the load model (git submodule)
scripts/                     analysis of results folders, and one-off cluster jobs
batch/                       batch runs on SLURM clusters and AWS Batch
tests/                       Python and Julia tests
```

## Set up a run

`config.env` defines the directories used by `./run_simulation.sh`:

- `RUN_NAME`: the run folder, `runs/<RUN_NAME>`;
- `CLIMATE_SCENARIO`: the series folder, `time_series/<CLIMATE_SCENARIO>`.

Leave the other variables in `config.env` as they are (a comment there marks them "Not recommended to change").

A test run is in `runs/test_run`. You can create as many runs as you like: copy `runs/test_run` and change it as
needed (`docs/inputs.md` describes a run's files).

`runs/test_run/simulation.json` sets `sim_years` to 1982 through 2018, but the repository's series cover 1983 only.
To run `test_run`, set `RUN_NAME="test_run"` in `config.env` and change `sim_years` to `1983`.

## Run the model

Run the simulation from the repository root:

```
./run_simulation.sh
```

`run_simulation.sh` calls `src/FULL_SIMULATION.jl` once for each year in `sim_years`. The script reads
`runs/<RUN_NAME>/simulation.json`; to use another file, pass its path: `./run_simulation.sh <simulation.json>`.

Before it builds anything, each run checks its options (`docs/options.md`) and every input file it will read. Those
are the tables in `runs/<RUN_NAME>/config/`, the fuel price file, the series that every run reads and those that its
options call for, and, when `overlap_days` is above 0, the same series for the neighboring years that the series folder
holds. If any file is missing, the run stops and lists the missing files under the option that makes the run read
them, or under "every run". To check a year without running it, set the environment variables of `config.env` and add
`--check` after the year:

```
export PROJECT_DIR=$PWD; source config.env
julia --project=. src/FULL_SIMULATION.jl $RUN_DIR/simulation.json 1983 --check
```

If an option fails its check, it stops with that error. Otherwise it prints how many files the run reads and lists
any that are missing, and exits with 1 if a file is missing and 0 if none is. Loading the packages takes most of its
time. `python batch/manifest.py` runs the same check on every job of a batch before it writes the manifest
(`batch/README.md`).

The repository is also the Julia package `ACORN`, which for now runs the same script: with the environment variables
of `config.env` set, `julia --project=. scripts/run_year.jl <simulation.json> <year>` runs one year, as
`ACORN.run_script(<simulation.json>, <year>)` does from Julia. `docs/package.md` describes the plan for the package.

The model can also run in parallel, one year per job. `run_simulation_parallel.sh` takes the path to `simulation.json`
(`""` for the run's own) and the number of jobs, and runs the jobs with GNU parallel. To run 4 years in parallel:

```
./run_simulation_parallel.sh "" 4
```

## Run on Windows

From a command prompt in the repository root:

```
powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
powercfg /setactive SCHEME_MIN   # High performance
.\run_simulation.ps1
```

To run in parallel, from a command prompt:

```
cd <path to ACORN.jl>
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

## Analysis scripts and batch runs

`scripts/plot_zone_flows.py` draws a week of zone-to-zone flows. For comparing results folders,
`scripts/compare_runs.py` gives yearly totals side by side, `scripts/shed_compare.py` lists shedding events by zone
and the interfaces at a limit during shedding, and `scripts/pockets.py` finds the groups of zones that binding limits
(interfaces and branch ratings) cut off from each other. `scripts/co2_attribution.jl` splits the emissions embodied in
New York's consumption, at average intensities, between New York's own units and its imports, gives New York's
emissions under several accounting conventions, and writes `co2_summary.csv`, `co2_hourly.csv` and
`co2_accounting.csv` beside a year's `zonal.nc` (`docs/outputs.md`). `scripts/hydrogen_balance.jl` compares the
hydrogen that electrolysis of New York's curtailed wind and solar energy could make with the hydrogen New York's units
burned, by zone and month, and writes `hydrogen_balance.csv` beside a year's `zonal.nc` (`docs/outputs.md`). Each
script's docstring or header gives its usage.

`batch/` runs sets of jobs on SLURM clusters and AWS Batch (see `batch/README.md`).

## Known issues

- The `-GurobiThreads` option of `run_simulation_parallel.ps1` sets the environment variable `GUROBI_THREADS`, which
  `src/FULL_SIMULATION.jl` does not read, so it does not change Gurobi's threads.
