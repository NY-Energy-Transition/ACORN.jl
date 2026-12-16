# Options this fork adds to sienna_ny, each a key in simulation.json. With a key missing, the model is upstream
# sienna_ny's.
#
#   (defaults marked *)
#   transmission_ratings      "static"* | "dynamic" hourly ratios from preprocessing/make_ratings.py:
#                             interface_ratings_<year>.csv scales the limits of IF_1..IF_13 and line_ratings_<year>.csv
#                             the ratings of the lines that have their own rating (three border lines; both files in
#                             TIMESERIES_DIR)
#   tie_limits                "static"* | "hourly"  hourly import and export caps per Source from
#                             tie_limits_<year>.csv in TIMESERIES_DIR (MW columns <Source>_import, <Source>_export);
#                             with neighbors "nodes", the caps of ISO-NE's, PJM's and IESO's Sources bind the flows on
#                             their border branches and links instead (Ties_* interfaces, add_tie_caps! in neighbors.jl)
#   internal_interface_slack  true* | false         false makes IF_1..IF_14 hard limits (corridors keep slack)
#   interface_penalty         $/MWh                 cost of an interface slack. Unset: load_shed_penalty applied to a
#                             per-unit slack, i.e. load_shed_penalty / base_power $/MWh
#   zonal_shedding            true | false*         a Shed_<bus> unit at every load bus, cost load_shed_penalty $/MWh
#   thermal_formulation       "basic_dispatch"* | "dispatch_no_min" | "basic_uc"
#   source_reservation        true* | false         ImportExportSourceModel's binary that stops a Source importing
#                             and exporting in the same hour
#   solver                    "gurobi"* | "highs"; mip_gap (1e-2), time_limit (10000 s), threads (solver default)
#   solver_log                true | false*         write the solver's log of every step to solver.log in the
#                             year's output folder (experiment-trace only)
#   solver_options            {}*                   solver parameters, name => value, set after ACORN's own
#                             (for example {"LPWarmStart": 0} for Gurobi; experiment-trace only)
#   start_step, max_steps     a window of the year: steps start_step (1) .. start_step + max_steps - 1
#   overlap_days              0* .. 31              days of the previous and next years' series around the year
#                             (src/year_overlap.jl); the outputs keep the year's hours
#   price_duals               true | false*         record balance, branch and interface duals, add zonal LMPs to
#                             zonal.nc, and write ptdf.csv and interface_branches.csv
#   results_detail            "zonal"* | "full"     "full" also writes PowerSimulations' tables to results.nc; every
#                             run writes zonal.nc and unit_summary.csv (src/zonal_results.jl)
#   export_price              $/MWh (0.01)          what an export earns; imports cost interconnect_prices (one price
#                             per neighboring system)
#   neighbors                 "sources"* | "nodes"  "nodes" builds ISO-NE, PJM (PJM_East and PJM_Rest) and IESO as
#                             load and generators at their external buses (src/neighbors.jl, docs/neighbors.md) and
#                             the links of hvdc_config.csv;
#                             only Hydro-Québec stays a Source. Needs zonal_shedding
#   external_buses            true | false*         with "sources", true also builds the ISO-NE, PJM and IESO buses,
#                             the branches to them and the corridors; "nodes" always builds them
#   monitored_branches        "all"* | "limited"    "limited" builds flows, and flow limits where branch_flow_limits
#                             gives them, only for the branches that monitored_branch_set keeps (a rating, an
#                             interface, two zones or regions, an hourly rating, a parallel circuit); the others stay
#                             in the PTDF network. branch_flows.csv computes their flows from the PTDF and the buses'
#                             injections; results.nc has PowerSimulations' flows of the monitored branches only
#                             (experiment-speed only)
#   in_memory_store           true | false*         keep PowerSimulations' results store in memory rather than in an
#                             HDF5 file (execute!'s in_memory keyword); two fixes below make PowerSimulations 0.33.5's
#                             in-memory store give what the HDF5 store gives (experiment-speed only)

const THERMAL_FORMULATIONS = Dict(
    "basic_dispatch" => ThermalBasicDispatch,      # holds every unit at or above Pmin in every hour
    "dispatch_no_min" => ThermalDispatchNoMin,     # continuous, 0 to Pmax
    "basic_uc" => ThermalBasicUnitCommitment,      # on/off binaries, Pmin when on
)

