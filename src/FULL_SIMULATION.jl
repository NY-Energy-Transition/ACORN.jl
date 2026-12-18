# src/run_year.jl
const SCRIPT_START = time()   # timing.json's first stage, packages, starts here; Julia's own startup is in no stage
using CSV, DataFrames, Dates, JSON, NCDatasets, Statistics, TimeSeries
using InfrastructureSystems, PowerSystems, PowerSimulations
using JuMP, StorageSystemsSimulations, HydroPowerSimulations   # the solver package is loaded below, from "solver"
import ACORN   # thermal_formulation "full_load_dispatch" (src/model/full_load_dispatch.jl)

const PSY = PowerSystems
const PSI = PowerSimulations
const IS  = InfrastructureSystems

ENV["SIENNA_RANDOM_SEED"] = "12345"

# Two orders in the model would otherwise change from run to run, and with them, where a step has several optimal
# solutions, the one the solver returns, which the later steps inherit through the storage and hydro levels:
# - PowerSimulations orders a time series parameter's JuMP parameters by the series' UUIDs, which InfrastructureSystems
#   draws from UUIDs.uuid4(), whose generator no seed reaches. Here they come from a generator seeded with
#   SIENNA_RANDOM_SEED.
# - StorageSystemsSimulations orders a storage unit's reserve variables and constraints by a Set of the reserves, which
#   hashes them by their memory addresses. Here a service is hashed by its UUID.
import Random
isdefined(IS, :make_uuid) || error("InfrastructureSystems.make_uuid is gone, so the UUIDs can't be seeded")
let rng = Random.Xoshiro(IS.get_random_seed())
    @eval IS make_uuid() = UUIDs.uuid4($rng)
end
Base.hash(s::PSY.Service, h::UInt) = hash(IS.get_uuid(s), h)

include(joinpath(@__DIR__, "parsing_utils.jl"))
include(joinpath(@__DIR__, "year_overlap.jl"))
include(joinpath(@__DIR__, "network_options.jl"))
include(joinpath(@__DIR__, "post_process.jl"))
include(joinpath(@__DIR__, "neighbors.jl"))
include(joinpath(@__DIR__, "hydro_periods.jl"))
include(joinpath(@__DIR__, "flexible_demand.jl"))
include(joinpath(@__DIR__, "zonal_results.jl"))

# timing.json records each stage's seconds and the process's peak memory up to the stage's end. Sys.maxrss() never
# decreases, so the last stage that raised it set the peak.
stage_marks = Tuple{String, Float64, Int}[("start", SCRIPT_START, 0)]
mark_stage!(name) = push!(stage_marks, (name, time(), Int(Sys.maxrss())))
mark_stage!("packages")


# Reserve requirements and the units that provide them count only the components for which `keep` is true (with
# neighbors "nodes", New York's). A requirement is in per unit of the system's `base_power` (MW).
function add_reserves(sys; base_power, reg_frac=0.05, spin_frac=0.10, keep=x -> true)
    PSY.set_units_base_system!(sys, UnitSystem.NATURAL_UNITS)

    # --- Reg_Up: 5% of gross load ---
    loads = collect(get_components(keep, StandardLoad, sys))
    ts_ts = get_time_series_timestamps(SingleTimeSeries, loads[1], "max_active_power")
    reg_ts = sum(get_time_series_values(SingleTimeSeries, l, "max_active_power") for l in loads) .* reg_frac

    reg = PSY.VariableReserve{ReserveUp}(
        name="Reg_Up", available=true, time_frame=60,
        requirement=maximum(reg_ts)/base_power,
        deployed_fraction=0.0, max_participation_factor=0.5,
        max_output_fraction=0.5, sustained_time=3600.0)
    
    add_service!(sys, reg, get_components(x -> keep(x) && !(x isa StaticLoad) && !(x isa PSY.Source),
                                          StaticInjection, sys))
    #add_service!(sys, reg, get_components(x -> x isa ThermalGen, StaticInjection, sys))

    
    add_time_series!(sys, reg,
        SingleTimeSeries("requirement", TimeArray(ts_ts, reg_ts ./ maximum(reg_ts)),
                         scaling_factor_multiplier=get_requirement))

    # --- Flex_Up: 10% of available renewable output ---
    rens = collect(get_components(x -> keep(x) && get_available(x), PSY.RenewableGen, sys))
    if !isempty(rens)
        spin_ts = sum(get_time_series_values(SingleTimeSeries, r, "max_active_power") for r in rens) .* spin_frac
        spin = PSY.VariableReserve{ReserveUp}(
            name="Flex_Up", available=true, time_frame=60.0,
            requirement=maximum(spin_ts)/base_power,
            deployed_fraction=0.0, max_participation_factor=0.5,
            max_output_fraction=1.0, sustained_time=3600.0)
        add_service!(sys, spin, get_components(x -> keep(x) && !(x isa StaticLoad) && !(x isa RenewableGen) &&
                                                 !(x isa PSY.Source), StaticInjection, sys))
        #add_service!(sys, spin, get_components(x -> x isa ThermalGen, StaticInjection, sys))

        add_time_series!(sys, spin,
            SingleTimeSeries("requirement", TimeArray(ts_ts, spin_ts ./ maximum(spin_ts)),
                             scaling_factor_multiplier=get_requirement))
    end

    PSY.set_units_base_system!(sys, UnitSystem.SYSTEM_BASE)
    return sys
end

###############################################################################
# Load configuration
###############################################################################
config_path = length(ARGS) >= 1 ? ARGS[1] : joinpath(ENV["RUN_DIR"], "simulation.json")
config = JSON.parsefile(config_path)

climate_scenario   = ENV["CLIMATE_SCENARIO"]
base_power         = Float64(config["base_power"])
fuel_price_file = joinpath(ENV["PROJECT_DIR"], config["fuel_price_file"])
load_shed_penalty = config["load_shed_penalty"]
# sim_year passed as second argument from run_simulation.sh
length(ARGS) >= 2 || error("Usage: julia FULL_SIMULATION.jl <config_path> <sim_year>")
sim_year = parse(Int, ARGS[2])
println("Processing year: $(sim_year)")

# Options this fork adds to sienna_ny (described in src/network_options.jl); with a key missing, the model is
# upstream sienna_ny's.
transmission_ratings = get(config, "transmission_ratings", "static")
tie_limits_mode      = get(config, "tie_limits", "static")
neighbor_tie_caps    = get(config, "neighbor_tie_caps", "hourly")
source_schedules     = get(config, "source_schedules", "none")
internal_slack       = get(config, "internal_interface_slack", true)
interface_penalty    = get(config, "interface_penalty", nothing)
zonal_shedding       = get(config, "zonal_shedding", false)
thermal_formulation  = get(config, "thermal_formulation", "basic_dispatch")
# With full_load_dispatch: the floors of the units that must keep running, and their ramp limits by unit type;
# ny_output_floor, a fraction of Pmax, replaces output_floor's column for New York's nuclear units
output_floor         = get(config, "output_floor", "practice")
ny_output_floor      = get(config, "ny_output_floor", nothing)
floor_ramp           = get(config, "floor_ramp", Dict{String, Any}())
# false, or the quantile of each fleet's capacity in forced outage at the hour's temperature
# (src/model/thermal_derating.jl)
thermal_derating     = get(config, "thermal_derating", false)
source_reservation   = get(config, "source_reservation", true)
# Multiplies New York's load after load_scaling (distributed solar, small hydro and the neighbors' load unchanged)
ny_load_multiplier   = get(config, "ny_load_multiplier", 1.0)
solver_name          = lowercase(get(config, "solver", "gurobi"))
mip_gap              = Float64(get(config, "mip_gap", 1e-2))
time_limit           = Float64(get(config, "time_limit", 10000.0))
solver_threads       = get(config, "threads", nothing)
start_step           = Int(get(config, "start_step", 1))
max_steps            = get(config, "max_steps", nothing)
price_duals          = get(config, "price_duals", false)
export_price         = get(config, "export_price", 0.01)
neighbors_mode       = get(config, "neighbors", "sources")
neighbor_ev          = get(config, "neighbor_ev", false)
neighbor_renewables  = get(config, "neighbor_renewables", "units")
storage_discharge_cost = get(config, "storage_discharge_cost", 1.0)
storage_reservation  = get(config, "storage_reservation", false)
hydro_energy_periods = get(config, "hydro_energy_periods", false)
external_buses       = get(config, "external_buses", false)
warm_start           = get(config, "warm_start", false)
branch_flow_limits   = get(config, "branch_flow_limits", "auto")
monitored_branches   = get(config, "monitored_branches", "limited")
# "zonal": zonal.nc and unit_summary.csv (src/zonal_results.jl) with ACORN's CSV files; "full" also writes
# PowerSimulations' own tables to results.nc
results_detail       = get(config, "results_detail", "zonal")
# NYSERDA's 2040 values (FLEX_DEFAULTS in src/flexible_demand.jl) apply without the key and to any component or field
# it leaves out
flexible_demand      = flexible_demand_settings(get(config, "flexible_demand", nothing), config["horizon"])
# Days of the previous and the next year's series around the year (src/year_overlap.jl); 0 simulates the year alone
overlap_days         = get(config, "overlap_days", 0)
# The fuel of the hydrogen units in the CO2 outputs, New York's and the neighbors' (FuelType Hydrogen): "hydrogen" (no
# CO2) or "rng", renewable natural gas, whose CO2 goes to co2_biogenic_t and co2_by_unit.csv's co2_biogenic_t, not
# co2_t. Dispatch is the same either way.
hydrogen_fuel        = get(config, "hydrogen_fuel", "hydrogen")

transmission_ratings in ("static", "dynamic") || error("transmission_ratings must be \"static\" or \"dynamic\"")
export_price isa Real && export_price >= 0 || error("export_price must be a non-negative number (\$/MWh)")
storage_discharge_cost isa Real && storage_discharge_cost >= 0 ||
    error("storage_discharge_cost must be a non-negative number (\$/MWh)")
