# The input files of a run. required_inputs lists every file that a run with given options (read_options) reads, so
# that a run can stop before it builds anything if one is missing, and so that `--check` (src/FULL_SIMULATION.jl) and
# scripts/check_inputs.jl can list the missing files of a run or a batch without running it.

# The series every run reads. With overlap_days, a neighboring year is present when all of them are in the series
# folder, absent when none is (src/year_overlap.jl).
const CORE_SERIES = ("hydro", "wind", "solar", "load_baseline", "load_resstock", "load_comstock", "load_ev")

# The tables in RUN_DIR that every run reads
const RUN_TABLES = vcat(
    [joinpath("config", "grid", f) for f in ("bus_config.csv", "branch_config.csv", "hvdc_config.csv",
                                             "interfaceflow_limits.csv", "interfaceflow_mapping.csv",
                                             "external_interconnects.csv")],
    [joinpath("config", "gen", "$(g)_config.csv") for g in ("thermal", "nuclear", "hydro", "storage", "wind",
                                                           "solar_upv", "solar_dpv", "hydrogen", "pumped")],
    [joinpath("config", "load", "load_$(c)_config.csv") for c in ("baseline", "resstock", "comstock", "ev")],
)

"""
    core_series_status(dir, year)

Whether the series folder `dir` holds the core series (CORE_SERIES) of `year`. Returns `(status, lacking)`: `status`
is `:present` if the folder has all of them, `:absent` if it has none and `:partial` otherwise; `lacking` names those
it lacks.
"""
function core_series_status(dir, year)
    lacking = [n for n in CORE_SERIES if !isfile(joinpath(dir, "$(n)_$(year).csv"))]
    status = isempty(lacking) ? :present : length(lacking) == length(CORE_SERIES) ? :absent : :partial
    return status, lacking
end

"""
A file that a run reads: its `path`, the `reason` it is read (the option and value that make the run read it, or
"every run") and whether it is `required` (false for a file that the run reads only if it exists).
"""
const InputFile = NamedTuple{(:path, :reason, :required), Tuple{String, String, Bool}}

"""
    required_inputs(options, year; run_dir, series_dir, project_dir)

Every file that a run of `year` with `options` (read_options) reads: the tables in `run_dir` (RUN_DIR), the series
`<name>_<year>.csv` in `series_dir` (TIMESERIES_DIR) and the fuel price file in `project_dir` (PROJECT_DIR). With
overlap_days above 0, each series is also read for `year - 1` and `year + 1` when the folder holds that year's core
series, as plan_overlap (src/year_overlap.jl) decides. A neighboring year with only some of its core series stops
the run (plan_overlap), so all of that year's series are listed as required. line_ratings, which a run reads only if
the year's file exists, is required for the neighboring years when the year's file exists. Returns a Vector of
InputFile, one per path.
"""
function required_inputs(options, year; run_dir, series_dir, project_dir)
    files = InputFile[(path=joinpath(run_dir, f), reason="every run", required=true) for f in RUN_TABLES]
    series_read = [(n, "every run", true) for n in CORE_SERIES]
    for o in OPTIONS
        value = options[o.name]
        inputs = o.inputs(value, options, run_dir)
        isempty(inputs) && continue
        reason = o.name == "fuel_price_file" ? o.name : "$(o.name) $(repr(value))"
        for input in inputs
            if input.where == :series
                push!(series_read, (input.file, reason, input.required))
            else
                root = input.where == :run ? run_dir : project_dir
                push!(files, (path=joinpath(root, input.file), reason=reason, required=input.required))
            end
        end
    end
    days = options["overlap_days"]
    neighbors = Tuple{Int, String}[]
    if days > 0
        for y in (year - 1, year + 1)
            status, _ = core_series_status(series_dir, y)
            status == :present && push!(neighbors, (y, " (overlap_days $(days), $(y))"))
            status == :partial &&
                push!(neighbors, (y, " (overlap_days $(days): the series folder has some of $(y)'s core series, " *
                                     "so the run needs all of $(y)'s series)"))
        end
    end
    for (name, reason, required) in series_read
        path = joinpath(series_dir, "$(name)_$(year).csv")
        push!(files, (path=path, reason=reason, required=required))
        (required || isfile(path)) || continue
        for (y, note) in neighbors
            push!(files, (path=joinpath(series_dir, "$(name)_$(y).csv"), reason=reason * note, required=true))
        end
    end
    return unique(f -> f.path, files)
end

"""
    missing_inputs(files)

The required files of `files` (from required_inputs) that do not exist.
"""
missing_inputs(files) = filter(f -> f.required && !isfile(f.path), files)

"""
    print_missing_inputs(io, files; show_path=identity)

Print `files` (from missing_inputs) grouped by the reason each is read, one path per line, as `show_path` gives it.
"""
function print_missing_inputs(io, files; show_path=identity)
    for reason in unique(f.reason for f in files)
        println(io, "  ", reason, ":")
        for f in files
            f.reason == reason && println(io, "    ", show_path(f.path))
        end
    end
end
