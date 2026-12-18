# Zonal results (docs/outputs.md): zonal.nc, the hourly results by zone, and unit_summary.csv, each unit's totals over
# the simulated hours. Every run writes both. With `results_detail` "full", a run also writes PowerSimulations' own
# tables to results.nc (export_results_nc in post_process.jl).

# The generation types, in the order of zonal.nc's `type` dimension. unit_catalog assigns them; docs/outputs.md lists
# the units of each.
const GENERATION_TYPES = ["nuclear", "gas_cc", "gas_ct", "gas_oil_steam", "oil", "coal", "hydrogen", "other_thermal",
                          "hydro", "wind_onshore", "wind_offshore", "solar_upv"]
# The types of the neighbors' merged wind and solar units (neighbor_renewables "bus"), which may mix technologies;
# zonal.nc's `type` dimension has them, after GENERATION_TYPES, only in a run with such units (generation_types)
const MERGED_TYPES = ["wind", "solar"]
# The types with an available power in each hour; the part of it not dispatched is curtailment
const CURTAILABLE_TYPES = ["hydro", "wind_onshore", "wind_offshore", "solar_upv", "wind", "solar"]
const STORAGE_TYPES = ["battery", "pumped_hydro"]
# The values of a wind unit's `technology`, and the name prefixes that genx-tools gives wind units after GenX's
# technologies (src/genx.jl in NY-Energy-Transition/genx-tools)
const WIND_TECHNOLOGIES = Dict("offshore_wind" => "wind_offshore", "onshore_wind" => "wind_onshore")
const WIND_NAME_PREFIXES = ("offshorewind_" => "wind_offshore", "landbasedwind_" => "wind_onshore",
                            "onshore_wind_turbine_" => "wind_onshore")

"""
    wind_type(name, technology)

`wind_offshore` or `wind_onshore` for a wind unit: from `technology` (`offshore_wind` or `onshore_wind`) if it is not
empty, otherwise from the start of the unit's name (WIND_NAME_PREFIXES). `nothing` if `technology` is another value,
or if it is empty and no prefix matches.
"""
function wind_type(name, technology)
    if !(ismissing(technology) || isempty(strip(string(technology))))
        return get(WIND_TECHNOLOGIES, strip(string(technology)), nothing)
    end
    for (prefix, type) in WIND_NAME_PREFIXES
        startswith(string(name), prefix) && return type
    end
    return nothing
end

"""
    thermal_type(unit_type, fuel)

The generation type of a thermal unit from its `UnitType` and `FuelType` (thermal_config.csv): `nuclear` for
`FuelType` Nuclear or Uranium (as genx-tools writes the neighbors' nuclear) or `UnitType` Nuclear; `hydrogen` and
`coal` by fuel; `gas_oil_steam` for a steam turbine burning natural gas or oil; `oil` for any other unit
burning Fuel Oil 2, Fuel Oil 6 or Kerosene; `gas_cc` for a combined cycle burning natural gas or renewable natural gas
(`FuelType` rng); `gas_ct` for a combustion turbine, jet engine or internal combustion engine burning either;
`other_thermal` otherwise.
"""
function thermal_type(unit_type, fuel)
    u = lowercase(strip(string(unit_type)))
    f = lowercase(strip(string(fuel)))
    (f in ("nuclear", "uranium") || u == "nuclear") && return "nuclear"
    f == "hydrogen" && return "hydrogen"
    f == "coal" && return "coal"
    gas = f in ("natural gas", "ng", "rng")      # renewable natural gas burns in the same turbines
    oil = f in ("fuel oil 2", "fuel oil 6", "kerosene")
    (gas || oil) && u == "steam turbine" && return "gas_oil_steam"
    oil && return "oil"
    gas && u == "combined cycle" && return "gas_cc"
    gas && u in ("combustion turbine", "jet engine", "internal combustion") && return "gas_ct"
    return "other_thermal"
end

"""
    generation_types(catalog)

The generation types of zonal.nc's `type` dimension for a run whose units are `catalog` (from unit_catalog):
GENERATION_TYPES, then those of MERGED_TYPES that a unit has.
"""
generation_types(catalog) = vcat(GENERATION_TYPES, filter(t -> t in catalog.type, MERGED_TYPES))