storage_reservation isa Bool || error("storage_reservation must be true or false")
warm_start isa Bool || error("warm_start must be true or false")
branch_flow_limits in ("auto", "always") || error("branch_flow_limits must be \"auto\" or \"always\"")
monitored_branches in ("limited", "all") || error("monitored_branches must be \"limited\" or \"all\"")
hydro_energy_periods isa Bool || error("hydro_energy_periods must be true or false")
external_buses isa Bool || error("external_buses must be true or false")
!storage_reservation && storage_discharge_cost == 0 &&
    @warn "storage_discharge_cost 0 without storage_reservation: a unit can charge and discharge in the same hour " *
          "at no cost, so the storage results may show cycling that wastes energy"
tie_limits_mode in ("static", "hourly") || error("tie_limits must be \"static\" or \"hourly\"")
neighbor_tie_caps in ("static", "hourly") || error("neighbor_tie_caps must be \"static\" or \"hourly\"")
source_schedules in ("none", "fixed") || error("source_schedules must be \"none\" or \"fixed\"")
results_detail in ("zonal", "full") || error("results_detail must be \"zonal\" or \"full\"")
hydrogen_fuel in HYDROGEN_FUELS || error("hydrogen_fuel must be \"hydrogen\" or \"rng\"")
neighbors_mode in ("sources", "nodes") || error("neighbors must be \"sources\" or \"nodes\"")
neighbor_nodes = neighbors_mode == "nodes"
neighbor_nodes && haskey(config, "external_buses") && !external_buses &&
    error("neighbors \"nodes\" places ISO-NE, PJM and IESO on their external buses, so external_buses can't be false")
# With "sources", every Source sits on a New York bus, so nothing is injected at the ISO-NE, PJM and IESO buses: their
# branches would only carry loop flow from New York's own dispatch, held to the ratings of the border branches.
build_external = neighbor_nodes || external_buses
# Shedding at the external buses costs load_shed_penalty, as New York's does at its Shed_ units.
neighbor_nodes && !zonal_shedding &&
    error("neighbors \"nodes\" needs \"zonal_shedding\": true, so that the neighbors' load can go unserved at " *
          "their own buses, at load_shed_penalty")
neighbor_ev isa Bool || error("neighbor_ev must be true or false, not $(repr(neighbor_ev))")
neighbor_ev && !neighbor_nodes &&
    println("neighbor_ev: no neighbors' load with neighbors \"sources\", so their EV load is not read")
neighbor_renewables in ("units", "bus") ||
    error("neighbor_renewables must be \"units\" or \"bus\", not $(repr(neighbor_renewables))")
haskey(THERMAL_FORMULATIONS, thermal_formulation) ||
    error("thermal_formulation must be one of $(sort(collect(keys(THERMAL_FORMULATIONS))))")
output_floor in ACORN.OUTPUT_FLOORS ||
    error("output_floor must be one of $(join(repr.(ACORN.OUTPUT_FLOORS), ", ")), not $(repr(output_floor)); " *
          "a fraction of Pmax for New York's nuclear units goes in ny_output_floor")
ny_output_floor = ACORN.check_ny_output_floor(ny_output_floor)
thermal_derating = ACORN.check_thermal_derating(thermal_derating)
thermal_derating !== nothing && thermal_formulation != "full_load_dispatch" &&
    error("thermal_derating needs thermal_formulation \"full_load_dispatch\": PowerSimulations' other dispatch " *
          "formulations ignore an availability series")
ny_load_multiplier isa Real && !(ny_load_multiplier isa Bool) && isfinite(ny_load_multiplier) &&
    ny_load_multiplier >= 0 ||
    error("ny_load_multiplier must be a number of at least 0, not $(repr(ny_load_multiplier))")
ny_load_multiplier = Float64(ny_load_multiplier)
floor_ramp isa AbstractDict || error("floor_ramp must map unit types to {\"up\": u, \"down\": d}")
thermal_formulation != "full_load_dispatch" &&
    any(k -> haskey(config, k), ("output_floor", "ny_output_floor", "floor_ramp")) &&
    @warn "output_floor, ny_output_floor and floor_ramp apply only to thermal_formulation \"full_load_dispatch\"; " *
          "this run ignores them"
if !internal_slack && !zonal_shedding
    @warn "Hard internal interfaces without zonal_shedding: load behind a binding interface can only go unserved " *
          "through the reference-bus slack, whose injection would have to cross the same interface, so steps may be " *
          "infeasible."
end
println("Options: ratings=$(transmission_ratings), ties=$(tie_limits_mode), internal interface slack=$(internal_slack), " *
        "zonal shedding=$(zonal_shedding), thermal=$(thermal_formulation), neighbors=$(neighbors_mode), " *
        "thermal derating=$(thermal_derating === nothing ? "off" : "quantile $(thermal_derating)"), " *
        "solver=$(solver_name), results=$(results_detail)")
println("Flexible demand: " * join([s.fraction > 0 ?
    "$(c) fraction $(s.fraction), advance $(s.max_advance_hours) h, delay $(s.max_delay_hours) h" : "$(c) off"
    for (c, s) in sort(collect(flexible_demand))], "; "))

if solver_name == "gurobi"
    using Gurobi
elseif solver_name == "highs"
    using HiGHS
else
    error("solver must be \"gurobi\" or \"highs\"")
end

###############################################################################
# Load static data (same across all years)
###############################################################################
output_dir = ENV["OUTPUT_DIR"]
# The year's results go to <OUTPUT_DIR>/<year>/, in the layout and with the files of docs/outputs.md (schema version
# RESULTS_SCHEMA_VERSION). PowerSimulations works in a staging folder beside it, and the year's folder is replaced only
# once every output is written, so a failed rerun keeps the earlier results and leaves the staging folder to inspect.
# A folder that ACORN didn't write (no timing.json) stops the run here, before the system is built.
const RESULTS_SCHEMA_VERSION = 5
year_output_dir = joinpath(output_dir, string(sim_year))
staging_dir = joinpath(output_dir, ".$(sim_year).partial")
if isdir(year_output_dir) && !isempty(readdir(year_output_dir)) && !isfile(joinpath(year_output_dir, "timing.json"))
    error("$(year_output_dir) exists but is not an ACORN results folder (it has no timing.json); " *
          "move it before running $(sim_year)")
end
run_name = ENV["RUN_NAME"]
horizon    = config["horizon"]
interval   = config["interval"]

# The model's hours: the year's, with overlap_days of the neighboring years' series before and after them where the
# series folder has those years (src/year_overlap.jl)
year_series, overlap_info = plan_overlap(ENV["TIMESERIES_DIR"], sim_year, overlap_days)
(24 * overlap_days) % interval == 0 ||
    error("overlap_days ($(overlap_days)) must be a whole number of steps of interval ($(interval) h)")
# The year's last step starts in its last `interval` hours and needs `horizon` hours of series, some of them after
# 31 December
hours_after_needed = (cld(YEAR_HOURS, interval) - 1) * interval + horizon - YEAR_HOURS
overlap_days == 0 || 24 * overlap_days >= hours_after_needed ||
    error("overlap_days ($(overlap_days)) must give the year's last step its horizon: at least " *
          "$(cld(hours_after_needed, 24)) days with horizon $(horizon) h and interval $(interval) h")
set_model_hours!(year_series)
n_hours = length(model_hours())
overlap_days > 0 && println("Overlap: $(year_series.before) hours of $(sim_year - 1) before the year, " *
                            "$(year_series.after) hours of $(sim_year + 1) after it; the model's hours are " *
                            "$(first(model_hours())) to $(last(model_hours()))")


grid_dir = joinpath(ENV["RUN_DIR"], "config", "grid")
df_bus      = CSV.read(joinpath(grid_dir, "bus_config.csv"), DataFrame)
check_neighbor_zones(df_bus)
df_branch   = CSV.read(joinpath(grid_dir, "branch_config.csv"), DataFrame)
df_hvdc     = CSV.read(joinpath(grid_dir, "hvdc_config.csv"), DataFrame)
df_iflim    = CSV.read(joinpath(grid_dir, "interfaceflow_limits.csv"), DataFrame)
df_ifmap    = CSV.read(joinpath(grid_dir, "interfaceflow_mapping.csv"), DataFrame)

gen_dir = joinpath(ENV["RUN_DIR"], "config", "gen")
df_thermal  = CSV.read(joinpath(gen_dir, "thermal_config.csv"), DataFrame)
df_nuclear  = CSV.read(joinpath(gen_dir, "nuclear_config.csv"), DataFrame)
nrow(df_nuclear) == 0 || ("COST_1" in names(df_nuclear) && !any(ismissing, df_nuclear.COST_1)) ||
    error("$(joinpath(gen_dir, "nuclear_config.csv")) needs a COST_1 column with each unit's marginal cost in " *
          "\$/MWh (genx-tools' build writes it from the GenX case)")
df_hydro    = CSV.read(joinpath(gen_dir, "hydro_config.csv"),   DataFrame)
df_storage  = CSV.read(joinpath(gen_dir, "storage_config.csv"), DataFrame)
df_wind       = CSV.read(joinpath(gen_dir, "wind_config.csv"),      DataFrame)
df_solar_upv  = CSV.read(joinpath(gen_dir, "solar_upv_config.csv"), DataFrame)
df_solar_dpv = CSV.read(joinpath(gen_dir, "solar_dpv_config.csv"), DataFrame)

df_hydrogen  = CSV.read(joinpath(gen_dir, "hydrogen_config.csv"), DataFrame)
df_pump  = CSV.read(joinpath(gen_dir, "pumped_config.csv"), DataFrame)


# Fuel prices (fixed year, expanded to hourly)
fuel_cost_raw = CSV.read(fuel_price_file, DataFrame)
hourly_fuelcost = repeat(fuel_cost_raw, inner=168)
fuel_ts_start = DateTime("2019-01-01T00:00:00")
fuel_ts_range = fuel_ts_start:Hour(1):(fuel_ts_start + Hour(8759))
hourly_fuelcost = hourly_fuelcost[1:length(fuel_ts_range), :]
hourly_fuelcost.TimeStamp = collect(fuel_ts_range)
# With an overlap, the fuel prices continue on both sides: December's before 1 January, January's after 31 December
if year_series.before > 0 || year_series.after > 0
    hourly_fuelcost = wrap_rows(hourly_fuelcost, year_series.before, year_series.after)
    hourly_fuelcost.TimeStamp = collect(model_hours())
