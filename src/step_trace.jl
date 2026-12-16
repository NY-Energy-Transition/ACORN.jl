# The per-step trace of time and memory, step_trace.csv (on the experiment-trace branch only; README.md). After each
# step of the simulation, ACORN appends one line to step_trace.csv and flushes it, so a run that is killed (for instance
# by SLURM at its memory limit, with SIGKILL) leaves the lines of every step it finished. With overlap_days, the warm-up
# steps are traced too: `step` counts every step simulated, and their timestamps fall before the year or window.
#
# The hook is PowerSimulations 0.33.5's `results_channel` keyword of `execute!`, which `execute!` passes to `_execute!`
# (src/simulation/simulation.jl, lines 960-1104). After each problem of each step has been updated, solved, its results
# written to the store and the simulation state updated, `_execute!` calls
# `put!(results_channel, SimulationIntermediateResult(progress_event))` (lines 1089-1091), where the event holds the
# step number, the step's simulation time and `exec_time_s`, the seconds the problem took. The keyword is not in
# `execute!`'s docstring; the comment above the two structs (line 1335) says they "allow a parent process to monitor
# the simulation progress". ACORN passes a `StepTrace`, whose `put!` writes the line on the simulation's own task, so
# nothing runs in parallel with the solve.

const STEP_TRACE_COLUMNS = ["step", "timestamp", "elapsed_seconds", "step_seconds", "rss_gb", "maxrss_gb",
                            "gc_live_gb", "gc_seconds", "update_seconds", "solve_seconds", "update_state_seconds"]

# The sections of PowerSimulations' timer (RUN_SIMULATION_TIMER, whose table ends simulation.log) under
# "Execute <model>" that step_trace.csv splits a step into: "Update <model>" (the parameters' new values), "Solve
# <model>" (the solve and the writing of its results to the store) and "Update State" (the simulation state).
psi_timer_sections(model) = ("Update $(model)", "Solve $(model)", "Update State")

"""
    psi_timer_seconds(model)

The seconds PowerSimulations' timer has counted so far in each of `psi_timer_sections(model)`, or `missing` for a
section it has not entered. `execute!` resets the timer before the first step.
"""
function psi_timer_seconds(model)
    to = PSI.RUN_SIMULATION_TIMER
    path = ("Execute Simulation", "Execute $(model)")
    for name in path
        haskey(to.inner_timers, name) || return fill(missing, 3)
        to = to.inner_timers[name]
    end
    return [haskey(to.inner_timers, s) ? PSI.TimerOutputs.time(to.inner_timers[s]) / 1e9 : missing
            for s in psi_timer_sections(model)]
end

"""
    vmrss_bytes(status_file)

`VmRSS` from a Linux `/proc/<pid>/status` file, in bytes, or `nothing` if the file has no such line.
"""
function vmrss_bytes(status_file)
    for line in eachline(status_file)
        m = match(r"^VmRSS:\s*(\d+)\s*kB", line)
        m === nothing || return parse(Int, m[1]) * 1024
    end
    return nothing
end

"""
    current_rss_bytes()

The process's resident memory now, in bytes. On Linux it is `VmRSS` from /proc/self/status. Elsewhere (macOS,
Windows), or if that line can't be read, it is libuv's `uv_resident_set_memory`, which Julia links (task_info on macOS,
GetProcessMemoryInfo on Windows). Returns `missing` if neither gives a value.
"""
function current_rss_bytes()
    if Sys.islinux() && isfile("/proc/self/status")
        rss = vmrss_bytes("/proc/self/status")
        rss === nothing || return rss
    end
    rss = Ref{Csize_t}(0)
    return ccall(:uv_resident_set_memory, Cint, (Ref{Csize_t},), rss) == 0 ? Int(rss[]) : missing
end

"""
    StepTrace(path, start)

An open step_trace.csv at `path`, with its header written; `start` is the time (from `time()`) that `elapsed_seconds`
counts from. PowerSimulations calls `put!` on it after each step (see the comment at the top of this file).
"""
mutable struct StepTrace
    io::IOStream
    start::Float64
    failed::Bool
    timer_seconds::Dict{String, Vector{Union{Missing, Float64}}}   # by model, psi_timer_seconds at its last step
end

function StepTrace(path::AbstractString, start::Real)
    io = open(path, "w")
    println(io, join(STEP_TRACE_COLUMNS, ","))
    flush(io)
    return StepTrace(io, Float64(start), false, Dict{String, Vector{Union{Missing, Float64}}}())
end

gb(bytes) = round(bytes / 2^30; digits=3)

"""
    step_trace_line(step, timestamp, step_seconds, start, sections)

One line of step_trace.csv, measured now: the step, its simulation time, the seconds since `start`, the step's own
seconds, the process's resident memory now (`current_rss_bytes`), its peak (`Sys.maxrss()`), the bytes the GC counts
as live (`Base.gc_live_bytes()`: live after the last collection plus those allocated since), the GC's total seconds
since Julia started (`Base.gc_time_ns()`) and the step's seconds in each of PowerSimulations' timer sections
(`sections`, in the order of `psi_timer_sections`; empty where `missing`). Memory is in GB of 2^30 bytes.
"""
function step_trace_line(step, timestamp, step_seconds, start, sections=fill(missing, 3))
    rss = current_rss_bytes()
    return join((step, Dates.format(timestamp, dateformat"yyyy-mm-ddTHH:MM:SS"), round(time() - start; digits=2),
                 round(step_seconds; digits=3), rss === missing ? "" : gb(rss), gb(Sys.maxrss()),
                 gb(Base.gc_live_bytes()), round(Base.gc_time_ns() / 1e9; digits=3),
                 (s === missing ? "" : round(s; digits=3) for s in sections)...), ",")
end

# A failure to write the trace is logged once and the simulation goes on: an exception here would reach
# PowerSimulations' `execute!`, which would stop the simulation and mark it failed.
function Base.put!(t::StepTrace, r::PSI.SimulationIntermediateResult)
    t.failed && return
    e = r.progress_event
    try
        now_seconds = psi_timer_seconds(e.model_name)
        before = get(t.timer_seconds, e.model_name, zeros(3))
        t.timer_seconds[e.model_name] = now_seconds
        println(t.io, step_trace_line(e.step, e.timestamp, e.exec_time_s, t.start, now_seconds .- before))
        flush(t.io)
    catch err
        t.failed = true
        @error "Writing step_trace.csv failed; the simulation goes on without it" exception=(err, catch_backtrace())
    end
    return
end

Base.close(t::StepTrace) = close(t.io)
