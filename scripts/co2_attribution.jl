# Attributes the emissions of New York's consumption in ACORN results folders from average intensities
# (ACORN.regional_co2_results) and applies accounting conventions to them (ACORN.co2_accounting). Writes
# co2_summary.csv, co2_hourly.csv and co2_accounting.csv into each folder:
#
#     julia --project=. scripts/co2_attribution.jl [--conventions <csv>] [--upstream <csv>] <year folder> [...]
#
# Each year folder holds zonal.nc. --conventions replaces the default conventions (ACORN.DEFAULT_CONVENTIONS) with a
# table's; --upstream gives upstream emission factors by fuel (0 without it). docs/outputs.md describes the files and
# the two tables' columns. The script prints the first convention, "study" by default.
import ACORN
import CSV

const USAGE = "usage: julia --project=. scripts/co2_attribution.jl [--conventions <csv>] [--upstream <csv>] " *
              "<year folder> [...]"

function parse_args(args)
    conventions, upstream, dirs = ACORN.DEFAULT_CONVENTIONS, Dict{String, Any}(), String[]
    i = 1
    while i <= length(args)
        a = args[i]
        if a in ("--conventions", "--upstream")
            i < length(args) || error("$a needs a file\n$USAGE")
            a == "--conventions" ? (conventions = ACORN.read_conventions(args[i + 1])) :
                                   (upstream = ACORN.read_upstream(args[i + 1]))
            i += 2
        elseif startswith(a, "--")
            error("unknown option $a\n$USAGE")
        else
            push!(dirs, a)
            i += 1
        end
    end
    isempty(dirs) && error(USAGE)
    isempty(conventions) && error("the conventions table is empty")
    return conventions, upstream, dirs
end

conventions, upstream, dirs = parse_args(ARGS)
for dir in dirs
    res = ACORN.regional_co2_results(dir; upstream)
    summary = ACORN.co2_summary(res)
    accounting = ACORN.co2_accounting(res; conventions)
    CSV.write(joinpath(dir, "co2_summary.csv"), summary)
    CSV.write(joinpath(dir, "co2_hourly.csv"), ACORN.co2_hourly(res))
    CSV.write(joinpath(dir, "co2_accounting.csv"), accounting)
    a, s = accounting[1, :], summary[1, :]
    println("$dir ($(a.convention)): New York's units $(round(Int, a.ny_production_co2e_t)) t CO2e, its ",
            "consumption $(round(Int, a.ny_consumption_co2e_t)) t CO2e ($(round(100 * a.external_share; digits=1))% ",
            "from outside); largest storage energy residual $(round(s.max_storage_energy_residual_mwh; sigdigits=3)) ",
            "MWh, largest balance residual $(round(s.max_balance_residual_mw; sigdigits=3)) MW")
end
