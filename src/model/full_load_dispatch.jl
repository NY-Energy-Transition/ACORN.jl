# thermal_formulation "full_load_dispatch": thermal units without commitment variables, each MWh priced at the unit's
# heat rate at full output, and a floor with ramp limits for units that must keep running.

"""
    ThermalFullLoadDispatch

A dispatch formulation for thermal units, with no commitment variables, built on the variables and constraints of
PowerSimulations' dispatch formulations (as ThermalDispatchNoMin is):
- Each MWh costs the unit's heat rate at full output, `HeatRateLM_1 + HeatRateLM_0 / Pmax` in MMBtu/MWh
  (`full_load_heat_rate`), times its fuel price, and its fuel use (`FuelConsumptionExpression`) is at the same rate. The
  unit keeps its heat-rate curve `LinearCurve(HeatRateLM_1, HeatRateLM_0)`. Without commitment variables,
  PowerSimulations would charge only the curve's slope, and the curve's constant term not at all. At full output this
  rate charges what the curve gives there; below it, the rate charges what the unit would burn running at full output
  for that share of the hour and off for the rest. The build stops if a unit's rate is not positive.
- A unit whose `must_run` is set produces at least its `active_power_limits.min` in every hour, and its output changes
  from one hour to the next by at most its `ramp_limits`, starting from its `active_power` before the first step
  (`set_floors!` sets the three). Any other unit runs from 0 to its `active_power_limits.max`.
- With thermal_derating, a unit with a `max_active_power` series (`DERATING_SERIES`), its available share of its
  capacity in each hour, produces at most its capacity times the series less its upward reserves and, if it has a
  floor, at least its floor times the series plus its downward reserves (src/model/thermal_derating.jl). The device
  model names the series for PowerSimulations' `ActivePowerTimeSeriesParameter`; `attach_derating!` moves a derated
  unit's floor out of `active_power_limits.min`.

It supports the active-power network models (PTDF, copper plate, area balance), and units that burn fuel on a linear
curve (`FuelCurve{LinearCurve}`, ACORN's fuel-burning units) or burn none (such as the Shed_ units, whose cost is a
`CostCurve`).
"""
struct ThermalFullLoadDispatch <: PSI.AbstractThermalDispatchFormulation end

"""
    full_load_heat_rate(heat_rate_slope, no_load, pmax)

The heat rate at full output, in MMBtu/MWh, of a unit that burns `no_load + heat_rate_slope * p` MMBtu/h at `p` MW
when it runs: `heat_rate_slope + no_load / pmax`, or `heat_rate_slope` for a unit without capacity. A fitted curve's
`no_load` can be negative.
"""
full_load_heat_rate(heat_rate_slope, no_load, pmax) =
    pmax > 0 ? heat_rate_slope + no_load / pmax : Float64(heat_rate_slope)

# The same, for unit `name`; a rate that is not positive stops the run
function _positive_rate(name, heat_rate_slope, no_load, pmax)
    rate = full_load_heat_rate(heat_rate_slope, no_load, pmax)
    rate > 0 || error("full_load_dispatch: the heat rate at full output of $(name) is $(rate) MMBtu/MWh " *
                      "(HeatRateLM_1 $(heat_rate_slope), HeatRateLM_0 $(no_load), Pmax $(pmax) MW); it must be " *
                      "positive")
    return rate
end

# The unit's heat rate at full output in MMBtu per MWh, from its FuelCurve. Its Pmax in MW comes from the stored field
# (in the unit's own base) so that it does not depend on the system's units setting.
function full_load_heat_rate(d::PSY.ThermalGen, cost::PSY.FuelCurve{PSY.LinearCurve})
    PSY.get_power_units(cost) == PSY.UnitSystem.NATURAL_UNITS ||
        error("full_load_dispatch: the fuel curve of $(PSY.get_name(d)) is not in natural units")
    data = PSY.get_function_data(PSY.get_value_curve(cost))
    pmax = d.active_power_limits.max * PSY.get_base_power(d)
    return _positive_rate(PSY.get_name(d), PSY.get_proportional_term(data), PSY.get_constant_term(data), pmax)
end

