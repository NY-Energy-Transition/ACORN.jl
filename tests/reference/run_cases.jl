# Runs src/FULL_SIMULATION.jl for each case folder in one Julia process, so that the packages load and compile once:
#
#     julia --project=<repository> tests/reference/run_cases.jl <year> <case folder> ...
#
# reference.py writes the folders: each holds simulation.json and env.txt, the environment variables the script reads
# (one KEY=value per line). Each run's printed output (stdout and stderr) goes to log.txt in its folder.
#
# The script runs in Main, as `julia src/FULL_SIMULATION.jl` runs it. Run in another module, it builds the same model
# with its parts in another order: PowerSimulations keeps the template's device models in a Dict keyed by each type's
# printed name, which depends on whether Main has `using` for the type's package. Where a step has several optimal
# solutions, the order can change the one the solver returns.
const SCRIPT = joinpath(dirname(dirname(@__DIR__)), "src", "FULL_SIMULATION.jl")

# The script's top-level exit(code) ends the run instead of Julia
struct ScriptExit <: Exception
    code::Int
end
end_run(ex) = Meta.isexpr(ex, :call) && ex.args[1] === :exit ?
    :(throw(ScriptExit($(length(ex.args) > 1 ? ex.args[2] : 0)))) : ex

function run_case(dir, year)
    for line in eachline(joinpath(dir, "env.txt"))
        key, value = split(line, "="; limit=2)
        ENV[key] = value
    end
    empty!(ARGS)
    append!(ARGS, [joinpath(dir, "simulation.json"), year])
    return open(joinpath(dir, "log.txt"), "w") do log
        redirect_stdio(stdout=log, stderr=log) do
            try
                Base.include(end_run, Main, SCRIPT)
                return 0
            catch e
                err = e isa LoadError ? e.error : e
                err isa ScriptExit && return err.code
                showerror(log, e, catch_backtrace())
                return 1
            end
        end
    end
end

let year = ARGS[1], dirs = ARGS[2:end]
    for dir in dirs
        t = time()
        status = run_case(dir, year)
        println("$(basename(dir)): exit $(status) in $(round(Int, time() - t)) s")
    end
end