end

pm_mapping = Dict(
    "Combustion Turbine" => PrimeMovers.CT,
    "Combined Cycle"     => PrimeMovers.CC,
    "Internal Combustion"=> PrimeMovers.IC,
    "Steam Turbine"      => PrimeMovers.ST,
    "Jet Engine"         => PrimeMovers.GT,
)
fuel_mapping = Dict(
    "Kerosene"    => ThermalFuels.DISTILLATE_FUEL_OIL,
    "Natural Gas" => ThermalFuels.NATURAL_GAS,
    "Fuel Oil 2"  => ThermalFuels.DISTILLATE_FUEL_OIL,
    "Coal"        => ThermalFuels.COAL,
    "Fuel Oil 6"  => ThermalFuels.RESIDUAL_FUEL_OIL,
    "NG"          => ThermalFuels.NATURAL_GAS,
)

###############################################################################
# Build static grid (buses, branches, generators — no time series)
###############################################################################
println("Building static grid...")
sys = PSY.System(base_power)
set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)

# Without external buses, drop the ISO-NE, PJM and IESO buses and every branch to them; the Sources carry the
# interchange on New York's buses, and the transfers within New York use only its own branches.
external_bus_ids = Set(Int.(df_bus.busIdx[in.(string.(df_bus.zone), Ref(NEIGHBOR_REGIONS))]))
dropped_branches = String[]
if !build_external
    ref_bus = df_bus.busIdx[df_bus.busType .== 3]
    any(in(external_bus_ids), ref_bus) &&
        error("The reference bus ($(only(ref_bus))) is an external bus; set external_buses to true or move it")
    is_dropped = in.(df_branch.from, Ref(external_bus_ids)) .| in.(df_branch.to, Ref(external_bus_ids))
    dropped_branches = string.(df_branch.from[is_dropped]) .* "-" .* string.(df_branch.to[is_dropped])
    is_border = is_dropped .& .!(in.(df_branch.from, Ref(external_bus_ids)) .& in.(df_branch.to, Ref(external_bus_ids)))
    border = string.(df_branch.from[is_border]) .* "-" .* string.(df_branch.to[is_border])
    df_bus = filter(r -> !(r.busIdx in external_bus_ids), df_bus)
    df_branch = df_branch[.!is_dropped, :]
    println("  External buses not built: dropped $(length(external_bus_ids)) buses and $(length(dropped_branches)) " *
            "branches, among them the border branches $(join(border, ", "))")
end

# Zones
zone_list = unique(df_bus[!, "zone"])
for zone in zone_list
    PSY.add_component!(sys, PSY.Area(zone, 0.0, 0.0))
end

# Buses
for (_, bus) in enumerate(eachrow(df_bus))
    number = bus.busIdx
    name = bus.name * "_" * string(bus.Vn)
    area = get_component(PSY.Area, sys, bus.zone)
    _build_bus(sys, number, name, bus.busType, bus.a0, bus.v0,
               (min=bus.vmin, max=bus.vmax), bus.Vn, area)
end

# Transmission lines and transformers
br_name_list = String[]
for br in eachrow(df_branch)
    name = string(br.from) * "-" * string(br.to)
    push!(br_name_list, name in br_name_list ? name * "~2" : name)
end
br_rating = [br.rating_A != 0.0 ? br.rating_A : 99999.0 for br in eachrow(df_branch)]
# With transmission_ratings "static", branch_flow_limits "auto" and price_duals false, one-branch interfaces,
# BR_<branch>, limit the rated branches' flows to their ratings in the network data (branch_rating_interfaces in
# network_options.jl; built with the other interfaces below, without slack), and the branches are built unrated. No
# branch then needs flow limits (branch_formulation, below), and the rated branches' limits cost two rows per
# interface and hour. Dynamic ratings scale the branches' own ratings, and price_duals reads the branch limits' duals,
# so both keep them.
rating_interfaces = transmission_ratings == "static" && branch_flow_limits == "auto" && !price_duals ?
                    branch_rating_interfaces(df_branch, br_name_list) : []
for (_, branches, _) in rating_interfaces, b in keys(branches)
    BRANCH_RATINGS[b] = br_rating[findfirst(==(b), br_name_list)]
end
for (i, br) in enumerate(eachrow(df_branch))
    from_bus = first(get_components(x -> PSY.get_number(x) == br.from, Bus, sys))
    to_bus   = first(get_components(x -> PSY.get_number(x) == br.to,   Bus, sys))
    name = br_name_list[i]
    rating = haskey(BRANCH_RATINGS, name) ? 99999.0 : br_rating[i]
    if PSY.get_base_voltage(from_bus) == PSY.get_base_voltage(to_bus)
        _build_lines(sys; frombus=from_bus, tobus=to_bus, name=name, r=br.r, x=br.x, b=br.b, rating=rating)
    else
        _build_transformers(sys; frombus=from_bus, tobus=to_bus, name=name, r=br.r, x=br.x, b=br.b, rating=rating)
    end
end

# HVDC links between the external buses and New York's, built only with neighbors "nodes" (with "sources", the HVDC
# Sources stand in for them). Limits Pmin to Pmax of hvdc_config.csv, positive from from_bus to to_bus.
if neighbor_nodes
    for hvdc in eachrow(df_hvdc)
        hvdc.status == 0 && continue
        from_bus = first(get_components(x -> PSY.get_number(x) == hvdc.from_bus, Bus, sys))
        to_bus   = first(get_components(x -> PSY.get_number(x) == hvdc.to_bus,   Bus, sys))
        _build_hvdc(sys; frombus=from_bus, tobus=to_bus, name=string(hvdc.name), pmin=Float64(hvdc.Pmin),
                    pmax=Float64(hvdc.Pmax))
        println("  Added link $(hvdc.name): bus $(hvdc.from_bus) to $(hvdc.to_bus), $(hvdc.Pmin) to $(hvdc.Pmax) MW")
    end
end

# Interface flow limits: New York's interfaces, and the interface between PJM_East and PJM_Rest, whose branches all
# join two external buses. That one is built only with the external buses, and its limits stay static.
built_interfaces = String[]
neighbor_interfaces = String[]
for idx = 1:nrow(df_iflim)
    name = "IF_" * string(idx)
    rating_lb  = df_iflim[df_iflim.index.==Int(idx), :rating_lb][1]
    rating_ub  = df_iflim[df_iflim.index.==Int(idx), :rating_ub][1]
    setoflines = df_ifmap[df_ifmap.index.==Int(idx), :mapping]
    signofline = float(df_ifmap[df_ifmap.index.==Int(idx), :sign])
    ifdict = Dict(zip(string.(setoflines), signofline))
    buses = [parse.(Int, match(r"^(\d+)-(\d+)", String(l)).captures) for l in setoflines]
    if all(b -> all(in(external_bus_ids), b), buses)
        if !build_external
            println("  $(name) is between external buses ($(join(setoflines, ", "))): not built")
            continue
        end
        push!(neighbor_interfaces, name)
    end
    _build_interface_flow(sys; name, rating_lb, rating_ub, ifdict)
    push!(built_interfaces, name)
end
for (name, ifdict, rating) in rating_interfaces
    _build_interface_flow(sys; name, rating_lb=-rating, rating_ub=rating, ifdict)
end
isempty(rating_interfaces) ||
    println("  Branch flows limited by $(length(rating_interfaces)) BR_ interfaces: " *
            join(["$(name) ($(rating) MW)" for (name, _, rating) in rating_interfaces], ", "))

# --- External interconnects (sources + corridor interface caps) ---
df_ext = CSV.read(joinpath(grid_dir, "external_interconnects.csv"), DataFrame)
# With neighbors "nodes", only Hydro-Québec's rows are Sources; ISO-NE, PJM and IESO are built at their external buses
# below. The corridors are built from every row, as with "sources".
df_src = neighbor_nodes ? filter(r -> string(r.interface) == "HQ", df_ext) : df_ext

# Per-row Source components (injection caps at each bus).
# The caps in MW are enforced by the offer curves' breakpoints. active_power_limits is given the same MW numbers on a
# 100 MVA device base, so it reads as 100 x the cap and doesn't bind; source_static keeps the caps in MW.
source_static = DataFrame(source="Source_" .* string.(df_src.name) .* "_" .* string.(df_src.bus_id),
                          import_mw=Float64.(df_src.if_max_mw), export_mw=-Float64.(df_src.if_min_mw))
# Imports cost interconnect_prices[ic.interface] $/MWh (a negative price is set to 0); exports earn export_price
# $/MWh, which PSI subtracts from the objective.
for ic in eachrow(df_src)
    bus = first(get_components(x -> PSY.get_number(x) == ic.bus_id, Bus, sys))
    price = max(Float64(config["interconnect_prices"][ic.interface]), 0.0)

    import_mw =  ic.if_max_mw
    export_mw = -ic.if_min_mw

    import_curve = PSY.CostCurve(
        value_curve=PSY.PiecewiseIncrementalCurve(0.0, [0.0, import_mw], [price])
    )
    export_curve = PSY.CostCurve(
        value_curve=PSY.PiecewiseIncrementalCurve(0.0, [0.0, export_mw], [Float64(export_price)])
    )

    op_cost = PSY.ImportExportCost(;
        import_offer_curves=import_curve,
        export_offer_curves=export_curve,
    )


    source = PSY.Source(;
        name="Source_$(ic.name)_$(ic.bus_id)",
        available=true, bus=bus,
        active_power=0.0, reactive_power=0.0,
        active_power_limits=(min=-export_mw, max=import_mw),
        reactive_power_limits=nothing,
        R_th=0.0, X_th=0.0001, base_power=100.0,
        operation_cost=op_cost,
    )
    PSY.add_component!(sys, source)
    println("  Added Source_$(ic.name)_$(ic.bus_id): import=$(import_mw) MW, export=$(export_mw) MW")
