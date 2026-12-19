using PowerSystems
const PSY = PowerSystems



# The simulated year's hours, labeled with 2019 timestamps whatever the year: the hours of the outputs
const TIMESTAMPS_2019 = DateTime("2019-01-01T00:00:00"):Hour(1):DateTime("2019-12-31T23:00:00")

# The hours of the model's series: the year's, with the overlap's hours of the previous year before them and of the next
# year after them (overlap_days, src/year_overlap.jl). FULL_SIMULATION.jl sets it once, before it builds the system.
const MODEL_HOURS = Ref(TIMESTAMPS_2019)
model_hours() = MODEL_HOURS[]



"""
    subtract_from_load!(bus_load, gen_ts, gen_config)

Subtract generator output from bus-level load in place.
- bus_load: Dict{Int, Vector{Float64}}, keys are bus_ids, values are MW vectors over the model's hours.
- gen_ts: DataFrame with `datetime` + one column per gen Name (normalized [0,1]).
- gen_config: DataFrame with `Name`, `bus_id`, `Pmax`.
"""
function subtract_from_load!(bus_load, gen_ts, gen_config)
    for g in eachrow(gen_config)
        bus = Int(g.bus_id)
        haskey(bus_load, bus) || continue
        bus_load[bus] .-= g.Pmax .* Float64.(gen_ts[!, Symbol(g.Name)])
    end
    return bus_load
end




###############################################################################
# Grid builder functions (from nygrid2sienna/clcpa2040)
###############################################################################

function _build_bus(sys, number, name, bustype, angle, magnitude, voltage_limits, base_voltage, area; available=true)
    bus = PSY.ACBus(
        number=number,
        name=name,
        bustype=bustype,
        angle=angle,
        magnitude=magnitude,
        voltage_limits=voltage_limits,
        base_voltage=base_voltage,
        area=area,
        available=available,
    )
    add_component!(sys, bus)
end

function _build_lines(sys; frombus::PSY.Bus, tobus::PSY.Bus, name, r, x, b, rating)
    device = PSY.Line(
        name=name,
        available=true,
        active_power_flow=rating / 100.0,
        reactive_power_flow=0.0,
        arc=PSY.Arc(from=frombus, to=tobus),
        r=r,
        x=x,
        b=(from=b, to=b),
        rating=rating / 100.0,
        angle_limits=PSY.MinMax((-1.571 * 2, 1.571 * 2)),
    )
    PSY.add_component!(sys, device)
    return device
end


function _build_transformers(sys; frombus::PSY.Bus, tobus::PSY.Bus, name, r, x, b, rating)
    device = PSY.Transformer2W(
        name=name,
        available=true,
        active_power_flow=rating / 100.0,
        reactive_power_flow=0.0,
        arc=PSY.Arc(from=frombus, to=tobus),
        r=r,
        x=x,
        primary_shunt=b,
        rating=rating / 100.0,
        base_power=100.0,
    )
    PSY.add_component!(sys, device)
    return device
end


# A lossless link from `frombus` to `tobus`; its flow, positive from `frombus` to `tobus`, lies in [pmin, pmax] MW.
function _build_hvdc(sys; frombus::PSY.Bus, tobus::PSY.Bus, name, pmin, pmax)
    limits = PSY.MinMax((pmin / base_power, pmax / base_power))
    device = PSY.TwoTerminalGenericHVDCLine(
        name=name,
        available=true,
        active_power_flow=0.0,
        arc=PSY.Arc(from=frombus, to=tobus),
        active_power_limits_from=limits,
        active_power_limits_to=limits,
        reactive_power_limits_from=PSY.MinMax((0.0, 0.0)),
        reactive_power_limits_to=PSY.MinMax((0.0, 0.0)),
        loss=LinearCurve(0.0),
    )
    PSY.add_component!(sys, device)
    return device
end


