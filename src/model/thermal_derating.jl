# thermal_derating: each thermal unit's output limited, hour by hour, to the share of its capacity that the hour's
# temperature leaves available, from temperature-dependent forced outage rates.

"""
The forced outage rate of each generator type at -15, -10, ..., 35 °C (`OUTAGE_TEMPERATURES`): the capacity-weighted
average share of installed capacity in forced outage or forced derating, for PJM's generators in 1995-2018. From Murphy,
Lavin and Apt (2020), Resource adequacy implications of temperature-dependent electric generator availability, Applied
Energy 262, 114424, doi:10.1016/j.apenergy.2019.114424, Table 5, which evaluates the models of Murphy, Sowell and Apt
(2019), Applied Energy 253, 113513, doi:10.1016/j.apenergy.2019.113513. CC is combined cycle, CT simple cycle, DS
diesel, NU nuclear and ST steam (in PJM mostly coal). The table's hydro column is left out: only thermal units are
derated. The rates are shares of nameplate capacity. Each generator's forced outages and deratings are counted at its
average capacity reduction (Murphy, Sowell and Apt 2019, Procedure 4), as the table's unconditional rates, the
equivalent forced outage factor, count a derating by the capacity it takes ("full-outage-equivalent" hours).
"""
const OUTAGE_TEMPERATURES = -15.0:5.0:35.0
const OUTAGE_RATES = Dict(
    "CC" => [14.9, 8.1, 4.8, 3.3, 2.7, 2.5, 2.8, 3.5, 3.5, 4.1, 7.2] ./ 100,
    "CT" => [19.9, 9.9, 5.1, 3.1, 2.4, 2.2, 2.4, 2.7, 3.1, 3.9, 6.6] ./ 100,
    "DS" => [21.2, 17.0, 13.7, 11.6, 10.6, 10.2, 10.4, 13.6, 13.5, 14.3, 17.5] ./ 100,
    "NU" => [1.9, 1.8, 1.7, 1.8, 1.8, 1.9, 2.1, 2.7, 3.7, 6.6, 12.4] ./ 100,
    "ST" => [13.3, 11.2, 9.9, 9.1, 8.6, 8.3, 8.4, 8.6, 9.4, 11.4, 14.0] ./ 100,
)

"""
The mean capacity (MW) of PJM's generators of each type in the data of Murphy, Sowell and Apt (2019): their total
capacity over their number, from the supplement's Table A.2. The rates come from the outage reports of single
generators, but New York's tables hold plants as well as single generators, and GenX's new units and the neighbors'
units aggregate many. ACORN therefore treats each unit as generators of this size that fail independently, or as one
generator if the unit is smaller.
"""
const UNIT_SIZE_MW = Dict("CC" => 53_400 / 224, "CT" => 44_900 / 663, "DS" => 800 / 236, "NU" => 37_200 / 35,
                          "ST" => 119_500 / 443)

"""The generator type of OUTAGE_RATES for each `UnitType` of the thermal tables."""
const OUTAGE_TYPES = Dict("Combined Cycle" => "CC", "Combined Cycle CCS" => "CC", "Combustion Turbine" => "CT",
                          "Jet Engine" => "CT", "Internal Combustion" => "DS", "Steam Turbine" => "ST",
                          "Nuclear" => "NU")

"""The name of the series that holds a derated unit's available share of its capacity in each hour."""
const DERATING_SERIES = "max_active_power"

"""
    check_thermal_derating(value)

simulation.json's `thermal_derating`: `nothing` for a run without the key or with `false`, else a quantile in (0, 1)
as a Float64. Stops for any other value.
"""
function check_thermal_derating(value)
    (value === nothing || value === false) && return nothing
    (value isa Real && !(value isa Bool) && 0 < value < 1) ||
        error("thermal_derating must be false or a quantile between 0 and 1 (such as 0.5 or 0.9), not $(repr(value))")
    return Float64(value)
end