"""
    unit_catalog(; thermal, nuclear, hydrogen, hydro_large, hydro_cap, wind, solar_upv, storage, pumped,
                 neighbor_units=nothing, neighbor_thermal=nothing, neighbor_renewable=nothing,
                 hydrogen_fuel="hydrogen")

One row per unit that the model dispatches, from the tables that build them (config/gen and, with neighbors "nodes",
`neighbor_units` and `neighbor_renewable` from build_neighbors! and config/neighbors/thermal_config.csv): `unit`,
`type` (GENERATION_TYPES, MERGED_TYPES or STORAGE_TYPES), `zone` (a New York zone or a neighbor region), `bus`,
`capacity_mw` (Pmax, or a storage unit's power) and, for a unit whose fuel is counted, `fuel` (otherwise ""),
`heat_rate` (MMBtu/MWh) and `no_load` (MMBtu/h). A wind unit's type comes from wind_type; a neighbor's merged wind or
solar unit, whose `technology` is its kind (merge_by_bus), has the type `wind` or `solar`. Fuel is counted for New
York's thermal and hydrogen units, as in co2_by_unit.csv, and for the neighbors' thermal units whose fuel has a CO2
factor and that have a `fuel_price_column` or, with a constant marginal cost (COST_1), a positive heat rate
(HeatRateLM_1), such as genx-tools' units burning hydrogen (`FuelType` Hydrogen, read as "hydrogen") or renewable
natural gas (`FuelType` rng). The neighbors' nuclear and biomass units, as genx-tools writes them, have a constant cost
and a heat rate, but their fuels (Uranium, Biomass) have no CO2 factor, so their fuel is not counted. A counted fuel
"hydrogen", New York's or a neighbor's, becomes `hydrogen_fuel`: "hydrogen", or "rng" for renewable natural gas, whose
CO2 is biogenic (BIOGENIC_CO2_KG_PER_MMBTU); FULL_SIMULATION.jl checks the option. The Shed_ units, the Sources and
the flexible demand devices are not units here. Stops with an error, before the simulation starts, if a unit name
repeats, wind_type gives no type for a wind unit, or a counted fuel has no CO2 factor in CO2_KG_PER_MMBTU.
"""
function unit_catalog(; thermal, nuclear, hydrogen, hydro_large, hydro_cap, wind, solar_upv, storage, pumped,
                      neighbor_units=nothing, neighbor_thermal=nothing, neighbor_renewable=nothing,
                      hydrogen_fuel="hydrogen")
    cat = DataFrame(unit=String[], type=String[], zone=String[], bus=Int[], capacity_mw=Float64[], fuel=String[],
                    heat_rate=Float64[], no_load=Float64[])
    add!(unit, type, zone, bus, cap; fuel="", heat_rate=0.0, no_load=0.0) =
        push!(cat, (string(unit), type, string(zone), Int(bus), Float64(cap), fuel, Float64(heat_rate),
                    Float64(no_load)))
    for r in eachrow(thermal)
        add!(r.Name, thermal_type(r.UnitType, r.FuelType), r.zone, r.bus_id, r.Pmax; fuel=string(r.FuelType),
             heat_rate=r.HeatRateLM_1, no_load=r.HeatRateLM_0)
    end
    for r in eachrow(nuclear)
        add!(r.Name, "nuclear", r.zone, r.bus_id, r.Pmax)
    end
    for r in eachrow(hydrogen)
        add!(r.name, "hydrogen", r.zone, r.bus_id, r.pmax; fuel="hydrogen", heat_rate=r.hydrogen_heat_rate)
    end
    for r in eachrow(hydro_large)
        add!(r.Name, "hydro", r.zone, r.bus_id, hydro_cap[string(r.Name)])
    end
    technology(r) = hasproperty(r, :technology) ? r.technology : missing
    untyped_wind = String[]
    for r in eachrow(wind)
        type = wind_type(r.Name, technology(r))
        type === nothing ? push!(untyped_wind, string(r.Name)) : add!(r.Name, type, r.zone, r.bus_id, r.Pmax)
    end
    for r in eachrow(solar_upv)
        add!(r.Name, "solar_upv", r.zone, r.bus_id, r.Pmax)
    end
    for r in eachrow(storage)
        add!(r.Name, "battery", r.zone, r.bus_id, r.EndCap)
    end
    for r in eachrow(pumped)
        add!(r.name, "pumped_hydro", r.zone, r.bus_id, r.power_mw)
    end
    uncounted = String[]
    if neighbor_units !== nothing
        th = Dict(string(r.Name) => r for r in eachrow(neighbor_thermal))
        ren = neighbor_renewable === nothing ? Dict() : Dict(string(r.Name) => r for r in eachrow(neighbor_renewable))
        by_technology = Dict("solar" => "solar_upv", "hydro" => "hydro", "storage" => "battery")
        for u in eachrow(neighbor_units)
            tech = haskey(ren, u.unit) ? technology(ren[u.unit]) : missing
            if u.technology in MERGED_TYPES && isequal(tech, u.technology)        # a merged unit (merge_by_bus)
                add!(u.unit, u.technology, u.region, u.bus, u.pmax_mw)
            elseif u.technology == "wind"
                type = wind_type(u.unit, tech)
                type === nothing ? push!(untyped_wind, u.unit) : add!(u.unit, type, u.region, u.bus, u.pmax_mw)
            elseif u.technology == "thermal"
                r = th[u.unit]
                priced = !ismissing(r.fuel_price_column) && !isempty(strip(string(r.fuel_price_column)))
                # build_neighbors! accepts a priced unit whose fuel ACORN does not know (with a warning); its fuel
                # and CO2 are not counted. A unit with a constant cost counts its fuel if ACORN knows the fuel and the
                # unit has a heat rate. genx-tools' Hydrogen is ACORN's hydrogen, which hydrogen_fuel relabels below.
                fuel = string(r.FuelType)
                lowercase(fuel) == "hydrogen" && (fuel = "hydrogen")
                known = haskey(CO2_KG_PER_MMBTU, fuel)
                priced && !known && push!(uncounted, u.unit)
                burns = !ismissing(r.HeatRateLM_1) && Float64(r.HeatRateLM_1) > 0
                counted = known && (priced || burns)
                add!(u.unit, thermal_type(r.UnitType, r.FuelType), u.region, u.bus, u.pmax_mw;
                     fuel=counted ? fuel : "", heat_rate=counted ? r.HeatRateLM_1 : 0.0,
                     no_load=counted ? r.HeatRateLM_0 : 0.0)
            else
                add!(u.unit, by_technology[u.technology], u.region, u.bus, u.pmax_mw)
            end
        end
    end
    isempty(untyped_wind) ||
        error("cannot tell offshore from onshore wind for these wind units: " *
              "$(join(first(untyped_wind, 5), ", "))$(length(untyped_wind) > 5 ? ", ..." : ""). Give each a " *
              "technology of offshore_wind or onshore_wind in config/gen/wind_config.csv (or " *
              "config/neighbors/renewable_config.csv), or leave technology empty and start the name as genx-tools " *
              "does: " * join(first.(WIND_NAME_PREFIXES), "..., ") * "...")
    allunique(cat.unit) || error("unit names repeat across the generator tables: " *
                                 join(unique(cat.unit[nonunique(cat[!, [:unit]])]), ", "))
    isempty(uncounted) || @warn "zonal.nc and unit_summary.csv count no fuel or CO2 for the neighbor units whose " *
                                "fuel has no CO2 factor in CO2_KG_PER_MMBTU: $(join(uncounted, ", "))"
    for f in unique(filter(!isempty, cat.fuel))
        haskey(CO2_KG_PER_MMBTU, f) ||
            error("no CO2 factor for fuel $(f) (units $(join(cat.unit[cat.fuel .== f], ", "))): add it to " *
                  "CO2_KG_PER_MMBTU in src/post_process.jl")
    end
    cat.fuel[cat.fuel .== "NG"] .= "Natural Gas"      # one fuel, two labels in thermal_config.csv
    cat.fuel[cat.fuel .== "hydrogen"] .= hydrogen_fuel
    return cat