end
let import_price = Dict(a => max(Float64(config["interconnect_prices"][a]), 0.0) for a in unique(string.(df_src.interface))),
    h2_mc = Float64.(df_hydrogen.hydrogen_heat_rate .* df_hydrogen.hydrogen_fuel_price)
    h2 = isempty(h2_mc) ? "no hydrogen units" :
         "hydrogen marginal cost $(round(minimum(h2_mc); digits=1)) to $(round(maximum(h2_mc); digits=1)) \$/MWh"
    println("  Import prices (\$/MWh): ", join(["$(a) $(p)" for (a, p) in sort(collect(import_price))], ", "),
            "; exports earn $(export_price) \$/MWh; $(h2)")
    # An export that earns more than an import costs lets the model import power and export it again for a profit,
    # to the same neighbor or another, up to the Source caps and transmission limits.
    export_price > minimum(values(import_price)) &&
        @warn "export_price ($(export_price) \$/MWh) is above the cheapest import price " *
              "($(minimum(values(import_price))) \$/MWh), so the model can import and re-export power for profit."
end

# Aggregate corridor TransmissionInterface per unique `interface` (sum of per-row limits,
# union of border_branches). Skip interfaces without border_branches (HQ). A corridor counts each branch's flow into
# New York, so that if_max_mw limits imports and if_min_mw exports, as for the Sources.
iface_branches = Dict{String, Set{String}}()
iface_ub = Dict{String, Float64}()
iface_lb = Dict{String, Float64}()
for ic in eachrow(df_ext)
    ismissing(ic.border_branches) && continue
    isempty(strip(String(ic.border_branches))) && continue
    branches = strip.(split(String(ic.border_branches), ","))
    iface_branches[ic.interface] = union(get(iface_branches, ic.interface, Set{String}()), Set(branches))
    iface_ub[ic.interface] = get(iface_ub, ic.interface, 0.0) + ic.if_max_mw
    iface_lb[ic.interface] = get(iface_lb, ic.interface, 0.0) + ic.if_min_mw
end
# Without external buses there are no border branches, and with them in a "sources" run a corridor's flow is the net
# flow into a region with no injections, which is zero.
build_external || empty!(iface_branches)
for (iface, branches) in iface_branches
    _build_interface_flow(sys;
        name="IF_$(iface)_corridor",
        rating_lb=iface_lb[iface],
        rating_ub=iface_ub[iface],
        ifdict=into_new_york(sys, branches, SOURCE_REGIONS[String(iface)].regions),
    )
    println("  Added IF_$(iface)_corridor: [$(iface_lb[iface]), $(iface_ub[iface])] MW into New York over " *
            "$(length(branches)) branches")
end


# Set violation penalty on all interfaces so slacks are not free.
# PSI adds violation_penalty x slack to the objective with the slack in per-unit of the system base, while it scales
# generator costs given in $/MWh by base_power. A penalty P therefore costs P / base_power $/MWh of slack: the default
# (interface_penalty unset, so load_shed_penalty) makes an interface overload cost load_shed_penalty / base_power
# $/MWh. The "interface_penalty" option is in $/MWh and is converted here.
violation_penalty = interface_penalty === nothing ? load_shed_penalty : interface_penalty * base_power
for iface in PSY.get_components(PSY.TransmissionInterface, sys)
    PSY.set_violation_penalty!(iface, violation_penalty)
end
println("Set violation_penalty=$(violation_penalty) (an interface slack costs $(violation_penalty / base_power) \$/MWh) " *
        "on $(length(collect(PSY.get_components(PSY.TransmissionInterface, sys)))) interfaces")

# Thermal generators (no time series yet)
println("Building thermal generators...")
for gen in eachrow(df_thermal)
    bus = first(get_components(x -> PSY.get_number(x) == gen.bus_id, Bus, sys))
    heat_rate, fuel_cost_ts = _add_fuel_cost(
        gen.HeatRateLM_1, gen.HeatRateLM_0, gen.zone, gen.FuelType, gen.Pmin, hourly_fuelcost)
    pm   = get(pm_mapping, gen.UnitType, PrimeMovers.ST)
    fuel = fuel_mapping[gen.FuelType]
    ramp_rate = gen.maxRamp10 / 10.0

    _add_thermal(sys, bus,
        name=gen.Name, fuel=fuel, heat_rate=heat_rate,
        fuel_cost_ts=fuel_cost_ts, pmin=gen.Pmin, pmax=gen.Pmax,
        ramp_rate=ramp_rate, pm=pm)
end
println("  Added $(nrow(df_thermal)) thermal generators")
if thermal_formulation == "basic_dispatch" && nrow(df_thermal) > 0 && sum(df_thermal.Pmin) > 0
    @warn "ThermalBasicDispatch holds every unit at or above Pmin in every hour: the units of thermal_config.csv " *
          "must run at $(round(sum(df_thermal.Pmin); digits=0)) MW in total. Set \"thermal_formulation\" to " *
          "\"dispatch_no_min\" or \"basic_uc\" to let them turn off."
end


# --- Large hydro: build + attach TS ---
println("Building large hydro generators...")
hydro_ts = read_series(year_series, "hydro")
df_hydro_large = filter(row -> !row.is_small, df_hydro)

# With hydro_energy_periods, a unit with a column in hydro_periods_<YEAR>.csv has an energy per period (its series
# times Pmax, summed over the period) and runs up to Pmax in any hour; Pmax is raised, if needed, to the unit's largest
# period mean, so that every period's energy can be produced. It is a HydroTurbine fed by a HydroReservoir
# (src/hydro_periods.jl) whose inflow is set after the load is built.
hydro_periods = hydro_energy_periods ? read_hydro_periods(year_series, string.(df_hydro_large.Name)) :
    Dict{String, Vector{Int}}()
hydro_cap = Dict{String, Float64}()
hydro_energy = Dict{String, Dict{Int, Tuple{Vector{Int}, Float64}}}()
for hy in eachrow(df_hydro_large)
    name = string(hy.Name)
    hydro_cap[name] = Float64(hy.Pmax)
    haskey(hydro_periods, name) || continue
    hydro_energy[name] = period_energy(Float64.(hydro_ts[!, Symbol(name)]), hydro_cap[name], hydro_periods[name])
    # The year's own periods set Pmax, so that an overlap leaves the year's units as they are; in an overlap period
    # whose mean is higher, the unit can produce at most Pmax in every hour
    peak = maximum(en / length(h) for (p, (h, en)) in hydro_energy[name] if is_year_period(p))
    if peak > hydro_cap[name]
        println("  $(name): Pmax raised from $(hydro_cap[name]) MW to its largest period mean, " *
                "$(round(peak; digits=1)) MW")
        hydro_cap[name] = peak
    end
    for (p, (h, en)) in hydro_energy[name]
        if !is_year_period(p) && en > hydro_cap[name] * length(h)
            println("  $(name): overlap period $(p) cut from $(round(en; digits=0)) MWh to Pmax in its " *
                    "$(length(h)) hours")
            hydro_energy[name][p] = (h, hydro_cap[name] * length(h))
        end
    end
end

for hy in eachrow(df_hydro_large)
    bus = first(get_components(x -> PSY.get_number(x) == hy.bus_id, Bus, sys))
    name = string(hy.Name)
    op_cost = HydroGenerationCost(;
        variable=FuelCurve(; value_curve=LinearCurve(3.0), fuel_cost=1.0), fixed=0.0)
    if haskey(hydro_energy, name)
        # The reservoir holds at most a period's energy, the most it can gain before a period's end empties it
        _add_hydro_reservoir(sys, bus; name=name, pmax=hydro_cap[name], cost=op_cost,
                             storage_max=maximum(en for (_, en) in values(hydro_energy[name])))
    else
        _add_hydro(sys, bus;
            name=name, pmin=0.0, pmax=hydro_cap[name], ramp_rate=hydro_cap[name],
            cost=op_cost, pm=PrimeMovers.HY, ts=Float64.(hydro_ts[!, Symbol(name)]))
    end
end
println("  Added $(nrow(df_hydro_large)) large hydro generators")

# Nuclear
println("Building nuclear generators...")
for th in eachrow(df_nuclear)
    bus = first(get_components(x -> PSY.get_number(x) == th.bus_id, Bus, sys))
    op_cost = ThermalGenerationCost(;
        variable=FuelCurve(; value_curve=LinearCurve(Float64(th.COST_1)), fuel_cost=1.0),
        fixed=0.0, start_up=0.0, shut_down=0.0)
    _add_nuclear(sys, bus, name=th.Name, fuel=ThermalFuels.NUCLEAR, cost=op_cost,
                 pmin=th.Pmin, 
                 pmax=th.Pmax, ramp_rate=th.maxRamp10/10.0, pm=PrimeMovers.ST)
end
println("  Added $(nrow(df_nuclear)) nuclear generators")


# Hydrogen generators — Zone J (bus 81: 5249.58368961999 MW) and Zone K (bus 80: 2579.9 MW)
# From GenX capacity.csv: NY_Z_J/K_hydrogen_hframe_cc_retrofitngcc_moderate_0
# Heat rate: 6.38 MMBtu/MWh (CC), fuel price: $29.26/MMBtu (constant, from GenX Fuels_data.csv)
# Variable cost ≈ $187/MWh — dispatches only when nothing else can serve load
println("Building hydrogen generators...")
#hydrogen_gens = [
#    (bus_id=81, name="Hydrogen_ZoneJ", pmax=5249.58368961999,  pmin=5249.58368961999  * 0.2),
#    (bus_id=80, name="Hydrogen_ZoneK", pmax=2579.9,  pmin=2579.9  * 0.2),
#]
# Parameters from NY_Z_J/K_hydrogen_hframe_cc_retrofitngcc_moderate_0 in GenX Thermal.csv
#hydrogen_heat_rate  = 6.08  # MMBtu/MWh
#hydrogen_fuel_price = 29.26 # $/MMBtu (fixed, from GenX Fuels_data.csv)

