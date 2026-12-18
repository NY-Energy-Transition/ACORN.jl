# Energy periods for large hydro (the `hydro_energy_periods` option). A unit with a column in hydro_periods_<YEAR>.csv
# may produce, in each of its periods, the energy its hourly series gives over that period, up to its Pmax in any hour.
# Before the simulation, `peak_shave` splits each period's energy across the period's hours, giving it to the hours of
# highest New York net load first. The unit is then a HydroTurbine fed by a HydroReservoir (HydroPowerSimulations'
# HydroEnergyModelReservoir, with the level in MWh): `period_inflow` makes each step's share of a period arrive in the
# step's first hour of that period, so a step can use energy that earlier steps of the period left unused but not energy
# of later steps; `level_limit` empties the reservoir in the last hour of each period, spilling what is left.
# HydroPowerSimulations applies a reservoir target only at the end of each step's horizon, so ACORN adds that limit
# itself: `ACORNProblem` builds the usual template and then `add_period_ends!`.

"""
    read_hydro_periods(s::SeriesYears, units)

The period of every model hour for each unit in `units` that has a column in hydro_periods_<year>.csv (a datetime
column, then one column of integer period numbers per unit, 8,760 rows). The year's periods keep their numbers, which
must lie in 1 to 999; in the overlap, the previous year's period p becomes p - 1000 and the next year's p + 1000.
Returns a Dict from unit name to the period numbers.
"""
function read_hydro_periods(s::SeriesYears, units)
    path = series_path(s, "hydro_periods")
    isfile(path) || error("hydro_energy_periods is true, but $path does not exist")
    df = read_series(s, "hydro_periods")
    cols = [c for c in names(df) if c != "datetime"]
    unknown = setdiff(cols, units)
    isempty(unknown) || error("$path: columns $(unknown) are not large hydro units of hydro_config.csv")
    periods = Dict(c => Int.(df[!, c]) for c in cols)
    (s.before == 0 && s.after == 0) && return periods
    year_rows = s.before .+ (1:YEAR_HOURS)
    for (c, p) in periods
        all(is_year_period, p) || error("$(path) and its neighboring years: with overlap_days, the periods of " *
                                        "$(c) must lie in 1 to $(HYDRO_PERIOD_OFFSET - 1)")
        p[1:s.before] .-= HYDRO_PERIOD_OFFSET
        p[(last(year_rows) + 1):end] .+= HYDRO_PERIOD_OFFSET
    end
    return periods
end

"""
    period_energy(cf, pmax, period)

The energy (MWh) of each period: the sum over the period's hours of the hourly capacity factor `cf` times `pmax`.
Returns a Dict from period number to (hours, energy).
"""
function period_energy(cf, pmax, period)
    out = Dict{Int, Tuple{Vector{Int}, Float64}}()
    for p in unique(period)
        h = findall(==(p), period)
        out[p] = (h, pmax * sum(cf[h]))
    end
    return out
end

"""
    peak_shave(net, energy, cap)

Split `energy` (MWh) across the hours of `net` (MW), at most `cap` MW in any hour: hour t gets clamp(net[t] - L, 0,
cap), with the level L chosen so that the hours sum to `energy`. The hours of highest net load get the most.
"""
function peak_shave(net, energy, cap)
    n = length(net)
    energy <= 0 && return zeros(n)
    energy > cap * n * (1 + 1e-9) && error("energy $(energy) MWh exceeds $(cap) MW over $(n) hours")
    energy >= cap * n && return fill(cap, n)
    total(level) = sum(clamp.(net .- level, 0.0, cap))
    lo, hi = minimum(net) - cap, maximum(net)          # total(lo) = cap * n > energy >= 0 = total(hi)
    while hi - lo > 1e-7
        mid = (lo + hi) / 2
        total(mid) > energy ? (lo = mid) : (hi = mid)
    end
    return clamp.(net .- (lo + hi) / 2, 0.0, cap)
end

