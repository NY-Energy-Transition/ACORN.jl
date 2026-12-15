# Years with an overlap (the overlap_days option). ACORN simulates each weather year on its own, on a calendar of 8,760
# hours labeled with 2019 timestamps (TIMESTAMPS_2019), from the year's series files `<name>_<year>.csv`, each with
# 8,760 rows and no 29 February. Without an overlap, storage starts the year at its initial level and flexible demand
# with no backlog, and 31 December is only the look-ahead of the year's last step.
#
# With overlap_days n > 0, the model's hours (MODEL_HOURS) run from 24n hours before 1 January to 24n hours after
# 31 December. The hours before are the last 24n rows of the previous year's files and the hours after the first 24n
# rows of the next year's, from the same series folder; they are labeled with the hours before 2019-01-01T00:00 and
# after 2019-12-31T23:00, so the labels run on hour by hour across both boundaries. The simulation starts n days before
# the first step of the year (or of the window that start_step selects), and the year's last step, which starts on
# 31 December, looks ahead into the next year. Every output keeps the year's hours (the window's) only.
#
# A neighboring year whose core series (CORE_SERIES) are all missing from the folder, as for the first or last year of a
# climate experiment, gives no overlap on its side, and timing.json records that. A neighboring year with some of the
# core series and not others stops the run, and so does a missing file of another series that the run reads.

const MAX_OVERLAP_DAYS = 31
const YEAR_HOURS = 8760
# The series every run reads. A neighboring year is present when all of them are in the series folder, absent when none
# is.
const CORE_SERIES = ("hydro", "wind", "solar", "load_baseline", "load_resstock", "load_comstock", "load_ev")
# The large hydro periods of the previous year are numbered p - HYDRO_PERIOD_OFFSET and those of the next year
# p + HYDRO_PERIOD_OFFSET, so that they don't merge with the year's own periods, which keep their numbers (1 to 999).
const HYDRO_PERIOD_OFFSET = 1000

"""
    SeriesYears(dir, year, before, after)

The series folder `dir` of a run of `year`, with `before` hours of `year - 1` before 1 January and `after` hours of
`year + 1` after 31 December (0 for no overlap on that side).
"""
struct SeriesYears
    dir::String
    year::Int
    before::Int
    after::Int
end

series_path(s::SeriesYears, name, year=s.year) = joinpath(s.dir, "$(name)_$(year).csv")
is_year_period(p) = 0 < p < HYDRO_PERIOD_OFFSET

"""
    plan_overlap(dir, year, days)

The overlap of a run of `year` with `days` days of overlap (the overlap_days option), given the series that `dir`
holds for `year - 1` and `year + 1`. Returns a SeriesYears and a Dict for timing.json's `overlap`: `days`,
`previous_year` and `next_year` (the neighboring years used, or nothing), `hours_before` and `hours_after`.
"""
function plan_overlap(dir, year, days)
    (days isa Integer && !(days isa Bool) && 0 <= days <= MAX_OVERLAP_DAYS) ||
        error("overlap_days must be a whole number of days from 0 to $(MAX_OVERLAP_DAYS), not $(repr(days))")
    info = Dict{String, Any}("days" => days)
    hours = Int[]
    for (side, y, key) in (("previous", year - 1, "hours_before"), ("next", year + 1, "hours_after"))
        h = 0
        if days > 0
            missing_files = [n for n in CORE_SERIES if !isfile(joinpath(dir, "$(n)_$(y).csv"))]
            if isempty(missing_files)
                h = 24 * days
            elseif length(missing_files) < length(CORE_SERIES)
                error("overlap_days: $(dir) has some of the series of $(y) but not " *
                      join(["$(n)_$(y).csv" for n in missing_files], ", "))
            else
                println("  overlap_days: no series of $(y) in $(dir), so no overlap with the $(side) year")
            end
        end
        info["$(side)_year"] = h > 0 ? y : nothing
        info[key] = h
        push!(hours, h)
    end
    return SeriesYears(dir, year, hours[1], hours[2]), info
end

"""
    set_model_hours!(s::SeriesYears)

Set MODEL_HOURS to the year's hours with `s.before` hours before them and `s.after` after them.
"""
function set_model_hours!(s::SeriesYears)
    MODEL_HOURS[] = (first(TIMESTAMPS_2019) - Hour(s.before)):Hour(1):(last(TIMESTAMPS_2019) + Hour(s.after))
    return MODEL_HOURS[]
end

function _read_year_csv(path)
    isfile(path) || error("missing input $path")
    df = CSV.read(path, DataFrame)
    nrow(df) == YEAR_HOURS || error("$path has $(nrow(df)) rows; expected $(YEAR_HOURS) (ACORN's 2019 calendar)")
    return df
end

# Rows `rows` of `name`'s file for `year`, with the columns `cols` of the simulated year's file
function _overlap_rows(s::SeriesYears, name, year, cols, rows)
    path = series_path(s, name, year)
    isfile(path) || error("overlap_days: missing input $path (the series of $(year) are in $(s.dir), but not this one)")
    df = _read_year_csv(path)
    absent = setdiff(cols, names(df))
    isempty(absent) || error("$path has no columns $(absent), which $(series_path(s, name)) has")
    return df[rows, cols]
end

"""
    read_series(s::SeriesYears, name)

`<name>_<year>.csv` from the series folder, on the model's hours: with an overlap, the last `s.before` rows of the
previous year's file, then the year's 8,760 rows, then the first `s.after` rows of the next year's file, with the
year's columns. Without an overlap, the year's file as it is.
"""
function read_series(s::SeriesYears, name)
    df = _read_year_csv(series_path(s, name))
    (s.before == 0 && s.after == 0) && return df
    cols = names(df)
    parts = [df]
    s.before > 0 && pushfirst!(parts,
        _overlap_rows(s, name, s.year - 1, cols, (YEAR_HOURS - s.before + 1):YEAR_HOURS))
    s.after > 0 && push!(parts, _overlap_rows(s, name, s.year + 1, cols, 1:s.after))
    return vcat(parts...)
end

"""
    read_hourly_csv(s::SeriesYears, name)

`read_series` without the `datetime` column.
"""
function read_hourly_csv(s::SeriesYears, name)
    df = read_series(s, name)
    "datetime" in names(df) && DataFrames.select!(df, DataFrames.Not("datetime"))
    return df
end

"""
    wrap_rows(df, before, after)

A table of one year's 8,760 hours (the fuel prices, which are the same in every simulated year) on the model's hours:
its last `before` rows, then all its rows, then its first `after` rows.
"""
wrap_rows(df, before, after) = vcat(df[(nrow(df) - before + 1):nrow(df), :], df, df[1:after, :])
