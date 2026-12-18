# Tutorial: the test run

This tutorial runs the first three days of the example run, `runs/test_run`, from Julia, and then reads its results.
It uses the solver HiGHS, which needs no license, and the 1983 series that the repository holds. The documentation
build does not run this code yet. [Running ACORN](running.md) covers the run scripts, which run whole years.

Install ACORN as the README describes, then start Julia in the repository's root folder:

```
julia --project=.
```

## Check the options

A run's options are the keys of its `simulation.json`. Read the example's options and change three: simulate 1983,
the one year whose series the repository holds, with HiGHS, and stop after three steps (three days, since the example
starts a step every 24 hours):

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

`read_options` returns every option, with its default where `simulation.json` does not set it, and stops if a key is
not an option or a value fails its check. [Options](options.md) describes each one.

## Check the input files

`required_inputs` lists every file that a run of 1983 with these options reads, and `missing_inputs` the ones that do
not exist:

```julia
files = ACORN.required_inputs(options, 1983; run_dir, series_dir, project_dir=repo)
ACORN.missing_inputs(files)
```

The example run reads 27 files, all in the repository, so the second list is empty. Each entry gives the file's path
and the reason the run reads it: "every run", or the option that calls for it. [Inputs](inputs.md) describes the
files.

## Run the three days

`run_script` runs the model script, `src/FULL_SIMULATION.jl`, for one year. It reads the options from a
`simulation.json` file and the folders from environment variables, as the run scripts set them from `config.env`.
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
since Julia compiles the model's packages as it goes.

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

`generation_mw` has one value per hour, zone and generation type. In Julia its dimensions come in the reverse of the
order that [Outputs](outputs.md) lists (time, zone, type), so `gen[k, z, t]` is type `k`'s output in zone `z` and hour
`t`.

The CSV files hold the same results in other forms. `unserved_summary.csv`, for example, gives each zone's unserved
energy, the hours with any, the peak and the longest run:

```julia
import CSV, DataFrames

CSV.read(joinpath(results, "unserved_summary.csv"), DataFrames.DataFrame)
```

## Query the results

Two functions of the package work on a results folder. `hydrogen_balance` compares the hydrogen that New York's
curtailed wind and solar energy could make by electrolysis with the hydrogen its units burned, for each zone and for
New York as a whole, by month:

```julia
ACORN.hydrogen_balance(results)
```

`regional_co2_results` attributes the emissions of New York's consumption to New York's units and to its imports, and
`co2_accounting` totals them under several accounting conventions:

```julia
res = ACORN.regional_co2_results(results)
ACORN.co2_accounting(res)
```

With the neighbors as fixed-price sources, as in the example, ACORN counts no emissions for the imports; with the
neighbors modeled by their own load and generators, it counts theirs.

## Next steps

- Run the whole year: leave out `max_steps`.
- Change an option, such as `"neighbors": "nodes"`, which models ISO-NE, PJM and IESO by their own load and
  generators ([Neighbors as load and generators](neighbors.md)); that needs their input tables, which the example run
  does not have.
- Set up a run of your own: copy `runs/test_run`, as the README describes.