"""
    period_inflow(share, period, interval)

The energy (MWh) arriving in each hour: the sum of the hourly `share` (MW) over each segment of hours that belong to
the same period and the same step of `interval` hours, placed in the segment's first hour.
"""
function period_inflow(share, period, interval)
    n = length(share)
    inflow = zeros(n)
    first_hour = 1
    for t in 2:(n + 1)
        if t > n || period[t] != period[t - 1] || (t - 1) % interval == 0
            inflow[first_hour] = sum(@view share[first_hour:(t - 1)])
            first_hour = t
        end
    end
    return inflow
end

"""
    level_limit(period)

1 in every hour except the last hour of each run of consecutive hours in the same period, where it is 0. A period
split in two runs (the year's last quarter-month, which also holds the first hours of the year in UTC) is emptied at
the end of each.
"""
function level_limit(period)
    lim = ones(length(period))
    for t in eachindex(period)
        (t == lastindex(period) || period[t + 1] != period[t]) && (lim[t] = 0.0)
    end
    return lim
end

# The level limit as a time-series parameter of the reservoirs: PowerSimulations updates every parameter of the model
# at each step, so the limit moves with the horizon. Its series ("level_limit") is 1 or 0; the multiplier is the
# reservoir's maximum level, in per unit of the system base as HydroPowerSimulations keeps the level.
struct HydroLevelLimitParameter <: PSI.TimeSeriesParameter end
struct HydroLevelLimitConstraint <: PSI.ConstraintType end
struct HydroSpillLimitConstraint <: PSI.ConstraintType end
PSI.get_multiplier_value(::HydroLevelLimitParameter, d::PSY.HydroReservoir, ::HydroEnergyModelReservoir) =
    PSY.get_storage_level_limits(d).max / PSY.get_system_base_power(d)

"""
ACORN's decision problem: PowerSimulations' default build, then the period ends of the reservoirs, if the template
has a HydroReservoir model, and the cost on the flows with the neighbors, if `TIE_HURDLE` is above 0
(`add_tie_hurdle!` in neighbors.jl).
"""
struct ACORNProblem <: PSI.DefaultDecisionProblem end

function PSI.build_model!(model::PSI.DecisionModel{ACORNProblem})
    container = PSI.get_optimization_container(model)
    template = PSI.get_template(model)
    sys = PSI.get_system(model)
    PSI.build_impl!(container, template, sys)
    haskey(PSI.get_device_models(template), :HydroReservoir) &&
        add_period_ends!(container, PSI.get_model(template, PSY.HydroReservoir), sys)
    TIE_HURDLE[] > 0 && add_tie_hurdle!(container, sys, TIE_HURDLE[])
    return
end

"""
    add_period_ends!(container, model, sys)

For each reservoir and hour t of the horizon, with p_t its level limit (0 or 1) and E its maximum level: level_t <=
E p_t, and spill_t <= E (1 - p_t). The reservoir empties at the end of each period and spills only then, so energy
left unused in a period is lost at the period's end rather than at an arbitrary hour: without the second limit,
spilling and holding energy beyond the horizon would cost the same.
"""
function add_period_ends!(container, model, sys)
    devices = PSY.get_components(PSY.get_available, PSY.HydroReservoir, sys)
    isempty(devices) && return
    PSI.add_parameters!(container, HydroLevelLimitParameter, devices, model)
    R = PSY.HydroReservoir
    time_steps = PSI.get_time_steps(container)
    names = [PSY.get_name(d) for d in devices]
    level = PSI.get_variable(container, PSI.EnergyVariable(), R)
    spill = PSI.get_variable(container, HydroPowerSimulations.WaterSpillageVariable(), R)
    param = PSI.get_parameter(container, HydroLevelLimitParameter(), R)
    mult = PSI.get_parameter_multiplier_array(container, HydroLevelLimitParameter(), R)
    con_level = PSI.add_constraints_container!(container, HydroLevelLimitConstraint(), R, names, time_steps)
    con_spill = PSI.add_constraints_container!(container, HydroSpillLimitConstraint(), R, names, time_steps)
    jm = PSI.get_jump_model(container)
    for name in names
        p = PSI.get_parameter_column_refs(param, name)
        for t in time_steps
            con_level[name, t] = JuMP.@constraint(jm, level[name, t] <= mult[name, t] * p[t])
            con_spill[name, t] = JuMP.@constraint(jm, spill[name, t] <= mult[name, t] * (1.0 - p[t]))
        end
    end
    return
end
