# Flexible demand (the `flexible_demand` option), following GenX's flexible demand. A fraction of each load bus's EV
# charging (the `ev` load component) and of the load that residential heat pumps add (`res`) can be served up to
# `max_advance_hours` earlier or `max_delay_hours` later than its series gives. Each pair of load bus and flexible
# component is one ShiftablePowerLoad, named `flex_<component>_<bus>` and modeled with ACORN's formulation
# `FlexibleLoadShift`. For one device, in hour t of a step's horizon (t = 1, ..., T), let f_t be its flexible profile
# (the fraction times the component's part of the bus's load, before distributed PV and small hydro are subtracted),
# F the largest f_t of the year, L_t the bus's load as built (after that subtraction and the clamp at 0),
# D = max_delay_hours and A = max_advance_hours:
#
#   d_t >= 0, load taken out of hour t:      d_t <= f_t, and the devices at a bus together take out at most L_t
#   r_t >= 0, load added in hour t:          r_t <= F
#   s_t, the backlog (free):                 s_t = s_{t-1} + d_t - r_t; positive is load owed, negative load served
#                                            early
#   delay:                                   r_{t+1} + ... + r_{t+D} >= s_t
#   advance:                                 d_{t+1} + ... + d_{t+A} >= -s_t
#
# The bus's load in hour t is L_t minus its devices' d_t plus their r_t. Load served later is taken out of its hour (d)
# and added later (r); load served early is added first (r) and taken out of its own hour later (d). The windows are
# cut at the end of the horizon, so the backlog is 0 in the horizon's last hour. The backlog at the end of a step's
# interval carries into the next step as s_0, an initial condition that PowerSimulations updates between steps
# (InterProblemChronology), as it does a storage unit's level. The next step requires r_1 + ... + r_D >= s_0 and
# d_1 + ... + d_A >= -s_0. This is an approximation: only the windows of the interval's last hour are carried. The
# delay windows of the D - 1 hours before it also reach into the next step and are not carried, so load taken out in
# those hours can be added up to D - 1 hours later than its window allows (and load served early can be taken out up
# to A - 1 hours later).

# NYSERDA's values for 2040 (Current Policy case), as the GenX team passed them on, used for a component or field that
# simulation.json leaves out. NYSERDA gives the same values for 2050. For 2030 and 2035 it gives an EV fraction of
# 0.125 with 6-hour windows, and a residential heating fraction written as "0.033%" with 4-hour windows: as written, a
# fraction of 0.00033, or 0.033 if the percent sign is a slip.
const FLEX_COMPONENTS = ("ev", "res")
const FLEX_DEFAULTS = Dict(
    "ev" => (fraction=0.20, max_advance_hours=6, max_delay_hours=6),
    "res" => (fraction=0.10, max_advance_hours=4, max_delay_hours=4),
)
const FLEX_FIELDS = ("fraction", "max_advance_hours", "max_delay_hours")

# Each MWh taken out of its hour (d_t), whether it is served later or was served earlier, costs FLEX_SHIFT_COST $.
# Without a cost, moving load between hours of equal cost would change nothing in the objective, and the solver could
# return any of those solutions.
const FLEX_SHIFT_COST = 0.01

"""
    flexible_demand_settings(spec, horizon)

Read the settings of each flexible component (`ev`, `res`) from `spec`, simulation.json's `flexible_demand` object
(`nothing` when the key is absent). A component or field that `spec` leaves out takes its value from FLEX_DEFAULTS.
Stops with an error on an unknown component or field, a `fraction` outside [0, 1], or a window
(`max_advance_hours`, `max_delay_hours`) that is not a whole number of hours from 0 to `horizon` - 1. Returns a Dict
from component to (fraction, max_advance_hours, max_delay_hours).
"""
function flexible_demand_settings(spec, horizon)
    spec === nothing && (spec = Dict{String, Any}())
    spec isa AbstractDict || error("flexible_demand must be an object whose keys are \"ev\", \"res\" or both")
    unknown = setdiff(collect(keys(spec)), collect(FLEX_COMPONENTS))
    isempty(unknown) ||
        error("flexible_demand: unknown component(s) $(join(unknown, ", ")); the flexible components are ev and res")
    settings = Dict{String, NamedTuple{(:fraction, :max_advance_hours, :max_delay_hours), Tuple{Float64, Int, Int}}}()
    for c in FLEX_COMPONENTS
        s = get(spec, c, Dict{String, Any}())
        s isa AbstractDict ||
            error("flexible_demand.$(c) must be an object with any of the keys $(join(FLEX_FIELDS, ", "))")
        bad = setdiff(collect(keys(s)), collect(FLEX_FIELDS))
        isempty(bad) ||
            error("flexible_demand.$(c): unknown key(s) $(join(bad, ", ")); the keys are $(join(FLEX_FIELDS, ", "))")
        default = FLEX_DEFAULTS[c]
        fraction = get(s, "fraction", default.fraction)
        (fraction isa Real && !(fraction isa Bool) && 0 <= fraction <= 1) ||
            error("flexible_demand.$(c).fraction must be a number from 0 to 1, not $(repr(fraction))")
        hours = Int[]
        for k in ("max_advance_hours", "max_delay_hours")
            h = get(s, k, getproperty(default, Symbol(k)))
            (h isa Integer && !(h isa Bool) && 0 <= h < horizon) ||
                error("flexible_demand.$(c).$(k) must be a whole number of hours from 0 to $(horizon - 1), shorter " *
                      "than the horizon ($(horizon) h), not $(repr(h))")
            push!(hours, h)
        end
        settings[c] = (fraction=Float64(fraction), max_advance_hours=hours[1], max_delay_hours=hours[2])
    end
    return settings