is_corridor(name) = endswith(name, "_corridor")
# The interfaces that hold the ties to a neighbor within its hourly caps (neighbors "nodes", tie_limits "hourly")
is_tie_cap(name) = startswith(name, "Ties_")
# The interfaces that limit rated branches' flows to their ratings (branch_rating_interfaces)
is_branch_rating(name) = startswith(name, "BR_")
# The ratings (MW) that branch_rating_interfaces moved to interfaces, by branch: the branches are built unrated, and
# branches.csv reports these ratings
const BRANCH_RATINGS = Dict{String, Float64}()

"""
    branch_rating_interfaces(df_branch, names)

The interfaces that limit the flows of branch_config.csv's branches (`df_branch`, named `names`) to their ratings
when the branches are built unrated, with transmission_ratings "static", branch_flow_limits "auto" and price_duals
false. A branch with a rating (rating_A, MW; 0 or 99999 for none) gets `BR_<branch>`, over the branch alone, with
limits of minus and plus its rating. Circuits that join the same two buses in the same direction, which
PowerNetworkMatrices merges into one flow, get one interface, `BR_<first circuit>`, over all of them, with the
lowest of their ratings (99999 MW for an unrated circuit): the limit PowerSimulations 0.33.5's StaticBranch puts on
the merged flow. Returns (name, direction mapping, rating) for each interface, in the order of the branches.
"""
function branch_rating_interfaces(df_branch, names)
    rating(i) = df_branch.rating_A[i] != 0.0 ? Float64(df_branch.rating_A[i]) : 99999.0     # as the branches are built
    circuits = Dict{Tuple{Int, Int}, Vector{Int}}()
    for i in 1:nrow(df_branch)
        push!(get!(circuits, (df_branch.from[i], df_branch.to[i]), Int[]), i)
    end
    interfaces = Tuple{String, Dict{String, Float64}, Float64}[]
    for idx in sort(collect(values(circuits)); by=first)
        any(i -> rating(i) < 99000.0, idx) || continue
        push!(interfaces, ("BR_" * names[first(idx)], Dict(names[i] => 1.0 for i in idx), minimum(rating.(idx))))
    end
    return interfaces
end

_ts(name, values) =
    PSY.SingleTimeSeries(name, TimeArray(model_hours(), Float64.(values)); scaling_factor_multiplier=nothing)

"""
    attach_interface_ratings!(sys, df, file, internal_names; static=String[])

Attach the hourly derating of the internal interfaces, as fractions of their static limits, from `df` (`file`, read
with `read_hourly_csv`). The same ratio scales both directions. An interface without a column keeps ratio 1 (it still
needs the series: VariableMaxInterfaceFlow is applied to every internal interface), with a warning unless it is in
`static`, as the interface between PJM_East and PJM_Rest is.
"""
function attach_interface_ratings!(sys, df, file, internal_names; static=String[])
    for name in internal_names
        iface = PSY.get_component(PSY.TransmissionInterface, sys, name)
        if name in static
            ratio = ones(nrow(df))
        elseif name in names(df)
            ratio = Float64.(df[!, name])
        else
            @warn "No column for $name in $file: its limits stay static"
            ratio = ones(nrow(df))
        end
        all(0.0 .<= ratio .<= 1.0) || error("$name ratings in $file must lie in [0, 1]")
        PSY.add_time_series!(sys, iface, _ts("max_active_power_flow_limit", ratio))
        PSY.add_time_series!(sys, iface, _ts("min_active_power_flow_limit", ratio))
        println("  $name: rating ratio min $(round(minimum(ratio); digits=3)), mean $(round(sum(ratio) / length(ratio); digits=3))")
    end
    return
end

"""
    attach_line_ratings!(sys, df, file; dropped=String[])

Attach the hourly derating of individual Lines ("dynamic_line_ratings", a fraction of the static rating) from `df`
(`file`, read with `read_hourly_csv`). Columns for the branches in `dropped` (not built because external_buses is
false) are skipped.
"""
function attach_line_ratings!(sys, df, file; dropped=String[])
    skipped = intersect(names(df), dropped)
    isempty(skipped) || println("  No dynamic ratings for $(join(skipped, ", ")): not built without external buses")
    for name in setdiff(names(df), skipped)
        line = PSY.get_component(PSY.Line, sys, name)
        line === nothing && error("$file has a column for $name, which is not a Line in the system")
        ratio = Float64.(df[!, name])
        all(0.0 .<= ratio .<= 1.0) || error("$name ratings in $file must lie in [0, 1]")
        PSY.add_time_series!(sys, line, _ts("dynamic_line_ratings", ratio))
    end
    println("  Dynamic ratings on $(ncol(df) - length(skipped)) lines")
    return