"""
    outage_rate(type, temperature)

The forced outage rate of generator type `type` (a key of OUTAGE_RATES) at `temperature` (°C), interpolated linearly
between the table's temperatures; below -15 °C the rate is the one at -15 °C, and above 35 °C the one at 35 °C.
"""
function outage_rate(type::AbstractString, temperature::Real)
    rates = OUTAGE_RATES[type]
    t0, step = first(OUTAGE_TEMPERATURES), Base.step(OUTAGE_TEMPERATURES)
    x = (clamp(temperature, t0, last(OUTAGE_TEMPERATURES)) - t0) / step
    i = min(floor(Int, x) + 1, length(rates) - 1)
    w = x - (i - 1)
    return (1 - w) * rates[i] + w * rates[i + 1]
end

"""
    derating_units(; thermal, nuclear, hydrogen, neighbor_units=nothing, neighbor_thermal=nothing)

One row per thermal unit to derate: `unit`, `type` (a key of OUTAGE_RATES), `column` (the column of the temperature
series that sets its rate: its New York zone or its neighbor region), `fleet` ("NY", "ISONE", "IESO" or "PJM", PJM_East
and PJM_Rest together), `capacity_mw` and `unit_mw`, the size of one of its generators: its type's UNIT_SIZE_MW, or
its capacity if that is smaller. `type` is CC for a hydrogen unit. `neighbor_units` is build_neighbors!'s table of
units, and `neighbor_thermal` config/neighbors' thermal_config.csv. Stops if a unit's `UnitType` is not in
OUTAGE_TYPES.
"""
function derating_units(; thermal, nuclear, hydrogen, neighbor_units=nothing, neighbor_thermal=nothing)
    out = DataFrame(unit=String[], type=String[], column=String[], fleet=String[], capacity_mw=Float64[],
                    unit_mw=Float64[])
    unknown = String[]
    function add!(unit, unit_type, column, fleet, cap)
        type = get(OUTAGE_TYPES, string(unit_type), nothing)
        type === nothing && return push!(unknown, "$(unit) ($(unit_type))")
        cap = Float64(cap)
        push!(out, (string(unit), type, string(column), fleet, cap, min(cap, UNIT_SIZE_MW[type])))
    end
    for r in eachrow(thermal)
        add!(r.Name, r.UnitType, r.zone, "NY", r.Pmax)
    end
    for r in eachrow(nuclear)
        add!(r.Name, "Nuclear", r.zone, "NY", r.Pmax)
    end
    for r in eachrow(hydrogen)
        add!(r.name, "Combined Cycle", r.zone, "NY", r.pmax)
    end
    if neighbor_units !== nothing
        types = Dict(string(r.Name) => string(r.UnitType) for r in eachrow(neighbor_thermal))
        for u in eachrow(neighbor_units)
            u.technology == "thermal" || continue
            fleet = startswith(u.region, "PJM") ? "PJM" : u.region
            add!(u.unit, types[u.unit], u.region, fleet, u.pmax_mw)
        end
    end
    isempty(unknown) || error("thermal_derating has no forced outage rates for these units' types: " *
                              "$(join(unknown, ", ")); OUTAGE_TYPES in src/model/thermal_derating.jl maps a " *
                              "UnitType to a type of OUTAGE_RATES")
    return out
end

"""
    availability(units, temperature, q)

Each unit's available share of its capacity in each hour, a matrix of hours (the rows of `temperature`, a table with a
column for each of `units.column`) by `units` (from derating_units). As Murphy, Lavin and Apt (2020) do, each generator
is out in an hour with the probability `outage_rate` of its type at the hour's temperature, independently of the others
given the temperatures. A fleet's capacity out in an hour is then a sum of independent terms, with mean m = Σ c p and
variance v = Σ c s p (1 - p) over its units (capacity c, generator size s, outage rate p); its quantile `q` is taken
from the normal distribution with that mean and variance, Q = m + z_q √v, between 0 and the fleet's capacity. Each
unit's share out is its rate times Q / m, at most 1, so that each unit's share keeps its rate's proportion to the
others' and the fleet's capacity out is Q unless the cap of 1 binds, when it is less. At q = 0.5, z_q is 0 and each
unit's share out is its rate. Murphy, Sowell and Apt (2019) count a generator's failures at their average size (78%
of nameplate capacity on average, 96% at the median). Counting each as a full outage with probability p overstates v,
by about 4% for failures of 96% and 30% for failures of 78% when p is near 0.03, and so overstates Q for q above 0.5.
"""
function availability(units::DataFrame, temperature::DataFrame, q::Real)
    z = Distributions.quantile(Distributions.Normal(), q)
    absent = setdiff(unique(units.column), names(temperature))
    isempty(absent) || error("the temperature series has no column for $(join(sort(absent), ", "))")
    p = Matrix{Float64}(undef, nrow(temperature), nrow(units))
    for (j, u) in enumerate(eachrow(units))
        p[:, j] .= outage_rate.(u.type, temperature[!, u.column])
    end
    available = similar(p)
    for fleet in unique(units.fleet)
        idx = findall(==(fleet), units.fleet)
        c, s = units.capacity_mw[idx], units.unit_mw[idx]
        for t in axes(p, 1)
            pt = p[t, idx]
            m = sum(c .* pt)
            Q = clamp(m + z * sqrt(sum(c .* s .* pt .* (1 .- pt))), 0.0, sum(c))
            available[t, idx] .= 1 .- min.(1.0, m > 0 ? pt .* (Q / m) : zero(pt))
        end
    end
    return available