end

# Add each row of the long table `df` (DateTime, name, value) times `scale` to a[pos[DateTime], index[name]...]. Rows of
# components without an index are skipped; their names are added to `skipped` when it is given.
function _add_rows!(a, pos, df, index; scale=1.0, skipped=nothing)
    df === nothing && return a
    for (t, n, v) in zip(df.DateTime, df.name, df.value)
        idx = get(index, n, nothing)
        if idx === nothing
            skipped === nothing || push!(skipped, n)
            continue
        end
        a[pos[t], idx...] += scale * v
    end
    return a
end

# Each component's total (or another function `f` of its values) over the hours of the long table `df`
function _totals(df, f=sum)
    df === nothing && return Dict{String, Float64}()
    g = DataFrames.combine(DataFrames.groupby(df, :name), :value => f => :v)
    return Dict(zip(g.name, g.v))
end

# A table of PowerSimulations' results that is indexed by time only (a reserve's or interface's slack, a reserve's
# requirement), as one value per hour; 0 in hours (or for a key) without a value
function _hourly(res, key, pos)
    x = zeros(length(pos))
    df = _read_long(res, key)
    df === nothing && return x
    for (t, v) in zip(df.DateTime, df.value)
        haskey(pos, t) && (x[pos[t]] += v)
    end
    return x
end

# The PTDF row (one entry per bus in `buses`) of the flow that a FlowRateConstraint dual is named after: a branch, or
# PowerNetworkMatrices' merged parallel circuits "<name>double_circuit", whose flow is the sum of its circuits' flows
function _ptdf_row(ptdf, name, branch_names, buses)
    if endswith(name, "double_circuit")
        stem = chop(name; tail=length("double_circuit"))
        circuits = [b for b in branch_names if b == stem || startswith(b, stem * "~")]
        isempty(circuits) && error("no branches for the merged parallel circuits $(name)")
        return [sum(ptdf[c, b] for c in circuits) for b in buses]
    end
    return [ptdf[name, b] for b in buses]
end

"""
    bus_lmps(res, sys, ptdf, base_power, times)

Each bus's LMP in each of `times`, in \$/MWh, from the duals that `price_duals` records, as scripts/nodal_prices.py
computes them: lambda + sum over branches l of PTDF_lb (mu_ub + mu_lb)_l + sum over interfaces i of (sum over the
branches l of i of d_il PTDF_lb) (nu_ub + nu_lb)_i - sum over neighbors g of (sum over g's border branches l of d_gl
PTDF_lb) eta_g, divided by base_power. lambda is the dual of CopperPlateBalanceConstraint, mu of FlowRateConstraint, nu
of InterfaceFlowLimit and eta of TieNetFlowConstraint (with tie_hurdle), d_il the direction of branch l in interface i,
and d_gl that of border branch l into New York. docs/outputs.md derives the formula and its signs from PowerSimulations
0.33.5's constraints and the docstring of `shadow_price` in JuMP 1.30.0, and says how penalties enter the prices. The
links of an interface have no PTDF and add nothing. Returns `(buses, lmp, lambda)`, or nothing without the balance
duals or with more than one subnetwork.
"""
function bus_lmps(res, sys, ptdf, base_power, times)
    lam = _read_long(res, "CopperPlateBalanceConstraint__System")
    if lam === nothing
        @warn "price_duals is on but the results have no CopperPlateBalanceConstraint duals; zonal.nc has no LMPs"
        return nothing
    end
    if length(unique(lam.name)) != 1
        @warn "The system has $(length(unique(lam.name))) subnetworks; zonal.nc has no LMPs"
        return nothing
    end
    pos = Dict(t => i for (i, t) in enumerate(times))
    buses = sort(PSY.get_number.(PSY.get_components(PSY.ACBus, sys)))
    branch_names = vcat(PSY.get_name.(PSY.get_components(PSY.Line, sys)),
                        PSY.get_name.(PSY.get_components(PSY.Transformer2W, sys)))
    lambda = _hourly(res, "CopperPlateBalanceConstraint__System", pos)
    lmp = repeat(lambda, 1, length(buses))
    branch_row(n) = _ptdf_row(ptdf, n, branch_names, buses)
    # an interface's row is the directed sum of its branches' rows; its links (direction 0 here) have no PTDF
    function interface_row(n)
        row = zeros(length(buses))
        for (br, d) in PSY.get_direction_mapping(PSY.get_component(PSY.TransmissionInterface, sys, n))
            d == 0 || (row .+= d .* branch_row(br))
        end
        return row
    end
    # tie_hurdle's constraint for a neighbor (tie_price_row in neighbors.jl), whose duals the run records only with the
    # hurdle, so the borders are found only then
    borders = nothing
    function tie_row(g)
        borders === nothing && (borders = tie_borders(sys))
        return tie_price_row(borders[g].branches, branch_row)
    end
    keys_rows = [("FlowRateConstraint__Line__ub", branch_row), ("FlowRateConstraint__Line__lb", branch_row),
                 ("FlowRateConstraint__Transformer2W__ub", branch_row),
                 ("FlowRateConstraint__Transformer2W__lb", branch_row),
                 ("InterfaceFlowLimit__TransmissionInterface__ub", interface_row),
                 ("InterfaceFlowLimit__TransmissionInterface__lb", interface_row),
                 ("TieNetFlowConstraint__Area", tie_row)]
    for (key, row_of) in keys_rows
        df = _read_long(res, key)
        df === nothing && continue
        # each constraint's duals over the hours, times the PTDF row of the flow it limits
        for g in DataFrames.groupby(df, :name)
            mu = zeros(length(times))
            for (t, v) in zip(g.DateTime, g.value)
                mu[pos[t]] += v
            end
            any(!iszero, mu) && (lmp .+= mu * transpose(row_of(first(g.name))))
        end
    end
    return (buses=buses, lmp=lmp ./ base_power, lambda=lambda ./ base_power)
