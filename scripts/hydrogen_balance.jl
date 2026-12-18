# Compares the hydrogen that electrolysis of New York's curtailed wind and solar energy could make with the hydrogen
# New York's units burned, by zone and statewide, by month and for the year (ACORN.hydrogen_balance). Writes
# hydrogen_balance.csv into each year folder and prints New York's row for the year. From the repository root:
#
#     julia --project=. scripts/hydrogen_balance.jl [--kwh-per-kg <kWh>] [--lhv] [--types <type,...>]
#         [--electrolyzers <csv>] <year folder> [...]
#
# Each year folder holds zonal.nc. --kwh-per-kg is the electricity electrolysis uses per kg of hydrogen (default 55);
# --lhv counts hydrogen at its lower heating value instead of its higher; --types lists the curtailable types whose
# curtailed energy counts (default wind_onshore,wind_offshore,solar_upv); --electrolyzers is a CSV with columns zone
# and mw, the electrolyzer capacity of each New York zone (a zone it leaves out has none; without it, every curtailed
# MWh counts). docs/outputs.md describes hydrogen_balance.csv.
import ACORN
import CSV

const USAGE = "usage: julia --project=. scripts/hydrogen_balance.jl [--kwh-per-kg <kWh>] [--lhv] " *
              "[--types <type,...>] [--electrolyzers <csv>] <year folder> [...]"

function parse_args(args)
    kw, dirs = Dict{Symbol, Any}(), String[]
    value(i) = i < length(args) ? args[i + 1] : error("$(args[i]) needs a value\n$USAGE")
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--kwh-per-kg"
            kw[:kwh_per_kg] = parse(Float64, value(i))
            i += 2
        elseif a == "--lhv"
            kw[:mmbtu_per_kg] = ACORN.HYDROGEN_LHV_MMBTU_PER_KG
            i += 1
        elseif a == "--types"
            kw[:types] = split(value(i), ",")
            i += 2
        elseif a == "--electrolyzers"
            t = CSV.File(value(i); types=Dict(:zone => String, :mw => Float64))
            kw[:electrolyzer_mw] = Dict(String(r.zone) => r.mw for r in t)
            i += 2
        elseif startswith(a, "--")
            error("unknown option $a\n$USAGE")
        else
            push!(dirs, a)
            i += 1
        end
    end
    isempty(dirs) && error(USAGE)
    return kw, dirs
end

kw, dirs = parse_args(ARGS)
for dir in dirs
    out = ACORN.hydrogen_balance(dir; kw...)
    CSV.write(joinpath(dir, "hydrogen_balance.csv"), out)
    ny = only(filter(r -> r.pool == "NY" && r.period == "year", out))
    println(dir, ": production ", round(ny.production_mmbtu; sigdigits=4), " MMBtu, use ",
            round(ny.use_mmbtu; sigdigits=4), " MMBtu, shortfall ", round(ny.shortfall_no_storage_mmbtu; sigdigits=4),
            " MMBtu without storage and ", round(ny.shortfall_with_storage_mmbtu; sigdigits=4), " with")
end