end

"""
    check_temperature(temperature, stamps)

The temperature series of a run (`temperature_<year>.csv` on the model's hours) without its `datetime` column. If the
series has that column, it must equal `stamps`, the timestamp each row has in its own file on ACORN's 2019 calendar,
so that an hour of the previous year's overlap is labeled in late December 2019. Every other column must hold numbers
from -60 to 60 °C, with none missing. A file on another calendar, or in kelvin or °F, stops the run here.
"""
function check_temperature(temperature::DataFrame, stamps::AbstractVector{Dates.DateTime})
    if "datetime" in names(temperature)
        got = temperature.datetime
        got = eltype(got) <: Dates.DateTime ? got : Dates.DateTime.(replace.(string.(got), " " => "T"))
        length(got) == length(stamps) ||
            error("the temperature series has $(length(got)) hours, not the model's $(length(stamps))")
        k = findfirst(got .!= stamps)
        k === nothing || error("the temperature series' hour $(k) is labeled $(got[k]), not $(stamps[k]); its files " *
                               "must be on ACORN's 2019 calendar (8,760 hours from 2019-01-01T00:00, no 29 February)")
    end
    out = temperature[:, filter(!=("datetime"), names(temperature))]
    for c in names(out)
        col = out[!, c]
        eltype(col) <: Real || error("the temperature series' column $(c) holds $(eltype(col)), not numbers " *
                                     "(missing values or text)")
        lo, hi = extrema(col)
        -60 <= lo && hi <= 60 || error("the temperature series' column $(c) runs from $(lo) to $(hi); it must be in " *
                                       "°C, from -60 to 60")
    end
    return out
end

# --- In the formulation: a unit with a DERATING_SERIES series is held at or below its capacity times the series, and
# a unit with a floor at or above its floor times the series. The series becomes PowerSimulations'
# ActivePowerTimeSeriesParameter, whose multiplier is the unit's capacity, so that it follows each step's hours. As in
# PowerSimulations' commitment formulations, the limits apply to its range expressions: the upper limit to output plus
# upward reserves (ActivePowerRangeExpressionUB), the floor to output minus downward reserves
# (ActivePowerRangeExpressionLB).

"""The key of a derated unit's `ext` that holds its floor as a share of its capacity (attach_derating!)."""
const FLOOR_SHARE = "derated_floor_share"

"""
    attach_derating!(sys, units, available, hours)

Gives each unit of `units` (from derating_units) its column of `available` (from availability) as the series
DERATING_SERIES over `hours`. A must_run unit's floor moves from its `active_power_limits.min`, which becomes 0, to its
`ext` (FLOOR_SHARE, the floor over its capacity), and DeratedFloorConstraint applies it to the unit's available capacity
in each hour: after each step PowerSimulations checks a must_run unit's last output against `active_power_limits`, and
a derated unit runs below its static floor when part of it is out.
"""
function attach_derating!(sys::PSY.System, units::DataFrame, available::AbstractMatrix, hours)
    size(available) == (length(hours), nrow(units)) ||
        error("availability is $(size(available)), not hours by units ($(length(hours)), $(nrow(units)))")
    for (j, name) in enumerate(units.unit)
        d = PSY.get_component(PSY.ThermalStandard, sys, name)
        d === nothing && error("thermal_derating: no ThermalStandard unit $(name) in the system")
        PSY.add_time_series!(sys, d,
            PSY.SingleTimeSeries(DERATING_SERIES, TimeSeries.TimeArray(collect(hours), available[:, j])))
        limits = PSY.get_active_power_limits(d)
        if PSY.get_must_run(d) && limits.min > 0
            PSY.get_ext(d)[FLOOR_SHARE] = limits.min / limits.max
            PSY.set_active_power_limits!(d, (min=0.0, max=limits.max))
        end
    end
    return sys
