# Runs one year of an ACORN simulation with the ACORN package:
#
#     julia --project=<repository> scripts/run_year.jl <config_path> <year>
#
# as `julia src/FULL_SIMULATION.jl <config_path> <year>` does, with the same environment variables (RUN_DIR,
# PROJECT_DIR, TIMESERIES_DIR, OUTPUT_DIR, RUN_NAME and CLIMATE_SCENARIO; see config.env).
import ACORN

length(ARGS) == 2 || error("usage: julia --project=<repository> scripts/run_year.jl <config_path> <year>")
exit(ACORN.run_script(ARGS[1], parse(Int, ARGS[2])))