for hg in eachrow(df_hydrogen)
    bus = first(get_components(x -> PSY.get_number(x) == hg.bus_id, Bus, sys))
    # Ramp: 0.64%/min × 60 min/h = 38.4% of Pmax per hour
    ramp_rate = hg.pmax * 0.1
    hydrogen_fuel_cost_ts = fill(hg.hydrogen_fuel_price, n_hours)
    _add_thermal(sys, bus,
        name=hg.name,
        fuel=ThermalFuels.OTHER,
        heat_rate=LinearCurve(hg.hydrogen_heat_rate),
        fuel_cost_ts=hydrogen_fuel_cost_ts,
        pmin=hg.pmin,
        pmax=hg.pmax,
        ramp_rate=ramp_rate,
        pm=PrimeMovers.CC,
    )
    #println("  Added $(hg.name): $(hg.pmax) MW, pmin=$(round(hg.pmin; digits=1)) MW, ramp=$(round(ramp_rate; digits=1)) MW/h @ \$$(round(hg.hydrogen_heat_rate * hydrogen_fuel_price; digits=1))/MWh")
end

# Fuel-burning units for the CO2 outputs (heat rates in MMBtu/MWh and MMBtu/h; hydrogen and rng have a zero fossil CO2
# factor)
thermal_units = vcat(
    DataFrame(unit=string.(df_thermal.Name), zone=string.(df_thermal.zone),
              fuel=replace(string.(df_thermal.FuelType), "hydrogen" => hydrogen_fuel),     # as unit_catalog
              heat_rate=Float64.(df_thermal.HeatRateLM_1), no_load=Float64.(df_thermal.HeatRateLM_0)),
    DataFrame(unit=string.(df_hydrogen.name), zone=string.(df_hydrogen.zone),
              fuel=fill(hydrogen_fuel, nrow(df_hydrogen)),
              heat_rate=Float64.(df_hydrogen.hydrogen_heat_rate), no_load=zeros(nrow(df_hydrogen))),
)

# Storage (capacity is static; no time series). Discharging costs storage_discharge_cost $/MWh, standing for wear, so
# storage cycles only when the price difference between hours covers it, and charging and discharging at once (which
# wastes energy) always costs something; without it, storage_reservation's binaries would be needed to rule that out.
storage_cost = StorageCost(charge_variable_cost=CostCurve(LinearCurve(0.0)),
                           discharge_variable_cost=CostCurve(LinearCurve(Float64(storage_discharge_cost))))
println("Building storage...")
for sto in eachrow(df_storage)
    bus = first(get_components(x -> PSY.get_number(x) == sto.bus_id, Bus, sys))
    _add_storage(sys, bus, sto.Name, sto.EndCap, sto.EndEnergyCap, 0.92, storage_cost)
end
println("  Added $(nrow(df_storage)) li-ion storage devices")

# Pumped hydro storage — Zone A (bus 54: 240 MW / 3720 MWh) and Zone F (bus 40: 1166.7 MW / 18083.8 MWh)
# Efficiency 0.866 each way (round-trip ~75%) matching GenX Storage.csv
println("Building pumped hydro storage...")
#pumped_hydro = [
#    (bus_id=54, name="PumpedHydro_ZoneA", power_mw=240.0,  energy_mwh=3720.0),
#    (bus_id=40, name="PumpedHydro_ZoneF", power_mw=1166.7, energy_mwh=18083.8),
#]
for ph in eachrow(df_pump)
    bus = first(get_components(x -> PSY.get_number(x) == ph.bus_id, Bus, sys))
    _add_storage(sys, bus, ph.name, ph.power_mw, ph.energy_mwh, 0.866, storage_cost)
    println("  Added $(ph.name): $(ph.power_mw) MW / $(ph.energy_mwh) MWh")
end



println("Static grid complete.")
println("  Buses:          $(length(collect(get_components(Bus, sys))))")
println("  Lines:          $(length(collect(get_components(Line, sys))))")
println("  Transformers:   $(length(collect(get_components(Transformer2W, sys))))")
println("  ThermalStandard:$(length(collect(get_components(ThermalStandard, sys))))")
println("  Storage:        $(length(collect(get_components(EnergyReservoirStorage, sys))))")

###############################################################################
# Attach time series for sim_year and serialize
###############################################################################

# --- Wind ---
# Wind and solar cost 0 $/MWh, as in NYgrid. PowerSimulations counts a RenewableDispatch unit's variable cost as a
# value of its output (objective_function_multiplier -1), so a positive cost would make wasting energy pay: storage
# that charged and discharged at once would let the units produce, and earn, more.
renewable_cost = RenewableGenerationCost(; variable=CostCurve(; value_curve=LinearCurve(0.0)))
wind_ts = read_series(year_series, "wind")
for gen in eachrow(df_wind)
    bus = first(get_components(x -> PSY.get_number(x) == gen.bus_id, Bus, sys))
    re_ts = Float64.(wind_ts[!, Symbol(gen.Name)])
    _add_wind(sys, bus, gen.Name, gen.Pmax, renewable_cost, re_ts)
end
println("  Added $(nrow(df_wind)) wind generators")


# --- Solar UPV ---
upv_ts = read_series(year_series, "solar")
for gen in eachrow(df_solar_upv)
    bus = first(get_components(x -> PSY.get_number(x) == gen.bus_id, Bus, sys))
    re_ts = Float64.(upv_ts[!, Symbol(gen.Name)])
    _add_upv(sys, bus, gen.Name, gen.Pmax, renewable_cost, re_ts)
end
println("  Added $(nrow(df_solar_upv)) solar UPV generators")

# Units whose output the model can curtail, for export_curtailment
renewable_units = vcat(
    DataFrame(unit=string.(df_wind.Name), type="wind", zone=string.(df_wind.zone), bus=Int.(df_wind.bus_id),
              pmax_mw=Float64.(df_wind.Pmax)),
    DataFrame(unit=string.(df_solar_upv.Name), type="solar_upv", zone=string.(df_solar_upv.zone),
              bus=Int.(df_solar_upv.bus_id), pmax_mw=Float64.(df_solar_upv.Pmax)),
    DataFrame(unit=string.(df_hydro_large.Name), type="hydro", zone=string.(df_hydro_large.zone),
              bus=Int.(df_hydro_large.bus_id), pmax_mw=[hydro_cap[string(n)] for n in df_hydro_large.Name]),
)

# --- Load (per-component bus buildup + zone-level DPV/small-hydro subtraction) ---
println("Building composite load...")
scaling = config["load_scaling"]
components = [("base", "baseline"), ("res", "resstock"),
              ("com", "comstock"), ("ev", "ev")]

# 1. Build bus_load using each component's own participation_factor. flex_component_load keeps each flexible
# component's part of each bus's load; add_flexible_demand! multiplies it by the component's fraction to get each
# device's flexible profile.
bus_load = Dict{Int, Vector{Float64}}()
bus_zone = Dict{Int, String}()
flex_component_load = Dict{Tuple{String, Int}, Vector{Float64}}()
for (key, name) in components
    cfg = CSV.read(joinpath(ENV["RUN_DIR"], "config", "load", "load_$(name)_config.csv"), DataFrame)
    ts  = read_series(year_series, "load_$(name)")
    "load_MW" in names(cfg) && DataFrames.rename!(cfg, :load_MW => :bus_load_MW)
    s = scaling[key] * ny_load_multiplier
    for r in eachrow(cfg)
        b = Int(r.bus_id)
        bus_zone[b] = r.zone
        contrib = s * r.participation_factor .* Float64.(ts[!, Symbol(r.zone)])
        bus_load[b] = get(bus_load, b, zeros(n_hours)) .+ contrib
        if key in FLEX_COMPONENTS
            flex_component_load[(key, b)] = get(flex_component_load, (key, b), zeros(n_hours)) .+ contrib
        end
    end
end

# 2. Gross zone totals (for proportional offset distribution)
zone_totals = Dict{String, Vector{Float64}}()
for (b, ts) in bus_load
    z = bus_zone[b]
    zone_totals[z] = get(zone_totals, z, zeros(n_hours)) .+ ts
end

# 3. Zone-level DPV + small hydro offsets (normalized ts × Pmax, summed by zone); the distributed solar and small hydro
# are also kept apart, for zonal.nc
dpv_ts = read_series(year_series, "solar")
offset_z = Dict{String, Vector{Float64}}()
dpv_z = Dict{String, Vector{Float64}}()
small_hydro_z = Dict{String, Vector{Float64}}()
for d in eachrow(df_solar_dpv)
    output = d.Pmax .* Float64.(dpv_ts[!, Symbol(d.Name)])
    offset_z[d.zone] = get(offset_z, d.zone, zeros(n_hours)) .+ output
    dpv_z[d.zone] = get(dpv_z, d.zone, zeros(n_hours)) .+ output
end
for hy in eachrow(filter(row -> row.is_small, df_hydro))
    output = hy.Pmax .* Float64.(hydro_ts[!, Symbol(hy.Name)])
    offset_z[hy.zone] = get(offset_z, hy.zone, zeros(n_hours)) .+ output
    small_hydro_z[hy.zone] = get(small_hydro_z, hy.zone, zeros(n_hours)) .+ output
end

# 4. Subtract offsets from each bus, weighted by its share of gross zone load
for (b, ts) in bus_load
    z = bus_zone[b]
    haskey(offset_z, z) || continue
    share = ts ./ max.(zone_totals[z], 1e-9)
    ts .-= share .* offset_z[z]
end

# Step 4 subtracts from each bus a share of its zone's distributed solar and small hydro equal to the bus's share of
# the zone's gross load, so in hours when that output exceeds the zone's gross load, every bus in the zone goes
# negative. Step 5 clamps them at 0, dropping the excess; export_curtailment reports it as behind_meter curtailment.
behind_meter = Dict(string(z) => (available=v, dropped=zeros(length(v))) for (z, v) in offset_z)
for (b, ts) in bus_load
    z = string(bus_zone[b])
    haskey(behind_meter, z) && (behind_meter[z].dropped .+= max.(.-ts, 0.0))
end

# 5. Add to system (clamp ≥ 0)
for (b, ts) in bus_load
    bus = first(get_components(x -> PSY.get_number(x) == b, Bus, sys))
    _build_load(sys, bus, "load_$(b)", max.(ts, 0.0))
end
println("  Added $(length(bus_load)) loads")