function _build_interface_flow(sys; name, rating_lb, rating_ub, ifdict)
    service = PSY.TransmissionInterface(
        name=name,
        available=true,
        active_power_flow_limits=PSY.MinMax((rating_lb / 100.0, rating_ub / 100.0)),
        violation_penalty=0.0,
        direction_mapping=ifdict
    )
    contri_devices = PSY.get_components(
        x -> haskey(ifdict, PSY.get_name(x)),
        ACBranch,
        sys,
    )
    PSY.add_service!(sys, service, contri_devices)
    return service
end


###############################################################################
# Generator builder functions
###############################################################################

function _add_thermal(
    sys,
    bus::PSY.Bus;
    name,
    fuel::PSY.ThermalFuels,
    pmin,
    pmax,
    ramp_rate,
    heat_rate::PSY.LinearCurve,
    fuel_cost_ts::Vector,
    pm::PSY.PrimeMovers,
)
    # Create device with placeholder fuel_cost=1.0
    device = PSY.ThermalStandard(
        name=name,
        available=true,
        status=true,
        bus=bus,
        active_power=0.0,
        reactive_power=0.0,
        rating=pmax / base_power,
        active_power_limits=PSY.MinMax((pmin / base_power, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=ramp_rate / base_power, down=ramp_rate / base_power),
        operation_cost=ThermalGenerationCost(
            variable=FuelCurve(; value_curve=heat_rate, fuel_cost=1.0),
            fixed=0.0,
            start_up=0.0,
            shut_down=0.0),
        base_power=base_power,
        time_limits=(up=1.0, down=1.0),
        prime_mover_type=pm,
        fuel=fuel,
        time_at_status=999.0,
        ext=Dict{String,Any}(),
    )
    PSY.add_component!(sys, device)

    # Attach hourly fuel cost time series
    PSY.add_time_series!(
        sys,
        device,
        PSY.SingleTimeSeries(
            "fuel_cost",
            TimeArray(model_hours(), fuel_cost_ts),
            scaling_factor_multiplier=nothing,
        )
    )

    # Update operation cost to reference the time series key
    fuel_curve = FuelCurve(; value_curve=heat_rate, fuel_cost=get_time_series_keys(device)[1])
    set_operation_cost!(device, ThermalGenerationCost(;
        variable=fuel_curve,
        fixed=0.0,
        start_up=0.0,
        shut_down=0.0,
    ))
    return device
end

# Fuel-price column per zone and fuel, as nygrid2sienna's `_fuel_price_column` (commit cbf9ca0). The earlier version
# gave zone J the NG_K price and zone K the NG_J price, and priced oil in J and K at the upstate (UPNY) columns.
function _fuel_price_column(zone, fuel)
    downstate = zone in ("F", "G", "H", "I", "J", "K")
    if fuel == "Coal"
        return "coal_NY"
    elseif fuel == "Natural Gas"
        zone in ("F", "G", "H", "I") && return "NG_F2I"
        zone == "J" && return "NG_J"
        zone == "K" && return "NG_K"
        return "NG_A2E"
    elseif fuel == "Fuel Oil 2" || fuel == "Kerosene"
        return downstate ? "FO2_DSNY" : "FO2_UPNY"
    elseif fuel == "Fuel Oil 6"
        return downstate ? "FO6_DSNY" : "FO6_UPNY"
    end
    error("Undefined fuel type: $fuel")
end

"""
    burn_rng!(thermal)

With ny_gas_fuel "rng", New York's gas units burn renewable natural gas: each row of `thermal` (thermal_config.csv)
whose `FuelType` is "Natural Gas" or "NG" gets the `FuelType` "rng", which prices the unit at rng_fuel_price in every
hour (`_add_fuel_cost`) and counts its stack CO2 as biogenic in the outputs. Returns a Bool vector of the rows changed.
"""
function burn_rng!(thermal)
    thermal.FuelType = String.(thermal.FuelType)
    gas = in.(thermal.FuelType, Ref(("Natural Gas", "NG")))
    thermal.FuelType[gas] .= "rng"
    return gas
end

# A unit's heat-rate curve and its fuel price in each hour of priceTable: its zone's column for its fuel, or, for
# renewable natural gas ("rng", New York's gas units with ny_gas_fuel "rng"), rng_price in every hour
function _add_fuel_cost(heatrate1, heatrate0, zone, fuel, pmin, priceTable; rng_price=nothing)
    heat_rate_curve = LinearCurve(heatrate1, heatrate0)
    if fuel == "rng"
        rng_price === nothing && error("a unit burning renewable natural gas needs rng_fuel_price")
        return heat_rate_curve, fill(Float64(rng_price), nrow(priceTable))
    end
    return heat_rate_curve, priceTable[!, _fuel_price_column(zone, fuel)]
end

function _add_nuclear(
    sys,
    bus::PSY.Bus;
    name,
    fuel::PSY.ThermalFuels,
    pmin,
    pmax,
    ramp_rate,
    cost::PSY.OperationalCost,
    pm::PSY.PrimeMovers,
)
    device = PSY.ThermalStandard(
        name=name,
        available=true,
        status=true,
        bus=bus,
        active_power=0.0,
        reactive_power=0.0,
        rating=pmax / base_power,
        active_power_limits=PSY.MinMax((pmin / base_power, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=ramp_rate / base_power, down=ramp_rate / base_power),
        operation_cost=cost,
        base_power=base_power,
        time_limits=(up=1.0, down=1.0),
        prime_mover_type=pm,
        fuel=fuel,
        time_at_status=999.0,
        ext=Dict{String,Any}(),
    )
    PSY.add_component!(sys, device)
    return device
end

function _add_hydro(
    sys,
    bus::PSY.Bus;
    name,
    pmin,
    pmax,
    ramp_rate,
    cost::PSY.OperationalCost,
    pm::PSY.PrimeMovers,
    ts,
)
    device = PSY.HydroDispatch(
        name=name,
        available=true,
        bus=bus,
        active_power=pmax / base_power,
        reactive_power=0.0,
        rating=pmax / base_power,
        prime_mover_type=pm,
        active_power_limits=PSY.MinMax((pmin / base_power, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=ramp_rate / base_power, down=ramp_rate / base_power),
        time_limits=(up=1.0, down=1.0),
        base_power=base_power,
        operation_cost=cost,)

    PSY.add_component!(sys, device)
    PSY.add_time_series!(
        sys,
        device,
        PSY.SingleTimeSeries(
            "max_active_power",
            TimeArray(model_hours(), ts),
            scaling_factor_multiplier=PSY.get_max_active_power,
        )
    )
    return device
end

"""
    _add_hydro_reservoir(sys, bus; name, pmax, cost, storage_max)

A large hydro unit on energy periods (hydro_energy_periods): a HydroTurbine `name` of `pmax` MW on `bus`, fed by a
HydroReservoir of the same name whose level is energy (MWh), between 0 and `storage_max`, starting empty. Spilling has
no cost. The reservoir's inflow and level limit series are added once the inflow is known.
"""
function _add_hydro_reservoir(sys, bus::PSY.Bus; name, pmax, cost::PSY.HydroGenerationCost, storage_max)
    turbine = PSY.HydroTurbine(
        name=name,
        available=true,
        bus=bus,
        active_power=0.0,
        reactive_power=0.0,
        rating=pmax / base_power,
        active_power_limits=PSY.MinMax((0.0, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=pmax / base_power, down=pmax / base_power),
        time_limits=(up=1.0, down=1.0),
        base_power=base_power,
        operation_cost=cost,
        prime_mover_type=PrimeMovers.HY)
    PSY.add_component!(sys, turbine)
    reservoir = PSY.HydroReservoir(
        name=name,
        available=true,
        storage_level_limits=(min=0.0, max=storage_max),
        initial_level=0.0,
        spillage_limits=nothing,
        inflow=storage_max / base_power,    # HydroPowerSimulations adds inflow series x inflow to the per-unit level
        outflow=0.0,
        level_targets=nothing,
        intake_elevation=0.0,
        head_to_volume_factor=PSY.LinearCurve(0.0),
        downstream_turbines=[turbine],
        operation_cost=PSY.HydroReservoirCost(),
        level_data_type=PSY.ReservoirDataType.ENERGY)
    PSY.add_component!(sys, reservoir)
    return turbine, reservoir
end

function _add_wind(sys, bus::PSY.Bus, name, rating, op_cost, re_ts)
    wind = PSY.RenewableDispatch(
        name=name,
        available=true,
        bus=bus,
        active_power=rating / 100.0,
        reactive_power=0.0,
        rating=rating / 100.0,
        prime_mover_type=PSY.PrimeMovers.WT,
        reactive_power_limits=(min=0.0, max=1.0 * rating / 100.0),
        power_factor=1.0,
        operation_cost=op_cost,
        base_power=100,
    )
    add_component!(sys, wind)

    PSY.add_time_series!(
        sys,
        wind,
        PSY.SingleTimeSeries(
            "max_active_power",
            TimeArray(model_hours(), re_ts),
            scaling_factor_multiplier=PSY.get_max_active_power,
        )
    )
    return wind
end

function _add_upv(sys, bus::PSY.Bus, name, rating, op_cost, re_ts)
    solar = PSY.RenewableDispatch(
        name=name,
        available=true,
        bus=bus,
        active_power=rating / 100.0,
        reactive_power=0.0,
        rating=rating / 100.0,
        prime_mover_type=PSY.PrimeMovers.PVe,
        reactive_power_limits=(min=0.0, max=1.0 * rating / 100.0),
        power_factor=1.0,
        operation_cost=op_cost,
        base_power=100,
    )
    add_component!(sys, solar)

    PSY.add_time_series!(
        sys,
        solar,
        PSY.SingleTimeSeries(
            "max_active_power",
            TimeArray(model_hours(), re_ts),
            scaling_factor_multiplier=PSY.get_max_active_power,
        )
    )

    return solar
end

function _add_storage(sys, bus::PSY.Bus, name, power_capacity, energy_capacity, efficiency, op_cost)
    device = PSY.EnergyReservoirStorage(
        name=name,
        available=true,
        bus=bus,
        prime_mover_type=PSY.PrimeMovers.BA,
        storage_technology_type=StorageTech.LIB,
        storage_capacity=energy_capacity / 100.0,
        storage_level_limits=(min=0.1, max=1.0),
        initial_storage_capacity_level=0.5,
        rating=power_capacity / 100.0,
        active_power=power_capacity / 100.0,
        input_active_power_limits=(min=0.0, max=power_capacity / 100.0),
        output_active_power_limits=(min=0.0, max=power_capacity / 100.0),
        efficiency=(in=efficiency, out=efficiency),
        reactive_power=0.0,
        reactive_power_limits=nothing,
        base_power=100.0,
        operation_cost=op_cost
    )
    PSY.add_component!(sys, device)
    return device
end

function _build_load(sys, bus::PSY.Bus, name, load_ts)
    if maximum(load_ts) == 0.0
        maxload = minimum(load_ts) / base_power
    else
        maxload = maximum(load_ts) / base_power
    end
    load = PSY.StandardLoad(
        name=name,
        available=true,
        bus=bus,
        base_power=100.0,
        max_constant_active_power=maxload,
    )
    add_component!(sys, load)

    if maximum(load_ts) == 0.0 && minimum(load_ts) == 0.0
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(
                "max_active_power",
                TimeArray(model_hours(), load_ts),
                scaling_factor_multiplier=PSY.get_max_active_power,
            )
        )
    elseif maximum(load_ts) == 0.0
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(
                "max_active_power",
                TimeArray(model_hours(), load_ts / minimum(load_ts)),
                scaling_factor_multiplier=PSY.get_max_active_power,
            )
        )
    else
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(
                "max_active_power",
                TimeArray(model_hours(), load_ts / maximum(load_ts)),
                scaling_factor_multiplier=PSY.get_max_active_power,
            )
        )
    end

    return load
end
