# Runs the model (ACORN.run_script) for each case folder in one Julia process, so that the packages load and compile
# once:
#
#     julia --project=<repository> tests/reference/run_cases.jl <year> <case folder> ...
#
# reference.py writes the folders: each holds simulation.json and env.txt, the environment variables the model reads
# (one KEY=value per line). Each run's printed output (stdout and stderr) goes to log.txt in its folder.
import ACORN

function run_case(dir, year)
    for line in eachline(joinpath(dir, "env.txt"))
        key, value = split(line, "="; limit=2)
        ENV[key] = value
    end
    return open(joinpath(dir, "log.txt"), "w") do log
        redirect_stdio(stdout=log, stderr=log) do
            try
                ACORN.run_script(joinpath(dir, "simulation.json"), year)
            catch e
                showerror(log, e, catch_backtrace())
                return 1
            end
        end
    end
end

let year = parse(Int, ARGS[1]), dirs = ARGS[2:end]
    for dir in dirs
        t = time()
        status = run_case(dir, year)
        println("$(basename(dir)): exit $(status) in $(round(Int, time() - t)) s")
    end
end
