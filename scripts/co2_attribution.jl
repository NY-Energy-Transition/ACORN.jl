# Attributes the CO2 of New York's consumption in ACORN results folders, from average intensities
# (ACORN.regional_co2_results), and writes co2_summary.csv and co2_hourly.csv into each folder:
#
#     julia --project=<repository> scripts/co2_attribution.jl <results dir> [<results dir> ...]
#
# Each results dir is a year's folder with zonal.nc. docs/outputs.md describes the two files.
import ACORN
import CSV

isempty(ARGS) && error("usage: julia --project=<repository> scripts/co2_attribution.jl <results dir> [...]")
for dir in ARGS
    res = ACORN.regional_co2_results(dir)
    summary = ACORN.co2_summary(res)
    CSV.write(joinpath(dir, "co2_summary.csv"), summary)
    CSV.write(joinpath(dir, "co2_hourly.csv"), ACORN.co2_hourly(res))
    s = summary[1, :]
    println("$dir: New York's units $(round(Int, s.ny_production_co2_t)) t, its consumption ",
            "$(round(Int, s.ny_consumption_co2_t)) t ($(round(100 * s.ny_consumption_external_share; digits=1))% ",
            "from outside); conservation residual $(round(s.conservation_residual_t; sigdigits=3)) t, largest ",
            "balance residual $(round(s.max_balance_residual_mw; sigdigits=3)) MW")
end