# The rate in fuel per unit of the system's power (MMBtu per system-base MWh)
function _full_load_rate_per_unit(container, d, cost)
    return PSI.get_proportional_cost_per_system_unit(full_load_heat_rate(d, cost), PSY.get_power_units(cost),
                                                     PSI.get_base_power(container), PSY.get_base_power(d))
end

_must_run(::Type{T}, devices) where {T} = IS.FlattenIteratorWrapper(T, [filter(PSY.get_must_run, collect(devices))])

# The variable's lower bound is PowerSimulations' for thermal formulations, active_power_limits.min for a must_run unit
# and 0 otherwise, and the limits constraint matches it.
PSI.get_min_max_limits(device, ::Type{PSI.ActivePowerVariableLimitsConstraint}, ::Type{ThermalFullLoadDispatch}) =
    (min=PSY.get_must_run(device) ? PSY.get_active_power_limits(device).min : 0.0,
     max=PSY.get_active_power_limits(device).max)

# Initializing a model (initialize_model) solves the same formulation.
PSI.get_initial_conditions_device_model(::PSI.OperationModel, ::PSI.DeviceModel{T, ThermalFullLoadDispatch}) where {
    T <: PSY.ThermalGen} = PSI.DeviceModel(T, ThermalFullLoadDispatch)

# Fuel use at the full-output rate. PowerSimulations' own method adds the curve's slope only; for a fuel price series
# the objective is this expression times the price (_add_time_varying_fuel_variable_cost!), so it sets the cost too.
function PSI.add_to_expression!(
    container::PSI.OptimizationContainer,
    ::Type{T},
    ::Type{U},
    devices::IS.FlattenIteratorWrapper{V},
    ::PSI.DeviceModel{V, W},
) where {T <: PSI.FuelConsumptionExpression, U <: PSI.ActivePowerVariable, V <: PSY.ThermalGen,
         W <: ThermalFullLoadDispatch}
    variable = PSI.get_variable(container, U(), V)
    expression = PSI.get_expression(container, T(), V)
    dt = Dates.value(PSI.get_resolution(container)) / PSI.MILLISECONDS_IN_HOUR
    for d in devices
        cost = PSI._get_variable_if_exists(PSY.get_operation_cost(d))
        cost isa PSY.FuelCurve || continue
        cost isa PSY.FuelCurve{PSY.LinearCurve} ||
            error("full_load_dispatch supports linear heat-rate curves only; $(PSY.get_name(d)) has $(typeof(cost))")
        rate = _full_load_rate_per_unit(container, d, cost)
        name = PSY.get_name(d)
        for t in PSI.get_time_steps(container)
            JuMP.add_to_expression!(expression[name, t], rate * dt, variable[name, t])
        end
    end
    return
end

# The objective's fuel cost at the full-output rate: with a fuel price series, the fuel expression above times the
# price; with a constant price, the rate times the price.
function PSI._add_variable_cost_to_objective!(
    container::PSI.OptimizationContainer,
    ::T,
    component::PSY.ThermalGen,
    cost_function::PSY.FuelCurve{PSY.LinearCurve},
    ::U,
) where {T <: PSI.ActivePowerVariable, U <: ThermalFullLoadDispatch}
    rate = _full_load_rate_per_unit(container, component, cost_function)
    PSI._add_fuel_linear_variable_cost!(container, T(), component, rate, PSY.get_fuel_cost(cost_function))
    return
end

# PowerSimulations' dispatch constructors, then an initial output for each must_run unit (its active_power, updated
# from the last realized hour after each step) and its ramp limits. Only must_run units get them: PowerSimulations
# updates the initial output of any other thermal unit from a commitment variable that dispatch formulations lack.
function PSI.construct_device!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    stage::PSI.ArgumentConstructStage,
    model::PSI.DeviceModel{T, ThermalFullLoadDispatch},
    network_model::PSI.NetworkModel{<:PSI.PM.AbstractActivePowerModel},
) where {T <: PSY.ThermalGen}
    invoke(PSI.construct_device!,
           Tuple{PSI.OptimizationContainer, PSY.System, PSI.ArgumentConstructStage,
                 PSI.DeviceModel{T, <:PSI.AbstractThermalDispatchFormulation}, typeof(network_model)},
           container, sys, stage, model, network_model)
    floored = _must_run(T, PSI.get_available_components(model, sys))
    isempty(floored) || PSI.add_initial_condition!(container, floored, ThermalFullLoadDispatch(), PSI.DevicePower())
    _add_derating_parameters!(container, sys, model)
    return