end

"""
    attach_tie_limits!(sys, df, file, static)

Attach hourly import and export caps per Source from `df` (`file`, read with `read_hourly_csv`; MW columns
<Source>_import and <Source>_export), checked against the static caps in `static` (columns source, import_mw,
export_mw: the interconnect table).

PSI multiplies both series by the Source's `active_power_limits.max`, so they are stored as fractions of it. In
FULL_SIMULATION.jl that field is given in MW on a 100 MVA device base, so it reads as 100 x the MW cap; the static
caps are enforced by the offer curves' breakpoints ([0, import_mw], [0, export_mw]). Dividing by the field itself
gives the hourly caps in MW whatever value the field holds.
"""
function attach_tie_limits!(sys, df, file, static)
    caps = Dict(r.source => r for r in eachrow(static))
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    for src in PSY.get_components(PSY.Source, sys)
        name = PSY.get_name(src)
        cols = ("$(name)_import", "$(name)_export")
        all(c -> c in names(df), cols) || error("$file has no columns $(cols) for $name")
        multiplier = PSY.get_active_power_limits(src).max     # natural units, the same field PSI multiplies by
        imp, exp_ = Float64.(df[!, cols[1]]), Float64.(df[!, cols[2]])
        s = caps[name]
        (all(0.0 .<= imp .<= s.import_mw + 1e-6) && all(0.0 .<= exp_ .<= s.export_mw + 1e-6)) ||
            error("$name caps in $file must lie within its static limits [0, $(s.import_mw)] and [0, $(s.export_mw)] MW")
        PSY.add_time_series!(sys, src, _ts("max_active_power_out", imp ./ multiplier))
        PSY.add_time_series!(sys, src, _ts("max_active_power_in", exp_ ./ multiplier))
        println("  $name: mean import cap $(round(sum(imp) / length(imp); digits=1)) of $(s.import_mw) MW, " *
                "mean export cap $(round(sum(exp_) / length(exp_); digits=1)) of $(s.export_mw) MW")
    end
    return
end

"""
    add_shed_units!(sys, bus_load, bus_zone, penalty)

Add a Shed_<bus> unit at each load bus: 0 to the bus's peak load, linear cost `penalty` \$/MWh, no ramp limit. With
hard interfaces, load in a load pocket (NYC, Long Island) can only go unserved at its own buses: the network slack
that PSI adds sits at the PTDF reference bus, and its injection would have to cross the same binding interface.
Returns a table of the units.
"""
function add_shed_units!(sys, bus_load, bus_zone, penalty)
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    rows = DataFrame(unit=String[], bus=Int[], zone=String[], peak_load_mw=Float64[])
    for b in sort(collect(keys(bus_load)))
        peak = maximum(bus_load[b])
        peak > 0 || continue
        bus = first(PSY.get_components(x -> PSY.get_number(x) == b, PSY.ACBus, sys))
        name = "Shed_$(b)"
        unit = PSY.ThermalStandard(;
            name=name, available=true, status=true, bus=bus,
            active_power=0.0, reactive_power=0.0,
            rating=peak / base_power,
            active_power_limits=(min=0.0, max=peak / base_power),
            reactive_power_limits=nothing, ramp_limits=nothing,
            operation_cost=PSY.ThermalGenerationCost(;
                variable=PSY.CostCurve(PSY.LinearCurve(Float64(penalty))),
                fixed=0.0, start_up=0.0, shut_down=0.0),
            base_power=base_power, time_limits=nothing,
            prime_mover_type=PSY.PrimeMovers.OT, fuel=PSY.ThermalFuels.OTHER,
            time_at_status=999.0,
        )
        PSY.add_component!(sys, unit)
        push!(rows, (name, b, bus_zone[b], peak))
    end
    println("  Added $(nrow(rows)) zonal shedding units at $(penalty) \$/MWh")
    return rows
end