# 6. Flexible demand (src/flexible_demand.jl): a ShiftablePowerLoad per load bus and flexible component
flex_devices = add_flexible_demand!(sys, flexible_demand, flex_component_load, bus_load, bus_zone, base_power)
if nrow(flex_devices) > 0
    println("  Added $(nrow(flex_devices)) flexible demand devices, with flexible capacity " *
            join(["$(c) $(round(sum(flex_devices.capacity_mw[flex_devices.component .== c]); digits=1)) MW"
                  for c in FLEX_COMPONENTS], ", "))
end

# --- Energy periods for large hydro (hydro_energy_periods; src/hydro_periods.jl) ---
# Each period's energy is split across its hours by peak shaving against New York's net load (load less available wind
# and utility-scale solar), one unit after another, the largest first. Each step's share of a period flows into the
# unit's reservoir in the step's first hour of the period ("inflow", as a fraction of the reservoir's maximum level),
# and the reservoir empties at each period's end ("level_limit", 0 in the period's last hour).
hydro_available = Dict{String, Vector{Float64}}()
hydro_period_table = DataFrame(unit=String[], period=Int[], hours=Int[], energy_mwh=Float64[], pmax_mw=Float64[])
if hydro_energy_periods
    net = sum(max.(ts, 0.0) for ts in values(bus_load))
    for gen in eachrow(df_wind)
        net .-= gen.Pmax .* Float64.(wind_ts[!, Symbol(gen.Name)])
    end
    for gen in eachrow(df_solar_upv)
        net .-= gen.Pmax .* Float64.(upv_ts[!, Symbol(gen.Name)])
    end
    for name in sort(collect(keys(hydro_energy)); by=n -> -hydro_cap[n])
        share = zeros(n_hours)
        for (p, (h, en)) in sort(collect(hydro_energy[name]))
            share[h] .= peak_shave(net[h], en, hydro_cap[name])
            push!(hydro_period_table, (name, p, length(h), en, hydro_cap[name]))
        end
        net .-= share
        hydro_available[name] = share
        reservoir = get_component(PSY.HydroReservoir, sys, name)
        emax = PSY.get_storage_level_limits(reservoir).max
        PSY.add_time_series!(sys, reservoir, PSY.SingleTimeSeries("inflow",
            TimeArray(model_hours(), period_inflow(share, hydro_periods[name], interval) ./ emax)))
        PSY.add_time_series!(sys, reservoir, PSY.SingleTimeSeries("level_limit",
            TimeArray(model_hours(), level_limit(hydro_periods[name]))))
    end
    println("  Large hydro on energy periods: $(join(sort(collect(keys(hydro_energy))), ", ")) " *
            "($(nrow(hydro_period_table)) periods)")
end

# --- Neighbors as load and generators at their external buses ---
neighbors = nothing
if neighbor_nodes
    println("Building the neighbors' load and generators...")
    neighbors = build_neighbors!(sys, joinpath(ENV["RUN_DIR"], "config", "neighbors"), year_series, hourly_fuelcost,
                                 df_bus; fuel_mapping=fuel_mapping, pm_mapping=pm_mapping,
                                 renewable_cost=renewable_cost, storage_cost=storage_cost, ev=neighbor_ev,
                                 renewables=neighbor_renewables)
end
neighbor_regions = neighbors === nothing ? String[] : neighbors.regions

# Every unit the model dispatches, with its generation or storage type and fuel, for zonal.nc and unit_summary.csv; it
# stops here, before the simulation, if a fuel has no CO2 factor
unit_types = unit_catalog(; thermal=df_thermal, nuclear=df_nuclear, hydrogen=df_hydrogen, hydro_large=df_hydro_large,
    hydro_cap=hydro_cap, wind=df_wind, solar_upv=df_solar_upv, storage=df_storage, pumped=df_pump,
    neighbor_units=neighbors === nothing ? nothing : neighbors.units,
    neighbor_thermal=neighbors === nothing ? nothing :
                     CSV.read(joinpath(ENV["RUN_DIR"], "config", "neighbors", "thermal_config.csv"), DataFrame),
    neighbor_renewable=neighbors === nothing ? nothing : neighbors.renewable, hydrogen_fuel)
let bus_zone = Dict(Int(r.busIdx) => string(r.zone) for r in eachrow(df_bus))
    moved = [u for (u, b, z) in zip(unit_types.unit, unit_types.bus, unit_types.zone) if get(bus_zone, b, z) != z]
    isempty(moved) || @warn "zonal.nc and unit_summary.csv place these units in their bus's zone, which differs from " *
                            "the zone in their table: $(join(moved, ", "))"
end
# full_load_dispatch prices each MWh at the unit's heat rate at full output, so the outputs count fuel and CO2 at that
# rate; it holds the units with a floor at or above it: New York's nuclear units at ny_output_floor if it is set, and
# every other unit at its value in output_floor's column of its table
floored = nothing
if thermal_formulation == "full_load_dispatch"
    let pmax = Dict(zip(unit_types.unit, unit_types.capacity_mw))
        ACORN.price_at_full_load!(thermal_units, [pmax[u] for u in thermal_units.unit])
    end
    ACORN.price_at_full_load!(unit_types, unit_types.capacity_mw)
    neighbor_thermal = neighbors === nothing ? nothing :
                       CSV.read(joinpath(ENV["RUN_DIR"], "config", "neighbors", "thermal_config.csv"), DataFrame)
    floored = ACORN.set_floors!(sys, ACORN.read_floors(output_floor, df_nuclear, neighbor_thermal;
                                                       ny_floor=ny_output_floor), unit_types; ramp=floor_ramp)
    println("Output floors (" * (ny_output_floor === nothing ? "output_floor $(repr(output_floor))" :
                                 "New York: ny_output_floor $(ny_output_floor); neighbors: output_floor " *
                                 repr(output_floor)) *
            "): $(nrow(floored)) units, $(round(sum(floored.floor_mw); digits=0)) MW of " *
            "$(round(sum(floored.pmax_mw); digits=0)) MW")
    for region in vcat("NY", sort(setdiff(union(neighbor_regions, floored.region), ["NY"])))
        g = floored[floored.region .== region, :]
        println("  $(region): " * (nrow(g) == 0 ? "no floor" :
                                  "floor $(join(sort(unique(g.floor)), ", ")) of Pmax, $(nrow(g)) units, " *
                                  "$(round(sum(g.floor_mw); digits=0)) of $(round(sum(g.pmax_mw); digits=0)) MW"))
    end
    for r in eachrow(floored)
        println("  $(r.unit) ($(r.region), $(r.type)): floor $(round(r.floor_mw; digits=1)) of " *
                "$(round(r.pmax_mw; digits=1)) MW, ramp $(round(r.ramp_up_mw_per_h; digits=1)) MW/h up, " *
                "$(round(r.ramp_down_mw_per_h; digits=1)) down")
    end
end
# thermal_derating: each thermal unit's available share of its capacity in each hour, from the hour's temperature in its
# zone or region (temperature_<year>.csv) and the forced outage rates of src/model/thermal_derating.jl, at the quantile
# thermal_derating of each fleet's capacity out
if thermal_derating !== nothing
    isfile(series_path(year_series, "temperature")) ||
        error("thermal_derating needs the series temperature_$(sim_year).csv (New York's zones and the neighbor " *
              "regions, in °C), which is not in the series folder")
    derating_temperature = read_hourly_csv(year_series, "temperature")
    nrow(derating_temperature) == n_hours ||
        error("temperature_$(sim_year).csv: $(nrow(derating_temperature)) hours for the model's $(n_hours)")
    derated_units = ACORN.derating_units(; thermal=df_thermal, nuclear=df_nuclear, hydrogen=df_hydrogen,
        neighbor_units=neighbors === nothing ? nothing : neighbors.units,
        neighbor_thermal=neighbors === nothing ? nothing :
                         CSV.read(joinpath(ENV["RUN_DIR"], "config", "neighbors", "thermal_config.csv"), DataFrame))
    derating_available = ACORN.availability(derated_units, derating_temperature, thermal_derating)
    ACORN.attach_derating!(sys, derated_units, derating_available, model_hours())
    println("Thermal derating at quantile $(thermal_derating): $(nrow(derated_units)) units")
    for r in eachrow(ACORN.derating_summary(derated_units, derating_available, collect(model_hours())))
        println("  $(r.fleet): $(round(r.capacity_mw; digits=0)) MW, available " *
                "$(round(100 * r.mean_available; digits=1))% on average, " *
                "$(round(100 * r.min_available; digits=1))% at the lowest ($(r.min_hour))")
    end
end
# Each zone's load before and after distributed solar and small hydro are subtracted (the neighbors' load has nothing
# subtracted)
load_stages = Dict(z => (gross=zone_totals[z], dpv=get(dpv_z, z, zeros(n_hours)),
                         small_hydro=get(small_hydro_z, z, zeros(n_hours)),
                         dropped=haskey(behind_meter, z) ? behind_meter[z].dropped : zeros(n_hours))
                   for z in keys(zone_totals))
if neighbors !== nothing
    for (b, series) in neighbors.bus_load
        r = string(neighbors.bus_zone[b])
        stages = get(load_stages, r,
                     (gross=zeros(n_hours), dpv=zeros(n_hours), small_hydro=zeros(n_hours), dropped=zeros(n_hours)))
        load_stages[r] = merge(stages, (gross=stages.gross .+ series,))
    end
end

# --- Reserves: New York's load, renewables and units only ---
println("Adding reserves...")
add_reserves(sys; base_power=base_power, keep=x -> in_new_york(x, neighbor_regions))
println("  Reserves added")

# --- Zonal shedding: added after the reserves, so the Shed_ units carry none; with neighbors "nodes", also at the
# external load buses, at the same penalty ---
shed_units = nothing
if zonal_shedding
    shed_units = neighbors === nothing ? add_shed_units!(sys, bus_load, bus_zone, load_shed_penalty) :
                 add_shed_units!(sys, merge(bus_load, neighbors.bus_load), merge(bus_zone, neighbors.bus_zone),
                                 load_shed_penalty)
end
load_zones = sort(unique(collect(values(bus_zone))))