end

"""Whether unit `d` has an availability series (thermal_derating)."""
is_derated(d::PSY.Component) = PSY.has_time_series(d, PSY.SingleTimeSeries, DERATING_SERIES)

"""A derated unit's floor: its output at least its floor's share of its capacity times its availability."""
struct DeratedFloorConstraint <: PSI.ConstraintType end

_derated(::Type{T}, devices) where {T} = IS.FlattenIteratorWrapper(T, [filter(is_derated, collect(devices))])

# ArgumentConstructStage: the availability parameter of the derated units. A derated unit in a device model that does
# not name DERATING_SERIES stops the build: its output would not be limited, and its floor, moved by attach_derating!,
# would be lost.
function _add_derating_parameters!(container, sys, model::PSI.DeviceModel{T}) where {T}
    derated = _derated(T, PSI.get_available_components(model, sys))
    isempty(derated) && return
    get(PSI.get_time_series_names(model), PSI.ActivePowerTimeSeriesParameter, nothing) == DERATING_SERIES ||
        error("thermal_derating: $(length(derated)) $(T) units have the series $(DERATING_SERIES), but their " *
              "device model does not name it for ActivePowerTimeSeriesParameter")
    PSI.add_parameters!(container, PSI.ActivePowerTimeSeriesParameter, derated, model)
    return
end

# ModelConstructStage: output plus upward reserves at most capacity times availability; output minus downward reserves
# at least the floor's share of that
function _add_derating_constraints!(container, sys, model::PSI.DeviceModel{T}, network_model) where {T}
    derated = _derated(T, PSI.get_available_components(model, sys))
    isempty(derated) && return
    PSI.has_container_key(container, PSI.ActivePowerTimeSeriesParameter, T) ||
        error("thermal_derating: no availability parameter for $(length(derated)) derated $(T) units")
    PSI.add_parameterized_upper_bound_range_constraints(container, PSI.ActivePowerVariableTimeSeriesLimitsConstraint,
        PSI.ActivePowerRangeExpressionUB, PSI.ActivePowerTimeSeriesParameter, derated, model,
        PSI.get_network_formulation(network_model))
    floored = [d for d in derated if get(PSY.get_ext(d), FLOOR_SHARE, 0.0) > 0]
    isempty(floored) && return
    param = PSI.get_parameter(container, PSI.ActivePowerTimeSeriesParameter(), T)
    mult = PSI.get_multiplier_array(param)
    lower = PSI.get_expression(container, PSI.ActivePowerRangeExpressionLB(), T)
    time_steps = PSI.get_time_steps(container)
    con = PSI.add_constraints_container!(container, DeratedFloorConstraint(), T, PSY.get_name.(floored), time_steps)
    jump_model = PSI.get_jump_model(container)
    for d in floored
        name = PSY.get_name(d)
        share = PSY.get_ext(d)[FLOOR_SHARE]
        refs = PSI.get_parameter_column_refs(param, name)
        for t in time_steps
            con[name, t] = JuMP.@constraint(jump_model, lower[name, t] >= share * mult[name, t] * refs[t])
        end
    end
    return
end

"""
    derating_summary(units, available, hours)

A table of each fleet's thermal capacity and, over `hours` (the rows of `available`), its mean and lowest available
share and the hour of the lowest, for the run's log.
"""
function derating_summary(units::DataFrame, available::AbstractMatrix, hours)
    out = DataFrame(fleet=String[], capacity_mw=Float64[], mean_available=Float64[], min_available=Float64[],
                    min_hour=eltype(hours)[])
    for fleet in unique(units.fleet)
        idx = findall(==(fleet), units.fleet)
        c = units.capacity_mw[idx]
        share = (available[:, idx] * c) ./ sum(c)
        k = argmin(share)
        push!(out, (fleet, sum(c), sum(share) / length(share), share[k], hours[k]))
    end
    return out
end