end

"""
    add_flexible_demand!(sys, settings, component_load, bus_load, bus_zone, base_power)

Add a ShiftablePowerLoad `flex_<component>_<bus>` for each component whose fraction in `settings` is positive, at each
load bus where the component's load and the bus's load each exceed 0 in at least one hour. `component_load[(component,
bus)]` is the component's part of the bus's load (MW, over the model's hours) and `bus_load[bus]` the bus's load after
distributed PV and small hydro are subtracted, before the clamp at 0. A device has two series: "max_active_power", its
flexible profile f_t as a fraction of its largest value F (the device's max_active_power), and "bus_load", the bus's
clamped load as a fraction of its largest value (kept in the device's ext as "bus_load_max_mw"). Returns one row per
device: device, component, bus, zone, capacity_mw (F), fraction, max_advance_hours, max_delay_hours.
"""
function add_flexible_demand!(sys, settings, component_load, bus_load, bus_zone, base_power)
    rows = DataFrame(device=String[], component=String[], bus=Int[], zone=String[], capacity_mw=Float64[],
                     fraction=Float64[], max_advance_hours=Int[], max_delay_hours=Int[])
    for c in FLEX_COMPONENTS, b in sort(collect(keys(bus_load)))
        s = settings[c]
        (s.fraction > 0 && haskey(component_load, (c, b))) || continue
        f = s.fraction .* max.(component_load[(c, b)], 0.0)
        load = max.(bus_load[b], 0.0)
        cap, load_max = maximum(f), maximum(load)
        (cap > 0 && load_max > 0) || continue
        name = "flex_$(c)_$(b)"
        bus = first(PSY.get_components(x -> PSY.get_number(x) == b, PSY.ACBus, sys))
        # load_balance_time_horizon is not used by FlexibleLoadShift, which reads its windows from ext
        device = PSY.ShiftablePowerLoad(; name=name, available=true, bus=bus, active_power=0.0,
            active_power_limits=(min=0.0, max=cap / base_power), reactive_power=0.0,
            max_active_power=cap / base_power, max_reactive_power=0.0, base_power=base_power,
            load_balance_time_horizon=max(1, s.max_delay_hours),
            operation_cost=PSY.LoadCost(; variable=PSY.CostCurve(PSY.LinearCurve(0.0)), fixed=0.0),
            ext=Dict{String, Any}("component" => c, "max_advance_hours" => s.max_advance_hours,
                                  "max_delay_hours" => s.max_delay_hours, "bus_load_max_mw" => load_max))
        PSY.add_component!(sys, device)
        PSY.add_time_series!(sys, device, PSY.SingleTimeSeries("max_active_power",
            TimeArray(model_hours(), f ./ cap); scaling_factor_multiplier=PSY.get_max_active_power))
        PSY.add_time_series!(sys, device, PSY.SingleTimeSeries("bus_load",
            TimeArray(model_hours(), load ./ load_max)))
        push!(rows, (name, c, b, string(bus_zone[b]), cap, s.fraction, s.max_advance_hours, s.max_delay_hours))
    end
    return rows
end

###############################################################################
# The formulation, through PowerSimulations' interface for device formulations
###############################################################################

struct FlexibleLoadShift <: PSI.AbstractLoadFormulation end