# --- Hourly transmission ratings and tie limits ---
interface_ratio = nothing
line_ratio = nothing
tie_caps = nothing
interface_bounds = Dict()
schedules = nothing
if transmission_ratings == "dynamic"
    println("Attaching hourly transmission ratings...")
    f_if = series_path(year_series, "interface_ratings")
    interface_ratio = read_hourly_csv(year_series, "interface_ratings")
    attach_interface_ratings!(sys, interface_ratio, f_if, built_interfaces; static=neighbor_interfaces)
    f_line = series_path(year_series, "line_ratings")
    if isfile(f_line)
        line_ratio = read_hourly_csv(year_series, "line_ratings")
        attach_line_ratings!(sys, line_ratio, f_line; dropped=dropped_branches)
    else
        @warn "No $(f_line): line ratings stay static"
    end
end
if source_schedules == "fixed"
    println("Attaching Source schedules...")
    schedules = attach_source_schedules!(sys, read_hourly_csv(year_series, "tie_schedule"),
                                         series_path(year_series, "tie_schedule"), source_static)
end
if tie_limits_mode == "hourly"
    println("Attaching hourly tie limits...")
    f_tie = series_path(year_series, "tie_limits")
    tie_caps = read_hourly_csv(year_series, "tie_limits")
    attach_tie_limits!(sys, tie_caps, f_tie, source_static)
    # With neighbors "nodes", ISO-NE's, PJM's and IESO's caps bind the flows on their border branches and links,
    # unless neighbor_tie_caps is "static"; the HQ Sources keep their hourly caps either way
    if neighbor_nodes && neighbor_tie_caps == "hourly"
        interface_bounds = add_tie_caps!(sys, df_ext, tie_caps, violation_penalty)
    elseif neighbor_nodes
        println("  neighbor_tie_caps \"static\": no Ties_* interfaces built")
    end
end
PSY.set_units_base_system!(sys, UnitSystem.SYSTEM_BASE)

#
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
#

#
#
#
#
#
#
#

###############################################################################
# Simulation setup
###############################################################################
isdir(staging_dir) && rm(staging_dir; recursive=true)
mkpath(staging_dir)

solver = if solver_name == "gurobi"
    optimizer_with_attributes(
        Gurobi.Optimizer,
        "TimeLimit"   => time_limit,
        "OutputFlag"  => 1,
        "LogToConsole" => 0,
        #"DualReductions"  => 0,   # ← disambiguates infeas vs unbounded
        #"LogFile"     => joinpath(year_output_dir, "gurobi.log"),
        "MIPGap"      => mip_gap,
        # each step from scratch: from the previous step's basis, Gurobi skips presolve, and the linear steps with
        # neighbors "nodes" took 8 to 10 times as long (HiGHS: the optimize hook below)
        "LPWarmStart" => 0,
        (solver_threads === nothing ? () : ("Threads" => Int(solver_threads),))...,
    )
else
    optimizer_with_attributes(
        HiGHS.Optimizer,
        "time_limit"  => time_limit,
        "mip_rel_gap" => mip_gap,
        "output_flag" => false,
        (solver_threads === nothing ? () : ("threads" => Int(solver_threads),))...,
    )
end


PSY.transform_single_time_series!(sys, Hour(horizon), Hour(interval))

ptdf = PTDF(sys)
if neighbors !== nothing
    try
        report_neighbor_placement(ptdf, sys, neighbors)
    catch e
        @error "The neighbors' placement check failed" exception=(e, catch_backtrace())
    end
end
mark_stage!("system")

# A branch with no rating in the network data gets 99999 MW (above), which never binds. Its flow limits are still two
# rows per branch and hour, each over every bus's injection, and together they hold most of the model's nonzeros and
# slow the solve (linear steps 3 to 5 times with HiGHS). With branch_flow_limits "auto", the branches have no flow
# limits when transmission_ratings is "static" and price_duals is false; the BR_ interfaces (above) then limit the
# rated branches' flows to the ratings in the network data, and no branch is built with one. StaticBranchUnbounded
# still builds the branches' flows (PTDFBranchFlow), which the interfaces sum and the results store.
rated_branches = PSY.with_units_base(sys, UnitSystem.NATURAL_UNITS) do
    count(b -> PSY.get_rating(b) < 99000.0, get_components(Line, sys)) +
    count(b -> PSY.get_rating(b) < 99000.0, get_components(Transformer2W, sys))
end
branch_formulation = branch_flow_limits == "always" || rated_branches > 0 || transmission_ratings == "dynamic" ||
                     price_duals ? StaticBranch : StaticBranchUnbounded
println("Branches: $(nameof(branch_formulation)) ($(rated_branches) built with a rating; " *
        "$(length(BRANCH_RATINGS)) whose flows BR_ interfaces limit)")
# monitored_branches "limited": PowerSimulations builds flows, and flow limits where the branches have them, only for
# the branches of monitored_branch_set (network_options.jl), and _unmonitored_flows (post_process.jl) computes the
# others' flows for the outputs. With no branch limits (StaticBranchUnbounded), the solver gets the same model as with
# "all".
branch_attributes = Dict{String, Any}()
monitored = Set(PSY.get_name(b) for T in (Line, Transformer2W) for b in get_components(T, sys))
if monitored_branches == "limited"
    monitored = monitored_branch_set(sys; line_ratio=line_ratio)
    branch_attributes["filter_function"] = let keep = monitored
        x -> PSY.get_name(x) in keep
    end
    UNMONITORED_BRANCHES[] = (
        names=Dict("PTDFBranchFlow__$(nameof(T))" => sort([PSY.get_name(b) for b in get_components(T, sys)
                                                            if !(PSY.get_name(b) in monitored)])
                   for T in (Line, Transformer2W)),
        ptdf=ptdf, base_power=base_power)
else
    println("Monitored branches: all $(length(monitored))")
end

template_uc = PSI.template_unit_commitment(;
    network=NetworkModel(PSI.PTDFPowerModel, use_slacks=true, PTDF_matrix=ptdf,
                         duals=price_duals ? [CopperPlateBalanceConstraint] : DataType[]),
)

branch_duals = price_duals ? [FlowRateConstraint] : DataType[]
if thermal_derating === nothing
    set_device_model!(template_uc, ThermalStandard, THERMAL_FORMULATIONS[thermal_formulation])
else
    # The availability series becomes the units' ActivePowerTimeSeriesParameter (src/model/thermal_derating.jl)
    set_device_model!(template_uc, DeviceModel(ThermalStandard, ACORN.ThermalFullLoadDispatch;
        time_series_names=merge(PSI.get_default_time_series_names(ThermalStandard, ACORN.ThermalFullLoadDispatch),
                                Dict{Any, String}(PSI.ActivePowerTimeSeriesParameter => ACORN.DERATING_SERIES))))
end
set_device_model!(template_uc, DeviceModel(PSY.Source, ImportExportSourceModel;
                                           attributes=Dict{String, Any}("reservation" => source_reservation)))
set_device_model!(template_uc, StandardLoad, StaticPowerLoad)
set_device_model!(template_uc, DeviceModel(EnergyReservoirStorage, StorageDispatchWithReserves;
                                           attributes=Dict{String, Any}("reservation" => storage_reservation)))
set_device_model!(template_uc, DeviceModel(Transformer2W, branch_formulation; duals=branch_duals,
                                           attributes=branch_attributes))
set_device_model!(template_uc, DeviceModel(Line, branch_formulation; duals=branch_duals, attributes=branch_attributes))
neighbor_nodes && set_device_model!(template_uc, TwoTerminalGenericHVDCLine, HVDCTwoTerminalLossless)
set_device_model!(template_uc, RenewableDispatch, RenewableFullDispatch)
set_device_model!(template_uc, HydroDispatch, HydroDispatchRunOfRiver)
nrow(flex_devices) > 0 && set_device_model!(template_uc, PSY.ShiftablePowerLoad, FlexibleLoadShift)
if hydro_energy_periods
    # Large hydro on energy periods (src/hydro_periods.jl): turbines on reservoirs whose level is energy, with no
    # target at the end of the horizon; ACORNProblem adds the level limit, whose series is "level_limit"
    level_series = PSI.get_default_time_series_names(PSY.HydroReservoir, HydroEnergyModelReservoir)
    level_series[HydroLevelLimitParameter] = "level_limit"
    set_device_model!(template_uc, PSY.HydroTurbine, HydroTurbineEnergyDispatch)
    set_device_model!(template_uc, DeviceModel(PSY.HydroReservoir, HydroEnergyModelReservoir;
        attributes=Dict{String, Any}("energy_target" => false, "hydro_budget" => false),
        time_series_names=level_series))
end
# One model per interface, so the internal interfaces and the corridors can differ in slack and formulation
set_interface_models!(template_uc, sys; dynamic=transmission_ratings == "dynamic",
                      internal_slack=internal_slack, duals=price_duals)
set_service_model!(template_uc,
    ServiceModel(VariableReserve{ReserveUp}, RangeReserve; use_slacks=true))

models = SimulationModels(
    decision_models=[
        DecisionModel{hydro_energy_periods ? ACORNProblem : PSI.GenericOpProblem}(
            template_uc,
            sys,
            name="UC",
            optimizer=solver,
            initialize_model=false,
            optimizer_solve_log_print=false,
            check_numerical_bounds=false,
            # true hands the solver the previous step's solution as a start, from which HiGHS skips presolve (5 to 10
            # times slower linear steps); Gurobi uses start values only for MIPs
            warm_start=warm_start,
            system_to_file=false,
            store_variable_names=false
        ),
    ],
)

sequence = SimulationSequence(models=models, ini_cond_chronology=InterProblemChronology())