"""
    set_interface_models!(template, sys; dynamic, internal_slack, duals)

Set one ServiceModel per interface. The interfaces of interfaceflow_limits.csv (IF_1..IF_14) are
VariableMaxInterfaceFlow when `dynamic` is true (IF_14's hourly ratio stays 1), with or without slack; the import
corridors (IF_<area>_corridor) keep ConstantMaxInterfaceFlow with slack; the hourly tie caps (Ties_*) are
VariableMaxInterfaceFlow with slack.
"""
function set_interface_models!(template, sys; dynamic::Bool, internal_slack::Bool, duals::Bool)
    for iface in PSY.get_components(PSY.TransmissionInterface, sys)
        name = PSY.get_name(iface)
        corridor = is_corridor(name)
        tie_cap = is_tie_cap(name)
        # a branch's rating stays what the branch's own limits are: static and without slack
        branch_rating = is_branch_rating(name)
        formulation = (tie_cap || (dynamic && !corridor && !branch_rating)) ? VariableMaxInterfaceFlow :
                      ConstantMaxInterfaceFlow
        set_service_model!(template, ServiceModel(PSY.TransmissionInterface, formulation, name;
            use_slacks=!branch_rating && (corridor || tie_cap || internal_slack),
            duals=duals ? [InterfaceFlowLimit] : DataType[]))
    end
    return
end

# PSI 0.33.5 bug: with VariableMaxInterfaceFlow, each named ServiceModel's argument stage adds the limit parameters
# for every available TransmissionInterface rather than its own, so a second interface throws "... is already
# stored", and corridors without the series fail the "Not all TransmissionInterfaces devices have time series"
# check. This method is the same as PSI's except that it adds parameters only for the model's own interface. It is
# more specific than PSI's (PTDF network models only), so PSI's method still serves other network models.
function PSI.construct_service!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    ::PSI.ArgumentConstructStage,
    model::PSI.ServiceModel{PSY.TransmissionInterface, PSI.VariableMaxInterfaceFlow},
    devices_template::Dict{Symbol, PSI.DeviceModel},
    incompatible_device_types::Set{<:DataType},
    network_model::PSI.NetworkModel{<:PSI.AbstractPTDFModel},
)
    interfaces = PSI.get_available_components(model, sys)
    name = PSI.get_service_name(model)
    interface = PSY.get_component(PSY.TransmissionInterface, sys, name)
    if PSI.get_use_slacks(model)
        @assert PSY.get_available(interface)
        PSI.transmission_interface_slacks!(container, interface)
    end
    PSI.lazy_container_addition!(
        container,
        PSI.InterfaceTotalFlow(),
        PSY.TransmissionInterface,
        PSY.get_name.(interfaces),
        PSI.get_time_steps(container),
    )
    ts_names = unique(PSY.get_name.(PSY.get_time_series_keys(interface)))
    for ts in ("min_active_power_flow_limit", "max_active_power_flow_limit")
        ts in ts_names || error("TransmissionInterface $name has no time series $ts (VariableMaxInterfaceFlow)")
    end
    PSI.add_parameters!(container, PSI.MinInterfaceFlowLimitParameter, interface, model)
    PSI.add_parameters!(container, PSI.MaxInterfaceFlowLimitParameter, interface, model)
    PSI.add_feedforward_arguments!(container, model, interface)
    return
end

# HVDC links in an interface. Under PTDF, PSI 0.33.5 sums an interface's flow from its branches' PTDFBranchFlow
# expressions, which a link does not have, so the links of an interface (with their directions) are listed here by
# interface name (add_tie_caps! in neighbors.jl), and this method, more specific than PSI's (PTDFPowerModel only), adds
# their flows to the interface's expression after PSI has added the AC branches'. An interface with links only lists
# one AC branch with direction 0, and PSI's method is skipped for it. With no interface listed, the method is PSI's.
const INTERFACE_LINKS = Dict{String, Vector{Pair{String, Float64}}}()