# d_t, r_t and s_t; their results are in MW (d, r) and MWh (s)
struct FlexLoadDeferred <: PSI.VariableType end
struct FlexLoadAdded <: PSI.VariableType end
struct FlexLoadBacklog <: PSI.VariableType end
PSI.convert_result_to_natural_units(::Type{<:Union{FlexLoadDeferred, FlexLoadAdded, FlexLoadBacklog}}) = true

# L_t, the bus's load; f_t is PowerSimulations' ActivePowerTimeSeriesParameter
struct FlexBusLoadParameter <: PSI.TimeSeriesParameter end
PSI.convert_result_to_natural_units(::Type{FlexBusLoadParameter}) = true

struct FlexLoadProfileLimitConstraint <: PSI.ConstraintType end
struct FlexLoadBusLimitConstraint <: PSI.ConstraintType end
struct FlexLoadBacklogConstraint <: PSI.ConstraintType end
struct FlexLoadDelayConstraint <: PSI.ConstraintType end
struct FlexLoadAdvanceConstraint <: PSI.ConstraintType end
struct FlexLoadCarriedDelayConstraint <: PSI.ConstraintType end
struct FlexLoadCarriedAdvanceConstraint <: PSI.ConstraintType end

# s_0, the backlog carried from the end of the previous step's interval (0 in the first step)
struct InitialFlexLoadBacklog <: PSI.InitialConditionType end

const _FlexVariable = Union{FlexLoadDeferred, FlexLoadAdded, FlexLoadBacklog}
PSI.get_variable_binary(::_FlexVariable, ::Type{PSY.ShiftablePowerLoad}, ::FlexibleLoadShift) = false
PSI.get_variable_lower_bound(::Union{FlexLoadDeferred, FlexLoadAdded}, ::PSY.ShiftablePowerLoad, ::FlexibleLoadShift) =
    0.0
PSI.get_variable_upper_bound(::Union{FlexLoadDeferred, FlexLoadAdded}, d::PSY.ShiftablePowerLoad, ::FlexibleLoadShift) =
    PSY.get_max_active_power(d)
# In the power balance, load taken out (d) is a negative load and load added (r) a positive one
PSI.get_variable_multiplier(::FlexLoadDeferred, ::Type{PSY.ShiftablePowerLoad}, ::FlexibleLoadShift) = 1.0
PSI.get_variable_multiplier(::FlexLoadAdded, ::Type{PSY.ShiftablePowerLoad}, ::FlexibleLoadShift) = -1.0

PSI.get_default_time_series_names(::Type{PSY.ShiftablePowerLoad}, ::Type{FlexibleLoadShift}) =
    Dict{Type{<:PSI.TimeSeriesParameter}, String}(PSI.ActivePowerTimeSeriesParameter => "max_active_power",
                                                  FlexBusLoadParameter => "bus_load")
PSI.get_default_attributes(::Type{PSY.ShiftablePowerLoad}, ::Type{FlexibleLoadShift}) = Dict{String, Any}()
PSI.get_multiplier_value(::PSI.ActivePowerTimeSeriesParameter, d::PSY.ShiftablePowerLoad, ::FlexibleLoadShift) =
    PSY.get_max_active_power(d)
PSI.get_multiplier_value(::FlexBusLoadParameter, d::PSY.ShiftablePowerLoad, ::FlexibleLoadShift) =
    PSY.get_ext(d)["bus_load_max_mw"] / PSY.get_system_base_power(d)

PSI.get_initial_conditions_device_model(::PSI.OperationModel,
                                        model::PSI.DeviceModel{PSY.ShiftablePowerLoad, FlexibleLoadShift}) = model
PSI.initial_condition_default(::InitialFlexLoadBacklog, ::PSY.ShiftablePowerLoad, ::FlexibleLoadShift) = 0.0
PSI.initial_condition_variable(::InitialFlexLoadBacklog, ::PSY.ShiftablePowerLoad, ::FlexibleLoadShift) =
    FlexLoadBacklog()

# Between steps, s_0 becomes the backlog at the end of the previous step's interval, which the simulation state holds
# (as HydroPowerSimulations updates InitialReservoirVolume)
function PSI.update_initial_conditions!(
    ics::Vector{T},
    state::PSI.SimulationState,
    ::Dates.Millisecond,
) where {
    T <: Union{
        PSI.InitialCondition{InitialFlexLoadBacklog, Float64},
        PSI.InitialCondition{InitialFlexLoadBacklog, JuMP.VariableRef},
        PSI.InitialCondition{InitialFlexLoadBacklog, Nothing},
    },
}
    for ic in ics
        backlog = PSI.get_system_state_value(state, FlexLoadBacklog(), PSI.get_component_type(ic))
        PSI.set_ic_quantity!(ic, backlog[PSI.get_component_name(ic)])
    end
    return
