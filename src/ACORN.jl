"""
ACORN: an hourly production-cost model of New York's grid, built on Sienna (PowerSystems and PowerSimulations).

For now the package runs the model script `src/FULL_SIMULATION.jl` (`run_script`), checks a run's options and lists
the input files it reads (`read_options`, `required_inputs`), holds the thermal formulation `ThermalFullLoadDispatch`,
attributes the emissions of New York's consumption in a run's results under several accounting conventions
(`regional_co2`, `regional_co2_results`, `co2_accounting`), and compares the hydrogen that electrolysis of curtailed
wind and solar energy could make with the hydrogen New York's units burned (`hydrogen_balance`, in `src/queries/`).
docs/package.md sets the order in which the script's parts become the package's functions.
"""
module ACORN

import CSV
import Distributions
using DataFrames: DataFrame, nrow
import Dates
import InfrastructureSystems as IS
import JSON
import JuMP
import NCDatasets
import PowerSimulations as PSI
import PowerSystems as PSY
import TimeSeries

export run_script, regional_co2, regional_co2_results, co2_accounting, hydrogen_balance

const SCRIPT = joinpath(@__DIR__, "FULL_SIMULATION.jl")

include(joinpath("model", "full_load_dispatch.jl"))
include(joinpath("model", "thermal_derating.jl"))
include("options.jl")
include("inputs.jl")
include("regional_co2.jl")
include("regional_co2_results.jl")
include(joinpath("queries", "hydrogen_balance.jl"))
include(joinpath("model", "heat_rate_basis.jl"))   # after hydrogen_balance.jl, whose heating values it takes

# Thrown in place of the script's top-level exit(code), so that the script's exit ends run_script, not the Julia process
struct ScriptExit <: Exception
    code::Int
end
_end_run(ex) = Meta.isexpr(ex, :call) && ex.args[1] === :exit ?
    :(throw($ScriptExit($(length(ex.args) > 1 ? ex.args[2] : 0)))) : ex

"""
    run_script(config_path, year) -> Int

Run `src/FULL_SIMULATION.jl` for `year` with the run options in `config_path` (a simulation.json), as
`julia src/FULL_SIMULATION.jl config_path year` would, and return its exit code. The script reads the environment
variables RUN_DIR, PROJECT_DIR, TIMESERIES_DIR, OUTPUT_DIR, RUN_NAME and CLIMATE_SCENARIO (config.env).

The script runs in `Main`, as `julia SCRIPT` runs it, and its names stay there. Run in another module, it would build
the same model with its parts in another order. PowerSimulations keeps the template's device models in a Dict keyed by
each type's printed name, which depends on whether `Main` has `using` for the type's package, and where a step has
several optimal solutions, the order can change the one the solver returns.
"""
function run_script(config_path::AbstractString, year::Integer)
    saved = copy(ARGS)
    empty!(ARGS)
    append!(ARGS, [String(config_path), string(year)])
    try
        Base.include(_end_run, Main, SCRIPT)
    catch e
        err = e isa LoadError ? e.error : e
        err isa ScriptExit && return err.code
        rethrow()
    finally
        empty!(ARGS)
        append!(ARGS, saved)
    end
    return 0
end

end