function PSI.add_to_expression!(
    container::PSI.OptimizationContainer,
    ::Type{PSI.InterfaceTotalFlow},
    ::Type{PSI.PTDFBranchFlow},
    service::PSY.TransmissionInterface,
    model::PSI.ServiceModel{PSY.TransmissionInterface, PSI.VariableMaxInterfaceFlow},
    network_model::PSI.NetworkModel{PSI.PTDFPowerModel},
)
    name = PSY.get_name(service)
    links = get(INTERFACE_LINKS, name, nothing)
    if links === nothing || any(!iszero, values(PSY.get_direction_mapping(service)))
        invoke(PSI.add_to_expression!,
               Tuple{PSI.OptimizationContainer, Type{PSI.InterfaceTotalFlow}, Type{PSI.PTDFBranchFlow},
                     PSY.TransmissionInterface, PSI.ServiceModel{PSY.TransmissionInterface, PSI.VariableMaxInterfaceFlow},
                     PSI.NetworkModel{<:PSI.AbstractPTDFModel}},
               container, PSI.InterfaceTotalFlow, PSI.PTDFBranchFlow, service, model, network_model)
    end
    links === nothing && return
    expression = PSI.get_expression(container, PSI.InterfaceTotalFlow(), PSY.TransmissionInterface)
    flow = PSI.get_variable(container, PSI.FlowActivePowerVariable(), PSY.TwoTerminalGenericHVDCLine)
    for (link, direction) in links, t in PSI.get_time_steps(container)
        JuMP.add_to_expression!(expression[name, t], flow[link, t], direction)
    end
    return
end

# PSI 0.33.5 bug: interface limits (InterfaceFlowLimit) and PTDF branch limits (FlowRateConstraint) are stored in
# constraint containers keyed "ub" and "lb", but PSI makes their dual containers with no key (and, for an interface,
# passes all interfaces where it expects one), so requesting these duals fails. These methods make each dual
# container with the same key and axes as its constraint container; PSI's generic dual computation then fills them.
# Results: InterfaceFlowLimit__TransmissionInterface__ub/lb and FlowRateConstraint__Line/Transformer2W__ub/lb.
function _add_duals_like_constraints!(container, ::Type{C}, ::Type{T}) where {C, T}
    duals = PSI.get_duals(container)
    constraints = PSI.get_constraints(container)
    for meta in ("ub", "lb")
        key = PSI.ConstraintKey(C, T, meta)
        (haskey(duals, key) || !haskey(constraints, key)) && continue
        PSI.add_dual_container!(container, C, T, axes(constraints[key])...; meta=meta)
    end
    return
end

function PSI.add_constraint_dual!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    model::PSI.ServiceModel{PSY.TransmissionInterface, D},
) where {D <: Union{PSI.ConstantMaxInterfaceFlow, PSI.VariableMaxInterfaceFlow}}
    for c in PSI.get_duals(model)
        _add_duals_like_constraints!(container, c, PSY.TransmissionInterface)
    end
    return
end

function PSI.add_constraint_dual!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    model::PSI.DeviceModel{T, PSI.StaticBranch},
) where {T <: PSY.ACTransmission}
    for c in PSI.get_duals(model)
        _add_duals_like_constraints!(container, c, T)
    end
    return
end

# PSI 0.33.5 bug: with in_memory_store (execute!'s in_memory keyword), the store keeps a result indexed by time only,
# such as an interface's slack, as the 1-D array it is given, where the HDF5 store keeps a table of one column named
# after the result's key. Updating the simulation state reads the result back and fails, as update_decision_state! has
# no method for a 1-D array. This method, more specific than PSI's, stores such a result as the HDF5 store does.
function PSI.write_result!(
    store::PSI.DecisionModelStore,
    name::Symbol,
    key::PSI.OptimizationContainerKey,
    index::PSI.DecisionModelIndexType,
    update_timestamp::Dates.DateTime,
    array::JuMP.Containers.DenseAxisArray{Float64, 1, Tuple{UnitRange{Int}}},
)
    column = only(only(PSI.get_column_names_from_axis_array(key, array)))
    table = JuMP.Containers.DenseAxisArray(reshape(array.data, 1, :), [column], axes(array, 1))
    return PSI.write_result!(store, name, key, index, update_timestamp, table)
end

"""
    optimizer_stats_table(results, sim; in_memory)

PowerSimulations' optimizer statistics of `results` (one row per step solved). PSI 0.33.5's in-memory store gives a
different table from the HDF5 store's: it adds a DateTime column whose every row holds all the steps' times, and it
leaves missing the values that the HDF5 store writes as NaN. With `in_memory`, the table is built from the stored
statistics as the HDF5 store builds it, so that optimizer_stats.csv does not depend on the store.
"""
function optimizer_stats_table(results, sim; in_memory::Bool)
    in_memory || return PSI.read_optimizer_stats(results)
    model = PSI.get_dm_data(PSI.get_simulation_store(sim))[Symbol(PSI.get_model_name(results))]
    return DataFrame([IS.to_namedtuple(IS.Optimization.OptimizerStats(vec(IS.Optimization.to_matrix(s))))
                      for s in values(model.optimizer_stats)])