end

"""
    export_zonal_results(res, sys, path; catalog, ny_zones, load_stages, flex_devices, shed_units, base_power,
                         hydro_available, storage_discharge_cost, ptdf=nothing, attrib=[])

Write `zonal.nc`, the hourly results by zone, and `unit_summary.csv`, each unit's totals over the simulated hours, to
`path`; docs/outputs.md describes both. The zones are the areas of the system's buses: `ny_zones` (New York's zones
with load) first, then the others (the neighbor regions with neighbors "nodes", the external areas with
`external_buses`), each group sorted. `catalog` is
from unit_catalog; `load_stages` maps each zone to its hourly series (MW) `gross` (the sum of the load components),
`dpv` and `small_hydro` (the distributed solar and small hydro subtracted from it) and `dropped` (the part of them lost
in hours when the clamp at 0 sets bus loads to 0); `flex_devices` is from add_flexible_demand!, `shed_units` from
add_shed_units! (or nothing), `hydro_available` as for export_curtailment, `storage_discharge_cost` the option
(\$/MWh), and `ptdf` the network's PTDF, for the LMPs (with `price_duals`; `nothing`, the default, leaves them out).
`attrib` sets zonal.nc's global attributes. Prints the largest hourly residual of any zone's energy balance.
"""
function export_zonal_results(res, sys, path; catalog, ny_zones, load_stages, flex_devices, shed_units, base_power,
                              hydro_available, storage_discharge_cost, ptdf=nothing, attrib=Pair{String, Any}[])
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    zone_of_bus = Dict(PSY.get_number(b) => PSY.get_name(PSY.get_area(b)) for b in PSY.get_components(PSY.ACBus, sys))
    areas = unique(values(zone_of_bus))
    zones = vcat(sort(intersect(areas, ny_zones)), sort(setdiff(areas, ny_zones)))
    zi = Dict(z => i for (i, z) in enumerate(zones))
    types = generation_types(catalog)
    ti = Dict(t => i for (i, t) in enumerate(types))
    si = Dict(t => i for (i, t) in enumerate(STORAGE_TYPES))
    bus_zone_of(c) = zone_of_bus[PSY.get_number(PSY.get_bus(c))]
    # a unit's zone is its bus's, where its power enters the network (FULL_SIMULATION.jl warns where a table differs)
    catalog = DataFrames.transform(catalog, :bus => DataFrames.ByRow(b -> zone_of_bus[b]) => :zone)

    load_long = _read_long(res, "ActivePowerTimeSeriesParameter__StandardLoad")
    times = sort(unique(load_long.DateTime))
    pos = Dict(t => i for (i, t) in enumerate(times))
    hours = _hour_index.(times)
    nt, nz = length(times), length(zones)
    thermal = _read_long(res, "ActivePowerVariable__ThermalStandard")
    shed_zone = shed_units === nothing ? Dict{String, String}() :
                Dict(string(r.unit) => string(r.zone) for r in eachrow(shed_units))

    # --- generation, storage, curtailment, fuel and CO2 ---
    gen_units = filter(r -> r.type in types, catalog)
    gen_index = Dict(r.unit => (zi[r.zone], ti[r.type]) for r in eachrow(gen_units))
    generation = zeros(nt, nz, length(types))
    unknown = Set{String}()
    # Each table is reduced as it is read and then dropped; unit_summary.csv's totals are computed on the way
    gen_total, hours_on = Dict{String, Float64}(), Dict{String, Int}()
    function unit_totals!(df)
        mergewith!(+, gen_total, _totals(df))
        mergewith!(+, hours_on, _totals(df, x -> count(>(1e-3), x)))
    end
    for key in ("ActivePowerVariable__RenewableDispatch", "ActivePowerVariable__HydroDispatch",
                "ActivePowerVariable__HydroTurbine")
        df = _read_long(res, key)
        _add_rows!(generation, pos, df, gen_index; skipped=unknown)
        unit_totals!(df)
    end
    _add_rows!(generation, pos, thermal, gen_index; skipped=unknown)
    unit_totals!(thermal)
    setdiff!(unknown, keys(shed_zone))

    sto_index = Dict(r.unit => (zi[r.zone], si[r.type]) for r in eachrow(catalog) if r.type in STORAGE_TYPES)
    storage = Dict(name => zeros(nt, nz, length(STORAGE_TYPES)) for name in ("charge", "discharge", "energy"))
    charge_total = Dict{String, Float64}()
    for (key, name) in (("ActivePowerInVariable__EnergyReservoirStorage", "charge"),
                        ("ActivePowerOutVariable__EnergyReservoirStorage", "discharge"),
                        ("EnergyVariable__EnergyReservoirStorage", "energy"))
        df = _read_long(res, key)
        _add_rows!(storage[name], pos, df, sto_index; skipped=unknown)
        name == "charge" && (charge_total = _totals(df))
        name == "discharge" && unit_totals!(df)
    end

    # Available and curtailed power of the curtailable types; NaN for the other types
    curtailable = filter(r -> r.type in CURTAILABLE_TYPES, catalog)
    available = fill(NaN, nt, nz, length(types))
    curtailed = fill(NaN, nt, nz, length(types))
    for t in intersect(CURTAILABLE_TYPES, types)
        available[:, :, ti[t]] .= 0.0
        curtailed[:, :, ti[t]] .= 0.0
    end
    cur = _curtailment_hourly(res, Set(curtailable.unit); hydro_available=hydro_available, base_power=base_power)
    cur_index = Dict(r.unit => (zi[r.zone], ti[r.type]) for r in eachrow(curtailable))
    _add_rows!(available, pos, DataFrames.select(cur, :DateTime, :name, :available_mw => :value), cur_index)
    _add_rows!(curtailed, pos, DataFrames.select(cur, :DateTime, :name, :curtailed_mw => :value), cur_index)
    avail_total = _totals(DataFrames.select(cur, :name, :available_mw => :value))
    curt_total = _totals(DataFrames.select(cur, :name, :curtailed_mw => :value))
    cur = nothing

    burners = filter(r -> !isempty(r.fuel), catalog)
    fuels = sort(unique(burners.fuel))
    fi = Dict(f => i for (i, f) in enumerate(fuels))
    burner = Dict(r.unit => r for r in eachrow(burners))
    fuel = zeros(nt, nz, length(fuels))
    co2, co2_biogenic = zeros(nt, nz), zeros(nt, nz)
    for (t, n, v) in zip(thermal.DateTime, thermal.name, thermal.value)
        haskey(burner, n) || continue
        u = burner[n]
        mmbtu = _fuel_mmbtu(u.heat_rate, u.no_load, v)
        emitted = unit_co2(u.fuel, mmbtu)
        fuel[pos[t], zi[u.zone], fi[u.fuel]] += mmbtu
        co2[pos[t], zi[u.zone]] += emitted.fossil
        co2_biogenic[pos[t], zi[u.zone]] += emitted.biogenic
    end
    burn = filter(r -> haskey(burner, r.name), thermal)
    burn.fuel = [_fuel_mmbtu(burner[n].heat_rate, burner[n].no_load, v) for (n, v) in zip(burn.name, burn.value)]
    burn.co2 = [unit_co2(burner[n].fuel, f).fossil for (n, f) in zip(burn.name, burn.fuel)]
    burn.co2_biogenic = [unit_co2(burner[n].fuel, f).biogenic for (n, f) in zip(burn.name, burn.fuel)]
    fuel_total = _totals(DataFrames.select(burn, :name, :fuel => :value))
    co2_total = _totals(DataFrames.select(burn, :name, :co2 => :value))
    co2_biogenic_total = _totals(DataFrames.select(burn, :name, :co2_biogenic => :value))
    burn = nothing

    # --- production cost ---
    # PowerSimulations' ProductionCostExpression of each unit, Source and Shed_ unit, in $ for its hour.
    # StorageSystemsSimulations 0.15.1 adds storage's cost to the objective without that expression. In ACORN,
    # discharging storage costs storage_discharge_cost $/MWh and charging costs nothing (FULL_SIMULATION.jl,
    # storage_cost).
    source_index = Dict(PSY.get_name(s) => (zi[bus_zone_of(s)],) for s in PSY.get_components(PSY.Source, sys))
    shed_index = Dict(u => (zi[z],) for (u, z) in shed_zone)
    cost = zeros(nt, nz, length(types))
    source_cost, unserved_cost = zeros(nt, nz), zeros(nt, nz)
    cost_total = Dict{String, Float64}()
    for key in PSI.list_expression_names(res)
        startswith(key, "ProductionCostExpression__") || continue
        df = _read_long(res, key)
        _add_rows!(cost, pos, df, gen_index)
        _add_rows!(source_cost, pos, df, source_index)
        _add_rows!(unserved_cost, pos, df, shed_index)
        mergewith!(+, cost_total, _totals(df))
        df === nothing || union!(unknown, n for n in unique(df.name)
                                 if !(haskey(gen_index, n) || haskey(source_index, n) || haskey(shed_index, n)))
    end
    storage_cost = storage["discharge"] .* storage_discharge_cost
    unserved = zeros(nt, nz)
    _add_rows!(unserved, pos, thermal, shed_index)
    thermal = nothing

    # --- load and flexible demand ---
    load_index = Dict(PSY.get_name(l) => (zi[bus_zone_of(l)],) for l in PSY.get_components(PSY.StandardLoad, sys))
    # PowerSimulations states a load's parameter as a negative injection
    load = zeros(nt, nz)
    _add_rows!(load, pos, load_long, load_index; scale=-1.0)
    stage(name) = [haskey(load_stages, z) ? load_stages[z][name][h] : 0.0 for h in hours, z in zones]
    gross, dpv, small_hydro, dropped = stage(:gross), stage(:dpv), stage(:small_hydro), stage(:dropped)

    flex_index = Dict(string(r.device) => (zi[string(r.zone)],) for r in eachrow(flex_devices))
    flex = Dict(name => zeros(nt, nz) for name in ("deferred", "added", "backlog"))
    for (key, name) in (("FlexLoadDeferred__ShiftablePowerLoad", "deferred"),
                        ("FlexLoadAdded__ShiftablePowerLoad", "added"),
                        ("FlexLoadBacklog__ShiftablePowerLoad", "backlog"))
        _add_rows!(flex[name], pos, _read_long(res, key), flex_index; skipped=unknown)
    end
    # PowerSimulations 0.33.5 has one balance slack per subnetwork, named after the subnetwork's reference bus
    # (network_slack_variables.jl)
    ref_index = Dict(string(b) => (zi[z],) for (b, z) in zone_of_bus)
    slack_up_z, slack_down_z = zeros(nt, nz), zeros(nt, nz)
    slack_long = _read_long(res, "SystemBalanceSlackUp__System")
    _add_rows!(slack_up_z, pos, slack_long, ref_index)
    _add_rows!(slack_down_z, pos, _read_long(res, "SystemBalanceSlackDown__System"), ref_index)
    slack_up, slack_down = vec(sum(slack_up_z; dims=2)), vec(sum(slack_down_z; dims=2))
    ref_buses = slack_long === nothing ?
        sort(PSY.get_number.(PSY.get_components(b -> PSY.get_bustype(b) == PSY.ACBusTypes.REF, PSY.ACBus, sys))) :
        sort(unique(parse.(Int, slack_long.name)))
    ref_zones = unique(zone_of_bus[b] for b in ref_buses)

    # --- interchange: branches and links between zones, and the Sources ---
    pair_of = Dict{String, Tuple{String, Float64}}()    # branch or link => ("<a>-><b>", sign of its flow from a to b)
    links = collect(PSY.get_components(PSY.TwoTerminalGenericHVDCLine, sys))
    for br in vcat(collect(PSY.get_components(PSY.Line, sys)), collect(PSY.get_components(PSY.Transformer2W, sys)),
                   links)
        arc = PSY.get_arc(br)
        fz, tz = zone_of_bus[PSY.get_number(arc.from)], zone_of_bus[PSY.get_number(arc.to)]
        fz == tz && continue
        a, b = sort([fz, tz])
        pair_of[PSY.get_name(br)] = ("$(a)->$(b)", fz == a ? 1.0 : -1.0)
    end
    pairs = sort(unique(first.(values(pair_of))))
    pair_index = Dict(p => i for (i, p) in enumerate(pairs))
    flow = zeros(nt, length(pairs))
    for key in ("PTDFBranchFlow__Line", "PTDFBranchFlow__Transformer2W",
                "FlowActivePowerVariable__TwoTerminalGenericHVDCLine")
        df = _read_long(res, key)
        df === nothing && continue
        for (t, n, v) in zip(df.DateTime, df.name, df.value)
            # merged parallel circuits are named after their first circuit, with "double_circuit" appended
            n = endswith(n, "double_circuit") ? chop(n; tail=length("double_circuit")) : n
            haskey(pair_of, n) || continue
            p, s = pair_of[n]
            flow[pos[t], pair_index[p]] += s * v
        end
    end
    imports, exports = zeros(nt, nz), zeros(nt, nz)
    for (j, p) in enumerate(pairs)
        a, b = split(p, "->")
        for i in 1:nt
            v = flow[i, j]
            if v >= 0
                exports[i, zi[a]] += v
                imports[i, zi[b]] += v
            else
                imports[i, zi[a]] -= v
                exports[i, zi[b]] -= v
            end
        end
    end
    source_import, source_export = zeros(nt, nz), zeros(nt, nz)
    _add_rows!(source_import, pos, _read_long(res, "ActivePowerOutVariable__Source"), source_index; skipped=unknown)
    _add_rows!(source_export, pos, _read_long(res, "ActivePowerInVariable__Source"), source_index; skipped=unknown)
    imports .+= source_import
    exports .+= source_export

    # --- reserves ---
    products = sort(unique(last(split(k, "__")) for k in PSI.list_variable_names(res)
                           if startswith(k, "ActivePowerReserveVariable__")))
    provision = zeros(nt, nz, length(products))
    requirement, shortfall = zeros(nt, length(products)), zeros(nt, length(products))
    for (k, p) in enumerate(products)
        provider_index = Dict(r.unit => (zi[r.zone], k) for r in eachrow(catalog))
        for key in PSI.list_variable_names(res)
            startswith(key, "ActivePowerReserveVariable__") && endswith(key, "__$(p)") || continue
            _add_rows!(provision, pos, _read_long(res, key), provider_index; skipped=unknown)
        end
        for key in PSI.list_variable_names(res)
            startswith(key, "ReserveRequirementSlack__") && endswith(key, "__$(p)") &&
                (shortfall[:, k] .+= _hourly(res, key, pos))
        end
        for key in PSI.list_parameter_names(res)
            startswith(key, "RequirementTimeSeriesParameter__") && endswith(key, "__$(p)") &&
                (requirement[:, k] .+= _hourly(res, key, pos))
        end
    end

    # --- interfaces' slack ---
    interfaces = sort(PSY.get_name.(PSY.get_components(PSY.TransmissionInterface, sys)))
    if_up, if_down = zeros(nt, length(interfaces)), zeros(nt, length(interfaces))
    for (j, n) in enumerate(interfaces)
        if_up[:, j] .= _hourly(res, "InterfaceFlowSlackUp__TransmissionInterface__$(n)", pos)
        if_down[:, j] .= _hourly(res, "InterfaceFlowSlackDown__TransmissionInterface__$(n)", pos)
    end

    # --- LMPs: each zone's load-weighted mean of its buses' prices (the mean, in an hour without load) ---
    prices = ptdf === nothing ? nothing : bus_lmps(res, sys, ptdf, base_power, times)
    if prices !== nothing
        bus_load = zeros(nt, length(prices.buses))
        bi = Dict(b => i for (i, b) in enumerate(prices.buses))
        _add_rows!(bus_load, pos, load_long,
                   Dict(PSY.get_name(l) => (bi[PSY.get_number(PSY.get_bus(l))],)
                        for l in PSY.get_components(PSY.StandardLoad, sys)); scale=-1.0)
        lmp = zeros(nt, nz)
        for (k, z) in enumerate(zones)
            cols = [i for (i, b) in enumerate(prices.buses) if zone_of_bus[b] == z]
            w = bus_load[:, cols]
            total = sum(w; dims=2)
            weighted = sum(w .* prices.lmp[:, cols]; dims=2) ./ total
            plain = sum(prices.lmp[:, cols]; dims=2) ./ length(cols)
            lmp[:, k] .= ifelse.(vec(total) .> 0, vec(weighted), vec(plain))
        end
    end

    isempty(unknown) ||
        @warn "zonal.nc leaves out components that it cannot place in a zone: $(join(sort(collect(unknown)), ", "))"

    # --- each zone's energy balance; the reference-bus slack belongs to the reference bus's zone ---
    supply = dropdims(sum(generation; dims=3); dims=3) .+ dropdims(sum(storage["discharge"]; dims=3); dims=3) .+
             imports .+ unserved .+ flex["deferred"]
    demand = load .+ dropdims(sum(storage["charge"]; dims=3); dims=3) .+ exports .+ flex["added"]
    supply .+= slack_up_z
    demand .+= slack_down_z
    residual = maximum(abs.(supply .- demand); init=0.0)
    residual > 0.1 && @warn "zonal.nc: a zone's energy balance is off by up to $(round(residual; sigdigits=3)) MW in " *
                            "an hour; a unit, flow or load is missing from the zonal arrays or counted twice"

    # --- zonal.nc ---
    NCDataset(joinpath(path, "zonal.nc"), "c";
              attrib=vcat(attrib, ["reference_buses" => join(ref_buses, ","),
                                   "reference_zones" => join(ref_zones, ",")])) do ds
        defDim(ds, "time", nt)
        units = "hours since " * Dates.format(first(times), "yyyy-mm-dd HH:MM:SS")
        defVar(ds, "time", Int64, ("time",); attrib=["units" => units, "calendar" => "standard"])[:] = times
        for (dim, labels) in (("zone", zones), ("type", types), ("storage_type", STORAGE_TYPES),
                              ("fuel", fuels), ("reserve", products), ("interface", interfaces),
                              ("zone_pair", pairs))
            defDim(ds, dim, length(labels))
            defVar(ds, dim, string.(labels), (dim,))
        end
        defVar(ds, "zone_in_new_york", Int8[z in ny_zones for z in zones], ("zone",);
               attrib=["long_name" => "1 for a New York zone, 0 for a neighbor region or external area"])
        defVar(ds, "zone_pair_from", [String(first(split(p, "->"))) for p in pairs], ("zone_pair",))
        defVar(ds, "zone_pair_to", [String(last(split(p, "->"))) for p in pairs], ("zone_pair",))
        # `dims` in the order xarray reads (time first); NCDatasets reverses the order of a Julia array's dimensions.
        # Stored as float32, about seven significant digits, which halves the file's size; the sums above are in
        # float64.
        put(name, a, dims, unit, long_name) =
            defVar(ds, name, Float32.(permutedims(a, ndims(a):-1:1)), reverse(dims); deflatelevel=4, shuffle=true,
                   attrib=["units" => unit, "long_name" => long_name])
        tz, tzt, tzs = ("time", "zone"), ("time", "zone", "type"), ("time", "zone", "storage_type")
        put("generation_mw", generation, tzt, "MW", "generation by type")
        put("available_mw", available, tzt, "MW", "available power of the curtailable types (NaN for other types)")
        put("curtailed_mw", curtailed, tzt, "MW", "curtailed power of the curtailable types (NaN for other types)")
        put("storage_charge_mw", storage["charge"], tzs, "MW", "storage charging")
        put("storage_discharge_mw", storage["discharge"], tzs, "MW", "storage discharging")
        put("storage_energy_mwh", storage["energy"], tzs, "MWh", "stored energy at the end of the hour")
        put("load_gross_mw", gross, tz, "MW", "sum of the load components")
        put("dpv_mw", dpv, tz, "MW", "distributed solar subtracted from the load")
        put("small_hydro_mw", small_hydro, tz, "MW", "small hydro subtracted from the load")
        put("behind_meter_curtailed_mw", dropped, tz, "MW",
            "distributed solar and small hydro lost where bus loads are clamped at 0")
        put("load_mw", load, tz, "MW", "load on the zone's buses, before flexible demand moves any")
        put("flex_deferred_mw", flex["deferred"], tz, "MW", "load that flexible demand takes out of the hour")
        put("flex_added_mw", flex["added"], tz, "MW", "load that flexible demand adds in the hour")
        put("flex_backlog_mwh", flex["backlog"], tz, "MWh",
            "flexible demand's backlog at the end of the hour (positive: owed; negative: served early)")
        put("load_after_flex_mw", load .- flex["deferred"] .+ flex["added"], tz, "MW", "load after flexible demand")
        put("unserved_mw", unserved, tz, "MW", "load shed by the Shed_ units")
        put("reference_bus_unserved_mw", slack_up, ("time",), "MW", "system balance slack up, at the reference bus")
        put("reference_bus_excess_mw", slack_down, ("time",), "MW",
            "system balance slack down, at the reference bus")
        put("flow_mw", flow, ("time", "zone_pair"), "MW",
            "net flow over the branches and links between two zones, positive from zone_pair_from to zone_pair_to")
        put("import_mw", imports, tz, "MW", "flow into the zone from other zones, regions and Sources")
        put("export_mw", exports, tz, "MW", "flow out of the zone to other zones, regions and Sources")
        put("source_import_mw", source_import, tz, "MW", "imports from the Sources at the zone's buses")
        put("source_export_mw", source_export, tz, "MW", "exports to the Sources at the zone's buses")
        put("co2_t", co2, tz, "t", "fossil CO2 emitted in the hour")
        put("co2_biogenic_t", co2_biogenic, tz, "t", "biogenic CO2 emitted in the hour")
        put("fuel_mmbtu", fuel, ("time", "zone", "fuel"), "MMBtu", "fuel burned in the hour")
        put("production_cost_usd", cost, tzt, "USD", "production cost in the hour (PowerSimulations' objective terms)")
        put("storage_cost_usd", storage_cost, tzs, "USD", "storage discharge cost in the hour")
        put("source_cost_usd", source_cost, tz, "USD", "the Sources' import cost less their export revenue")
        put("unserved_cost_usd", unserved_cost, tz, "USD", "cost of the load shed by the Shed_ units")
        put("reserve_provision_mw", provision, ("time", "zone", "reserve"), "MW", "reserve provided")
        put("reserve_requirement_mw", requirement, ("time", "reserve"), "MW", "reserve requirement")
        put("reserve_shortfall_mw", shortfall, ("time", "reserve"), "MW", "reserve requirement not met (slack)")
        defVar(ds, "interface_kind", [is_branch_rating(n) ? "branch" : "interface" for n in interfaces], ("interface",);
               attrib=["long_name" => "branch: a BR_<branch> interface, which limits one branch's flow to its " *
                                      "rating; interface: the others"])
        put("interface_slack_up_mw", if_up, ("time", "interface"), "MW", "flow above the interface's upper limit")
        put("interface_slack_down_mw", if_down, ("time", "interface"), "MW",
            "flow below the interface's lower limit")
        if prices !== nothing
            put("lmp_usd_per_mwh", lmp, tz, "USD/MWh", "load-weighted mean of the zone's bus LMPs")
            put("system_lambda_usd_per_mwh", prices.lambda, ("time",), "USD/MWh", "dual of the system balance")
        end
    end

    # --- unit_summary.csv ---
    summary = DataFrames.select(catalog, :unit, :type, :zone, :bus, :capacity_mw)
    curt_ok = Set(curtailable.unit)
    summary.generation_mwh = [get(gen_total, u, 0.0) for u in summary.unit]
    summary.charge_mwh = [get(charge_total, u, 0.0) for u in summary.unit]
    summary.hours_running = [get(hours_on, u, 0) for u in summary.unit]
    summary.fuel_mmbtu = [get(fuel_total, u, 0.0) for u in summary.unit]
    summary.co2_t = [get(co2_total, u, 0.0) for u in summary.unit]
    summary.co2_biogenic_t = [get(co2_biogenic_total, u, 0.0) for u in summary.unit]
    summary.available_mwh = [u in curt_ok ? get(avail_total, u, 0.0) : missing for u in summary.unit]
    summary.curtailed_mwh = [u in curt_ok ? get(curt_total, u, 0.0) : missing for u in summary.unit]
    summary.cost_usd = [r.type in STORAGE_TYPES ? summary.generation_mwh[i] * storage_discharge_cost :
                        get(cost_total, r.unit, 0.0) for (i, r) in enumerate(eachrow(summary))]
    sort!(summary, [:type, :zone, :unit])
    CSV.write(joinpath(path, "unit_summary.csv"), summary)

    println("Zonal results in $(path): $(nz) zones, $(length(pairs)) zone pairs, $(nt) hours; largest hourly " *
            "residual of a zone's energy balance $(round(residual; sigdigits=3)) MW" *
            (prices === nothing ? "" : "; mean LMP $(round(sum(lmp) / length(lmp); digits=2)) \$/MWh"))
    return
end
