# Checks every job of a batch manifest (batch/manifest.py) before the batch runs: each job's options, as batch/job.py
# writes its simulation.json, and the input files the job would read (ACORN.required_inputs), from the files that job.py
# would stage for it. One Julia process checks every job. From the repository root:
#
#     julia --project=. scripts/check_inputs.jl <manifest.csv> <data_root>
#
# <data_root> is the local folder that holds runs/ and the series folders (job.py's DATA_ROOT). A job whose solver is
# "site" gets SOLVER_DEFAULT (default "highs") and every job SOLVER_THREADS threads (default 1), as in job.py. Prints
# each job that fails, with its options' error or its missing files, and exits with 1 if any job fails, 0 otherwise.
import ACORN
import CSV
import JSON
using Logging: NullLogger, with_logger

"""
    stage_series!(dest, layers, years, data_root, listings)

Link into `dest` the files `*_<y>.csv` of the series folders `layers` (paths relative to `data_root`) for each year `y`
of `years`; a later folder's file replaces an earlier one of the same name, as in job.py. `listings` caches each
folder's file names. Stops if a folder is not under `data_root`.
"""
function stage_series!(dest, layers, years, data_root, listings)
    for layer in layers
        dir = joinpath(data_root, layer)
        isdir(dir) || error("series folder $(layer) is not under $(data_root)")
        files = get!(() -> readdir(dir), listings, dir)
        for y in years, f in files
            endswith(f, "_$(y).csv") || continue
            link = joinpath(dest, f)
            islink(link) && rm(link)
            symlink(abspath(dir, f), link)
        end
    end
end

"""
    check_job(row, data_root, listings)

`nothing` if the manifest row `row` passes, else what fails: the error in its options, or its missing input files
grouped by what needs them.
"""
function check_job(row, data_root, listings)
    run_dir = joinpath(data_root, "runs", row.run)
    sim = joinpath(run_dir, "simulation.json")
    isfile(sim) || return "  no runs/$(row.run)/simulation.json under the data root\n"
    run_config = JSON.parsefile(sim)
    year = parse(Int, row.year)
    solver = row.solver == "site" ? get(ENV, "SOLVER_DEFAULT", "highs") : row.solver
    config = merge(run_config, JSON.parse(row.options),
                   Dict("sim_years" => year, "solver" => solver,
                        "threads" => parse(Int, get(ENV, "SOLVER_THREADS", "1"))))
    # read_options's warnings and notes would repeat for every job; only its errors are reported
    options = try
        with_logger(NullLogger()) do
            redirect_stdout(() -> ACORN.read_options(config), devnull)
        end
    catch e
        return "  $(sprint(showerror, e))\n"
    end
    layers = JSON.parse(row.series)
    return mktempdir() do tmp
        series, project = joinpath(tmp, "series"), joinpath(tmp, "project")
        mkpath(series)
        years = options["overlap_days"] > 0 ? [year, year - 1, year + 1] : [year]
        try
            stage_series!(series, layers, years, data_root, listings)
        catch e
            return "  $(sprint(showerror, e))\n"
        end
        # job.py stages the fuel price file that the run's own simulation.json names
        fuel = get(run_config, "fuel_price_file", nothing)
        if fuel isa AbstractString && isfile(joinpath(data_root, fuel))
            mkpath(dirname(joinpath(project, fuel)))
            symlink(abspath(joinpath(data_root, fuel)), joinpath(project, fuel))
        end
        inputs = ACORN.required_inputs(options, year; run_dir=run_dir, series_dir=series, project_dir=project)
        absent = ACORN.missing_inputs(inputs)
        isempty(absent) && return nothing
        show_path(p) = startswith(p, series) ? basename(p) :
                       startswith(p, project) ? relpath(p, project) : relpath(p, data_root)
        "  $(length(absent)) of $(length(inputs)) input files missing (series folders: $(join(layers, ", ")))\n" *
            sprint(io -> ACORN.print_missing_inputs(io, absent; show_path))
    end
end

"""
    check_manifest(manifest, data_root; io=stdout)

Check every job of the manifest CSV `manifest` against the local data root `data_root`, printing each job that fails
to `io`. Returns the number of jobs that fail.
"""
function check_manifest(manifest, data_root; io=stdout)
    rows = CSV.File(manifest; types=String)
    listings = Dict{String, Vector{String}}()
    failed = 0
    for row in rows
        problem = check_job(row, data_root, listings)
        problem === nothing && continue
        failed += 1
        println(io, "job $(row.job) ($(row.run), $(row.variant), $(row.climate), $(row.year)):")
        print(io, problem)
    end
    println(io, "Input check of $(length(rows)) jobs: ", failed == 0 ? "all pass" : "$(failed) fail")
    return failed
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 2 || error("usage: julia --project=. scripts/check_inputs.jl <manifest.csv> <data_root>")
    exit(check_manifest(ARGS[1], ARGS[2]) == 0 ? 0 : 1)
end