end

function PSI.construct_device!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    stage::PSI.ModelConstructStage,
    model::PSI.DeviceModel{T, ThermalFullLoadDispatch},
    network_model::PSI.NetworkModel{<:PSI.PM.AbstractActivePowerModel},
) where {T <: PSY.ThermalGen}
    invoke(PSI.construct_device!,
           Tuple{PSI.OptimizationContainer, PSY.System, PSI.ModelConstructStage,
                 PSI.DeviceModel{T, <:PSI.AbstractThermalDispatchFormulation}, typeof(network_model)},
           container, sys, stage, model, network_model)
    floored = _must_run(T, PSI.get_available_components(model, sys))
    isempty(floored) || PSI.add_constraints!(container, PSI.RampConstraint, floored, model, network_model)
    _add_derating_constraints!(container, sys, model, network_model)
    return
end

for S in (PSI.ArgumentConstructStage, PSI.ModelConstructStage)
    @eval function PSI.construct_device!(
        ::PSI.OptimizationContainer,
        ::PSY.System,
        ::$S,
        ::PSI.DeviceModel{T, ThermalFullLoadDispatch},
        ::PSI.NetworkModel{N},
    ) where {T <: PSY.ThermalGen, N <: PSI.PM.AbstractPowerModel}
        error("full_load_dispatch supports active-power network models only, not $(N)")
    end
end

const OUTPUT_FLOORS = ("practice", "engineering", "none")

"""
    check_ny_output_floor(value)

simulation.json's `ny_output_floor` as a Float64, or `nothing` for a run without the key (`value === nothing`). Stops
unless `value` is a number in [0, 1].
"""
function check_ny_output_floor(value)
    value === nothing && return nothing
    (value isa Real && !(value isa Bool) && 0 <= value <= 1) ||
        error("ny_output_floor must be a number in [0, 1], a fraction of Pmax, not $(repr(value))")
    return Float64(value)
end

"""
    read_floors(set, nuclear, neighbor_thermal=nothing; ny_floor=nothing)

Each unit's floor, the smallest fraction of its Pmax that it produces in any hour, from simulation.json's
`output_floor` (`set`: "practice", "engineering" or "none") and `ny_output_floor` (`ny_floor`: a number in [0, 1], or
`nothing`). New York's units, the rows of `nuclear` (nuclear_config.csv), are at `ny_floor` when it is a number and
otherwise at their value in the column `floor_<set>`. The neighbors' units, the rows of `neighbor_thermal` (their
thermal_config.csv, or `nothing`), are at their value in that column whatever `ny_floor` is. A table without the
column, a row with it empty, a floor of 0 and `set` "none" give no floor. Returns a table with the columns `unit`,
`region` ("NY", or the neighbor row's `region`) and `floor`, one row per unit with a floor.
"""
function read_floors(set, nuclear, neighbor_thermal=nothing; ny_floor=nothing)
    set in OUTPUT_FLOORS || error("output_floor must be one of $(join(repr.(OUTPUT_FLOORS), ", ")), not $(repr(set))")
    ny_floor = check_ny_output_floor(ny_floor)
    col = "floor_$(set)"
    floors = DataFrame(unit=String[], region=String[], floor=Float64[])
    seen = Set{String}()
    function add!(name, region, f, source)
        0 <= f <= 1 || error("$source of $name is $f; it must lie in [0, 1]")
        name in seen && error("$name has a floor in two tables")
        push!(seen, name)
        f > 0 && push!(floors, (name, region, f))
    end
    from_column(df, r) = set != "none" && col in names(df) && !ismissing(r[col]) ? Float64(r[col]) : nothing
    name_of(df, r) = string(r["Name" in names(df) ? "Name" : "name"])
    for r in eachrow(nuclear)
        f = ny_floor === nothing ? from_column(nuclear, r) : ny_floor
        f === nothing || add!(name_of(nuclear, r), "NY", f, ny_floor === nothing ? col : "ny_output_floor")
    end
    if neighbor_thermal !== nothing
        for r in eachrow(neighbor_thermal)
            f = from_column(neighbor_thermal, r)
            f === nothing || add!(name_of(neighbor_thermal, r), string(r.region), f, col)
        end
    end
    return floors