end

function PSI.construct_device!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    ::PSI.ArgumentConstructStage,
    model::PSI.DeviceModel{PSY.ShiftablePowerLoad, FlexibleLoadShift},
    network_model::PSI.NetworkModel{<:PSI.PM.AbstractActivePowerModel},
)
    devices = PSI.get_available_components(model, sys)
    for V in (FlexLoadDeferred, FlexLoadAdded, FlexLoadBacklog)
        PSI.add_variables!(container, V, devices, FlexibleLoadShift())
    end
    PSI.add_parameters!(container, PSI.ActivePowerTimeSeriesParameter, devices, model)
    PSI.add_parameters!(container, FlexBusLoadParameter, devices, model)
    PSI.add_initial_condition!(container, devices, FlexibleLoadShift(), InitialFlexLoadBacklog())
    PSI.add_to_expression!(container, PSI.ActivePowerBalance, FlexLoadDeferred, devices, model, network_model)
    PSI.add_to_expression!(container, PSI.ActivePowerBalance, FlexLoadAdded, devices, model, network_model)
    return
end

function PSI.construct_device!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    ::PSI.ModelConstructStage,
    model::PSI.DeviceModel{PSY.ShiftablePowerLoad, FlexibleLoadShift},
    network_model::PSI.NetworkModel{<:PSI.PM.AbstractActivePowerModel},
)
    add_flexible_demand_constraints!(container, PSI.get_available_components(model, sys))
    return
end

"""
    add_flexible_demand_constraints!(container, devices)

Add the constraints of FlexibleLoadShift (see the top of this file): the limits on d_t, the backlog balance, the delay
and advance windows within the horizon and for the carried backlog, and the cost on d_t. The windows are counted in
time steps, so the model must be hourly.
"""
function add_flexible_demand_constraints!(container, devices)
    D = PSY.ShiftablePowerLoad
    PSI.get_resolution(container) == Dates.Millisecond(Dates.Hour(1)) ||
        error("flexible_demand counts its windows in hours, so the model's resolution must be 1 hour")
    time_steps = PSI.get_time_steps(container)
    T = last(time_steps)
    jm = PSI.get_jump_model(container)
    names = [PSY.get_name(dev) for dev in devices]
    advance = Dict(PSY.get_name(dev) => PSY.get_ext(dev)["max_advance_hours"] for dev in devices)
    delay = Dict(PSY.get_name(dev) => PSY.get_ext(dev)["max_delay_hours"] for dev in devices)
    d = PSI.get_variable(container, FlexLoadDeferred(), D)
    r = PSI.get_variable(container, FlexLoadAdded(), D)
    s = PSI.get_variable(container, FlexLoadBacklog(), D)
    s0 = Dict(PSI.get_component_name(ic) => PSI.get_value(ic)
              for ic in PSI.get_initial_condition(container, InitialFlexLoadBacklog(), D))

    # d_t <= f_t
    f = PSI.get_parameter(container, PSI.ActivePowerTimeSeriesParameter(), D)
    f_mult = PSI.get_parameter_multiplier_array(container, PSI.ActivePowerTimeSeriesParameter(), D)
    con = PSI.add_constraints_container!(container, FlexLoadProfileLimitConstraint(), D, names, time_steps)
    for n in names
        p = PSI.get_parameter_column_refs(f, n)
        for t in time_steps
            con[n, t] = JuMP.@constraint(jm, d[n, t] <= f_mult[n, t] * p[t])
        end
    end

    # The devices at a bus together take out at most the bus's load, so that the bus's load stays at or above 0
    at_bus = Dict{String, Vector{String}}()
    for dev in devices
        push!(get!(at_bus, string(PSY.get_number(PSY.get_bus(dev))), String[]), PSY.get_name(dev))
    end
    buses = sort(collect(keys(at_bus)); by=b -> parse(Int, b))
    load = PSI.get_parameter(container, FlexBusLoadParameter(), D)
    load_mult = PSI.get_parameter_multiplier_array(container, FlexBusLoadParameter(), D)
    con = PSI.add_constraints_container!(container, FlexLoadBusLimitConstraint(), D, buses, time_steps)
    for b in buses
        n1 = first(at_bus[b])
        p = PSI.get_parameter_column_refs(load, n1)
        for t in time_steps
            con[b, t] = JuMP.@constraint(jm, sum(d[n, t] for n in at_bus[b]) <= load_mult[n1, t] * p[t])
        end
    end

    # s_t = s_{t-1} + d_t - r_t
    con = PSI.add_constraints_container!(container, FlexLoadBacklogConstraint(), D, names, time_steps)
    for n in names, t in time_steps
        previous = t == first(time_steps) ? s0[n] : s[n, t - 1]
        con[n, t] = JuMP.@constraint(jm, s[n, t] == previous + d[n, t] - r[n, t])
    end

    # The windows, cut at the end of the horizon
    con_delay = PSI.add_constraints_container!(container, FlexLoadDelayConstraint(), D, names, time_steps)
    con_advance = PSI.add_constraints_container!(container, FlexLoadAdvanceConstraint(), D, names, time_steps)
    for n in names, t in time_steps
        con_delay[n, t] = JuMP.@constraint(jm, sum(r[n, e] for e in (t + 1):min(t + delay[n], T)) >= s[n, t])
        con_advance[n, t] = JuMP.@constraint(jm, sum(d[n, e] for e in (t + 1):min(t + advance[n], T)) >= -s[n, t])
    end

    # The carried backlog: owed load is added within D hours of the step's start, and load served early is taken out
    # within A hours. With a delay window of 0 the previous step's windows already keep s_0 at or below 0, and with an
    # advance window of 0 at or above 0, so no carried constraint is needed.
    for (C, window, x, sign) in ((FlexLoadCarriedDelayConstraint, delay, r, 1.0),
                                 (FlexLoadCarriedAdvanceConstraint, advance, d, -1.0))
        carried = [n for n in names if window[n] > 0]
        isempty(carried) && continue
        con = PSI.add_constraints_container!(container, C(), D, carried)
        for n in carried
            con[n] = JuMP.@constraint(jm, sum(x[n, e] for e in 1:min(window[n], T)) >= sign * s0[n])
        end
    end

    # FLEX_SHIFT_COST $/MWh on d_t, which is in per unit of the system base, over hourly steps
    cost = FLEX_SHIFT_COST * PSI.get_base_power(container)
    for n in names, t in time_steps
        PSI.add_to_objective_invariant_expression!(container, cost * d[n, t])
    end
    return
