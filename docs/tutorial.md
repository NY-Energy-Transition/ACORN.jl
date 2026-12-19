# Running the example from Julia

This tutorial runs the first three days of the example run, `runs/test_run`, from Julia, and then reads its results.
It uses the solver HiGHS, which needs no license, and the 1983 series that the repository holds. This page shows the
code but not its output. [Running ACORN](running.md) covers the run scripts, which run each year of `sim_years` from
the shell.

Install ACORN.jl as the README describes, then start Julia in the repository root:

```
julia --project=.
```

## Check the options

A run's options are the keys of its `simulation.json`. Read the example's options and change three of them: simulate
1983, solve with HiGHS, and stop after three steps (three days, since the example starts a step every 24 hours):

```julia
import ACORN, JSON

repo = pwd()
run_dir = joinpath(repo, "runs", "test_run")
series_dir = joinpath(repo, "time_series", "historical")

config = JSON.parsefile(joinpath(run_dir, "simulation.json"))
config["sim_years"] = 1983
config["solver"] = "highs"
config["max_steps"] = 3

options = ACORN.read_options(config)
```

`read_options` returns every option, with its default where the configuration does not set it, and stops if a key is
not an option, a required key is missing, or a value or combination of values fails its check. [Options](options.md)
describes each one.

## Check the input files

`required_inputs` lists every file that a run of 1983 with these options reads, and `missing_inputs` the files the run
needs that do not exist:

```julia
files = ACORN.required_inputs(options, 1983; run_dir, series_dir, project_dir=repo)
ACORN.missing_inputs(files)
```

The example run reads 27 files, all in the repository, so the second list is empty. Each entry gives the file's path,
the reason the run reads it ("every run", or the option and value that call for it) and whether the run needs it or
reads it only if it exists. [Inputs](inputs.md) describes the files.

## Run the three days

`run_script` runs the model script, `src/FULL_SIMULATION.jl`, for one year. The script reads the options from a
`simulation.json` file, and the run's name, climate scenario and folders from environment variables, which the run
scripts set from `config.env`.
Write the changed options to a new file, and put the results in a new folder:

```julia
out = mktempdir()
path = joinpath(out, "simulation.json")
write(path, JSON.json(config, 2))

ENV["PROJECT_DIR"] = repo
ENV["RUN_NAME"] = "test_run"
ENV["CLIMATE_SCENARIO"] = "historical"
ENV["RUN_DIR"] = run_dir
ENV["TIMESERIES_DIR"] = series_dir
ENV["OUTPUT_DIR"] = joinpath(out, "output")

ACORN.run_script(path, 1983)
```

`run_script` returns the script's exit code, 0 when the run finishes. The first run in a Julia session takes longest,
since Julia compiles each function the first time it is called. `run_script` runs the script in `Main`, as
`julia src/FULL_SIMULATION.jl` would, so the script's own variables, among them `config`, `options` and `results`,
replace any of yours with those names.

## Read the results

The results are in `<OUTPUT_DIR>/1983`. `zonal.nc` holds the hourly results by zone; [Outputs](outputs.md) describes
it and the other files.

```julia
import NCDatasets

results = joinpath(out, "output", "1983")
ds = NCDatasets.NCDataset(joinpath(results, "zonal.nc"))
ds["zone"][:]                 # New York's zones, A to K
gen = ds["generation_mw"][:, :, :]
ds["type"][:]                 # the generation types along the third dimension
close(ds)
```

`generation_mw` gives each generation type's output in MW, by zone and hour. NCDatasets returns its dimensions in the
reverse of the order that [Outputs](outputs.md) lists (time, zone, type), so `gen[k, z, t]` is type `k`'s output in
zone `z` in hour `t`.

The CSV files hold results by unit, branch, interface and tie, and summaries by zone. `unserved_summary.csv`, for
example, gives each zone's unserved energy, the number of hours with any, the largest hourly value and the longest
stretch of consecutive hours with any:

```julia
import CSV, DataFrames

CSV.read(joinpath(results, "unserved_summary.csv"), DataFrames.DataFrame)
```

## Query the results

Two of the package's functions read a results folder. `hydrogen_balance` compares the hydrogen that electrolysis of
New York's curtailed wind and solar energy could make with the hydrogen New York's units burned, for each zone and for
New York as a whole, by month and for the year:

```julia
ACORN.hydrogen_balance(results)
```

`regional_co2_results` attributes the emissions embodied in New York's consumption to New York's units and to its
imports, and `co2_accounting` gives New York's emissions under several accounting conventions:

```julia
res = ACORN.regional_co2_results(results)
ACORN.co2_accounting(res)
```

The example has no fossil units and curtails no wind or solar in these three days, so both tables are zeros apart
from the hydrogen New York's units burned in January. With fixed-price trade, as in the example, imports carry no
emissions, since the model does not represent the neighbors' generators. With modeled neighbors (`"neighbors":
"nodes"`), imports from ISO-NE, PJM and IESO carry each region's emissions per MWh of its generation in the hour;
imports from Hydro-Québec still carry none.

## Next steps

- Run the whole year: leave out `max_steps`.
- Model the neighbors: `"neighbors": "nodes"` models ISO-NE, PJM and IESO by their own load and generators
  ([Neighbors as load and generators](neighbors.md)). It needs `"zonal_shedding": true`, the tables in
  `config/neighbors/` and the neighbors' series, none of which the example run has.
- Set up a run of your own: copy `runs/test_run`, as the README describes.