# The year's steps start on 1 January at 00:00 and every `interval` hours after it, as long as each step's horizon ends
# within the model's hours. Without the next year's series that leaves 31 December as look-ahead only (364 steps with
# horizon 48 and interval 24); with them (overlap_days), the last step holds 31 December's last hour.
total_steps = min(cld(YEAR_HOURS, interval), fld(YEAR_HOURS + year_series.after - horizon, interval) + 1)
1 <= start_step <= total_steps || error("start_step must lie in 1:$(total_steps)")
steps = total_steps - start_step + 1
max_steps === nothing || (steps = min(steps, Int(max_steps)))
window_start = first(TIMESTAMPS_2019) + Hour((start_step - 1) * interval)
# With overlap_days, the simulation starts that many days before the first step of the window (before 1 January, on the
# previous year's series, for a window from step 1), or as early as the model's hours allow. The outputs drop these
# warm-up steps and keep the window's hours in the year.
warmup_steps = min(24 * overlap_days, year_series.before + (start_step - 1) * interval) ÷ interval
initial_time = window_start - Hour(warmup_steps * interval)
output_hours = min(steps * interval, YEAR_HOURS - (start_step - 1) * interval)
overlap_days > 0 && (RESULTS_WINDOW[] = (start_time=window_start, len=output_hours))
merge!(overlap_info, Dict("warmup_steps" => warmup_steps, "output_start" => string(window_start),
                          "output_hours" => output_hours))

sim = Simulation(
    name="sim",
    steps=warmup_steps + steps,
    models=models,
    sequence=sequence,
    simulation_folder=staging_dir,
    initial_time=initial_time,
)

###############################################################################
# Build and execute
###############################################################################
println("Building simulation for year $(sim_year) ($(steps) steps from $(window_start), $(horizon)h horizon" *
        (warmup_steps > 0 ? ", after $(warmup_steps) warm-up steps from $(initial_time))..." : ")..."))
build_status = nothing
build_seconds = @elapsed (build_status = build!(sim, serialize=true))
println("  Build status $(build_status) in $(round(build_seconds; digits=1)) s")
monitored_branches == "limited" &&
    check_monitored_branches(PSI.get_simulation_model(models, :UC), sys; line_ratio=line_ratio)
mark_stage!("build")
# HiGHS, too, solves each step from scratch (Gurobi: LPWarmStart, above). It would start from the previous step's
# basis and skip presolve, unless its solver is cleared first.
if solver_name == "highs"
    JuMP.set_optimize_hook(
        PSI.get_jump_model(PSI.get_optimization_container(PSI.get_simulation_model(sim, :UC))),
        (m; kwargs...) -> begin
            HiGHS.Highs_clearSolver(JuMP.unsafe_backend(m))
            JuMP.optimize!(m; ignore_optimize_hook=true, kwargs...)
        end)
end
println("Executing simulation...")
# A 128 MiB store cache instead of PowerSimulations' 1024 MiB, to lower peak memory (not measured). The cache buffers
# results until they are written and keeps recent variables and duals for reading.
execute_seconds = @elapsed execute!(sim; enable_progress_bar=false, cache_size_mib=128)
println("  Executed in $(round(execute_seconds; digits=1)) s")
mark_stage!("execute")


###############################################################################
# Extract and save results
###############################################################################
results     = SimulationResults(sim; ignore_status=true)
results_uc  = get_decision_problem_results(results, "UC")
set_system!(results_uc, sys)

results_path = joinpath(results.path, "results")
mkpath(results_path)
monitored_branches == "limited" && check_unmonitored_flows(results_uc, ptdf, base_power)

file_attrib = ["schema_version" => RESULTS_SCHEMA_VERSION, "run_name" => run_name, "year" => sim_year]
if results_detail == "full"
    variables = PSI.read_realized_variables(results_uc; RESULTS_WINDOW[]...)
    export_results_nc(results_uc, variables, "UC", results_path; attrib=file_attrib)
    println("PowerSimulations' tables written to $(joinpath(results_path, "results.nc"))")
end

# One row per step solved; optimizer_stats.csv keeps the window's steps, without the warm-up
all_stats = PSI.read_optimizer_stats(results_uc)
optimizer_stats = all_stats[(warmup_steps + 1):end, :]
overlap_info["warmup_solve_seconds"] = sum(all_stats.solve_time[1:warmup_steps]; init=0.0)
CSV.write(joinpath(results_path, "optimizer_stats.csv"), optimizer_stats)
total_objective = sum(optimizer_stats.objective_value)
println("Total simulation objective value: $(round(total_objective; digits=2))")

export_network_flows(results_uc, sys, results_path;
    interface_ratio=interface_ratio, line_ratio=line_ratio, tie_caps=tie_caps, tie_static=source_static,
    shed_units=shed_units, load_zones=load_zones, thermal_units=thermal_units, neighbor_regions=neighbor_regions,
    interface_bounds=interface_bounds, schedules=schedules)
# A failure in the neighbors' outputs is logged rather than stopping the run before its other outputs.
if neighbors !== nothing
    try
        export_neighbors(results_uc, sys, results_path; nb=neighbors, shed_units=shed_units)
    catch e
        @error "Writing neighbors.csv and neighbor_ties.csv failed" exception=(e, catch_backtrace())
    end
end
export_curtailment(results_uc, results_path; renewable_units=renewable_units, behind_meter=behind_meter,
                   hydro_available=hydro_available, base_power=base_power)
shed_units === nothing || CSV.write(joinpath(results_path, "shed_units.csv"), shed_units)
hydro_energy_periods && CSV.write(joinpath(results_path, "hydro_energy_periods.csv"),
                                  filter(r -> is_year_period(r.period), hydro_period_table))
flex_shifted = nrow(flex_devices) > 0 ? export_flexible_demand(results_uc, results_path, flex_devices) :
               Dict(c => 0.0 for c in FLEX_COMPONENTS)
price_duals && write_price_inputs(ptdf, sys, results_path)
export_zonal_results(results_uc, sys, results_path; catalog=unit_types, ny_zones=string.(load_zones),
    load_stages=load_stages, flex_devices=flex_devices, shed_units=shed_units, base_power=base_power,
    hydro_available=hydro_available, storage_discharge_cost=storage_discharge_cost, ptdf=price_duals ? ptdf : nothing,
    attrib=file_attrib)
println("Results written to the staging folder $(results_path)")

mark_stage!("post_process")
open(joinpath(results_path, "timing.json"), "w") do io
    JSON.print(io, Dict(
        "schema_version" => RESULTS_SCHEMA_VERSION, "run_name" => run_name,
        "climate_scenario" => get(ENV, "CLIMATE_SCENARIO", ""),
        "year" => sim_year, "steps" => steps, "start_step" => start_step, "horizon_h" => horizon,
        "interval_h" => interval, "solver" => solver_name, "mip_gap" => mip_gap,
        "build_seconds" => build_seconds, "execute_seconds" => execute_seconds,
        "solve_seconds_total" => sum(all_stats.solve_time),
        "peak_memory_gb" => round(Int(Sys.maxrss()) / 2^30; digits=3),      # the process's peak resident memory
        "stage_seconds" => Dict(stage_marks[i][1] => round(stage_marks[i][2] - stage_marks[i - 1][2]; digits=2)
                                for i in 2:length(stage_marks)),
        "stage_peak_memory_gb" => Dict(m[1] => round(m[3] / 2^30; digits=3) for m in stage_marks[2:end]),
        "julia_threads" => Threads.nthreads(),
        "solver_package_version" => string(pkgversion(solver_name == "gurobi" ? Gurobi : HiGHS)),
        "objective_total" => total_objective,
        "flexible_demand_shifted_mwh" => flex_shifted,
        "overlap" => overlap_info,
        # With full_load_dispatch, each region's units with a floor and their floors (fractions of Pmax), as the run
        # resolved output_floor and ny_output_floor
        "floors" => floored === nothing ? nothing :
                    Dict(region => Dict(r.unit => r.floor for r in eachrow(floored) if r.region == region)
                         for region in unique(floored.region)),
        "options" => Dict("transmission_ratings" => transmission_ratings, "tie_limits" => tie_limits_mode,
                          "neighbor_tie_caps" => neighbor_tie_caps, "source_schedules" => source_schedules,
                          "internal_interface_slack" => internal_slack, "interface_penalty" => interface_penalty,
                          "zonal_shedding" => zonal_shedding, "thermal_formulation" => thermal_formulation,
                          "output_floor" => thermal_formulation == "full_load_dispatch" ? output_floor : nothing,
                          "ny_output_floor" => thermal_formulation == "full_load_dispatch" ? ny_output_floor : nothing,
                          "floor_ramp" => thermal_formulation == "full_load_dispatch" ? floor_ramp : nothing,
                          "thermal_derating" => thermal_derating,
                          "source_reservation" => source_reservation, "price_duals" => price_duals,
                          "ny_load_multiplier" => ny_load_multiplier,
                          "interconnect_prices" => config["interconnect_prices"], "export_price" => export_price,
                          "neighbors" => neighbors_mode,
                          "storage_discharge_cost" => storage_discharge_cost,
                          "storage_reservation" => storage_reservation,
                          "hydro_energy_periods" => hydro_energy_periods,
                          "external_buses" => build_external,
                          "warm_start" => warm_start, "branch_flow_limits" => branch_flow_limits,
                          "branch_formulation" => string(nameof(branch_formulation)),
                          "branch_rating_interfaces" => length(rating_interfaces),
                          "monitored_branches" => monitored_branches, "monitored_branch_count" => length(monitored),
                          "threads" => solver_threads, "time_limit" => time_limit,
                          "results_detail" => results_detail, "overlap_days" => overlap_days,
                          "hydrogen_fuel" => hydrogen_fuel,
                          "flexible_demand" => Dict(c => Dict(pairs(s)) for (c, s) in flexible_demand)),
    ), 2)
end
println("Timing written to $(joinpath(results_path, "timing.json")); peak memory " *
        "$(round(Int(Sys.maxrss()) / 2^30; digits=2)) GB")

println("\nSimulation complete!")
println("  Year:         $(sim_year)")
println("  Steps:        $(steps)")
println("  Results path: $(year_output_dir)")
if results_detail == "full"
    for (name, df) in variables
        println("  $(name): $(nrow(df)) rows x $(ncol(df)-1) components")
    end
end


# --- Keep PowerSimulations' log with the results, replace the year's folder, and drop the staging folder (with
# PowerSimulations' data store and serialized problems) ---
psi_log = joinpath(results.path, "logs", "simulation.log")
isfile(psi_log) && cp(psi_log, joinpath(results_path, "simulation.log"); force=true)
isdir(year_output_dir) && rm(year_output_dir; recursive=true)
mv(results_path, year_output_dir)
rm(staging_dir; recursive=true)


exit(0)