end

"""
    export_flexible_demand(res, path, devices)

Write `flexible_demand.csv`, one row per device: `device`, `component` (`ev` or `res`), `bus` (number), `zone`,
`capacity_mw` (F, the device's largest flexible load over the run), `fraction`, `max_advance_hours`,
`max_delay_hours`, and, over the output hours (the year's, or the window's), `deferred_mwh`, the energy the device took
out of its hours (the sum of d_t); `added_mwh`, the energy it added (the sum of r_t); and `backlog_end_mwh`, its
backlog after the last output hour, which is usually not 0, since the last step's interval ends before its horizon.
Without overlap_days, the first step starts with no backlog, so `deferred_mwh` - `added_mwh` = `backlog_end_mwh`. With
it, the year (or window) starts with the backlog B0 that the warm-up steps leave, so `deferred_mwh` - `added_mwh` =
`backlog_end_mwh` - B0. Returns `deferred_mwh` summed by component: the energy that flexible demand moved out of its
hour, earlier or later.
"""
function export_flexible_demand(res, path, devices)
    out = copy(devices)
    for (key, col) in (("FlexLoadDeferred__ShiftablePowerLoad", :deferred_mwh),
                       ("FlexLoadAdded__ShiftablePowerLoad", :added_mwh))
        total = DataFrames.combine(DataFrames.groupby(_read_long(res, key), :name), :value => sum => :value)
        by_name = Dict(zip(total.name, total.value))
        out[!, col] = [get(by_name, n, 0.0) for n in out.device]
    end
    backlog = _read_long(res, "FlexLoadBacklog__ShiftablePowerLoad")
    last_hour = maximum(backlog.DateTime)
    final = filter(r -> r.DateTime == last_hour, backlog)
    by_name = Dict(zip(final.name, final.value))
    out.backlog_end_mwh = [get(by_name, n, 0.0) for n in out.device]
    CSV.write(joinpath(path, "flexible_demand.csv"), out)
    shifted = Dict(c => sum(out.deferred_mwh[out.component .== c]; init=0.0) for c in FLEX_COMPONENTS)
    println("Flexible demand: $(nrow(out)) devices moved " *
            join(["$(c) $(round(shifted[c]; digits=1)) MWh" for c in FLEX_COMPONENTS], " and ") *
            " out of their hours, and added $(round(sum(out.added_mwh); digits=1)) MWh")
    return shifted
end