end

"""
    monitored_branch_set(sys; line_ratio=nothing)

The names of the Lines and Transformer2Ws whose flows the model builds with monitored_branches "limited": those with
a rating in the network data (below 99000 MW), in a TransmissionInterface, joining two areas (New York's zones or
the neighbor regions: the border branches, the flows of zone_flows.csv and zonal.nc, and the flows between neighbor
regions in neighbors.csv), with an hourly rating (a column of `line_ratio`), or in parallel with another branch
(PowerNetworkMatrices merges parallel circuits into one flow, which PowerSimulations builds whatever the filter). A
branch outside the set has a rating of 99999 MW, which never binds, and only branch_flows.csv reports its flow.
Prints how many branches each reason keeps.
"""
function monitored_branch_set(sys; line_ratio=nothing)
    branches = vcat(collect(PSY.get_components(PSY.Line, sys)), collect(PSY.get_components(PSY.Transformer2W, sys)))
    in_interface = Set{String}()
    for iface in PSY.get_components(PSY.TransmissionInterface, sys)
        union!(in_interface, keys(PSY.get_direction_mapping(iface)))
    end
    buses(br) = (PSY.get_number(PSY.get_arc(br).from), PSY.get_number(PSY.get_arc(br).to))
    circuits = Dict{Tuple{Int, Int}, Int}()      # branches between each pair of buses
    for br in branches
        pair = minmax(buses(br)...)
        circuits[pair] = get(circuits, pair, 0) + 1
    end
    area(bus) = PSY.get_name(PSY.get_area(bus))
    hourly = line_ratio === nothing ? String[] : names(line_ratio)
    kinds = ("rating", "interface", "areas", "hourly rating", "parallel")
    reasons = Dict(r => 0 for r in kinds)
    keep = Set{String}()
    PSY.with_units_base(sys, PSY.UnitSystem.NATURAL_UNITS) do
        for br in branches
            name = PSY.get_name(br)
            why = [PSY.get_rating(br) < 99000.0 ? "rating" : "",
                   name in in_interface ? "interface" : "",
                   area(PSY.get_arc(br).from) != area(PSY.get_arc(br).to) ? "areas" : "",
                   name in hourly ? "hourly rating" : "",
                   circuits[minmax(buses(br)...)] > 1 ? "parallel" : ""]
            filter!(!isempty, why)
            isempty(why) && continue
            push!(keep, name)
            foreach(r -> reasons[r] += 1, why)
        end
    end
    println("Monitored branches: $(length(keep)) of $(length(branches)) (" *
            join(["$(r) $(reasons[r])" for r in kinds], ", ") *
            "; a branch can have several reasons)")
    println("  Not monitored: " * join(sort([PSY.get_name(b) for b in branches if !(PSY.get_name(b) in keep)]), ", "))
    return keep
end

"""
    write_price_inputs(ptdf, sys, dir)

Write the inputs for nodal prices (scripts/nodal_prices.py) to `dir`: `ptdf.csv`, the PTDF of every branch (rows) for
every bus (columns: bus numbers), and `interface_branches.csv`, each interface's branches and directions.
"""
function write_price_inputs(ptdf, sys, dir)
    buses = sort(PSY.get_number.(PSY.get_components(PSY.ACBus, sys)))
    branches = vcat(collect(PSY.get_components(PSY.Line, sys)), collect(PSY.get_components(PSY.Transformer2W, sys)))
    df = DataFrame(branch=PSY.get_name.(branches))
    for b in buses
        df[!, string(b)] = [ptdf[PSY.get_name(br), b] for br in branches]
    end
    CSV.write(joinpath(dir, "ptdf.csv"), df)
    rows = DataFrame(interface=String[], branch=String[], direction=Float64[])
    for iface in PSY.get_components(PSY.TransmissionInterface, sys), (br, d) in PSY.get_direction_mapping(iface)
        push!(rows, (PSY.get_name(iface), br, Float64(d)))
    end
    CSV.write(joinpath(dir, "interface_branches.csv"), rows)
    return
end