end

"""
    set_floors!(sys, floors, unit_types; ramp=Dict())

Hold each thermal unit in `floors` (the table `read_floors` returns) at or above its fraction of Pmax in every hour
under full_load_dispatch: set it `must_run`, its `active_power_limits.min` to the fraction times Pmax, and its output
before the first step (`active_power`) to Pmax. A unit with a floor of 1 then produces its Pmax in every hour, the
first included. `ramp` (simulation.json's `floor_ramp`) maps a unit type, as `unit_types` gives it (such as "nuclear"),
to `Dict("up" => u, "down" => d)`: the most a unit of that type with a floor raises or lowers its output in an hour, as
fractions of its Pmax. A unit with a floor whose type has no entry keeps the ramp limits of its table (maxRamp10).
Returns a table of the units with a floor, with their regions, floors (fractions and MW) and ramp limits in MW/h.
"""
function set_floors!(sys, floors, unit_types; ramp=Dict{String, Any}())
    for (type, r) in ramp
        (r isa AbstractDict && Set(keys(r)) == Set(["up", "down"]) && all(v -> v isa Real && 0 < v <= 1, values(r))) ||
            error("floor_ramp[\"$type\"] must be {\"up\": u, \"down\": d}, fractions of Pmax per hour in (0, 1]")
    end
    type_of = Dict(zip(unit_types.unit, unit_types.type))
    rows = DataFrame(unit=String[], region=String[], type=String[], floor=Float64[], pmax_mw=Float64[],
                     floor_mw=Float64[], ramp_up_mw_per_h=Float64[], ramp_down_mw_per_h=Float64[])
    PSY.with_units_base(sys, PSY.UnitSystem.NATURAL_UNITS) do
        for f in eachrow(sort(floors, :unit))
            d = PSY.get_component(PSY.ThermalStandard, sys, f.unit)
            d === nothing && error("a floor for $(f.unit), which is not a thermal unit of the system")
            pmax = PSY.get_active_power_limits(d).max
            type = get(type_of, f.unit, "")
            PSY.set_must_run!(d, true)
            PSY.set_active_power_limits!(d, (min=f.floor * pmax, max=pmax))
            PSY.set_active_power!(d, pmax)
            # PowerSystems keeps ramp limits in MW per minute
            haskey(ramp, type) &&
                PSY.set_ramp_limits!(d, (up=ramp[type]["up"] * pmax / 60, down=ramp[type]["down"] * pmax / 60))
            lim = PSY.get_ramp_limits(d)
            push!(rows, (f.unit, f.region, type, f.floor, pmax, f.floor * pmax, lim === nothing ? Inf : 60 * lim.up,
                         lim === nothing ? Inf : 60 * lim.down))
        end
    end
    return rows
end

"""
    price_at_full_load!(units, pmax)

Set the `heat_rate` (MMBtu/MWh) of each row that burns fuel to its heat rate at full output, given its `no_load`
(MMBtu/h) and `pmax` (MW, one per row), and its `no_load` to 0, so that the outputs count each MWh's fuel and CO2 at
the rate that full_load_dispatch prices it at. `units` is `unit_catalog`'s table (src/zonal_results.jl) or the script's
`thermal_units`; a row with `heat_rate` and `no_load` both 0 burns no fuel and stays as it is.
"""
function price_at_full_load!(units, pmax)
    burns = (units.heat_rate .!= 0) .| (units.no_load .!= 0)
    for i in findall(burns)
        units.heat_rate[i] = _positive_rate(units.unit[i], units.heat_rate[i], units.no_load[i], pmax[i])
    end
    units.no_load .= 0.0
    return units
end
