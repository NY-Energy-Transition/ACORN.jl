"""
    export_results_nc(results, variables, stage, path; attrib=[])

Write PowerSimulations' realized tables (variables, auxiliary variables, parameters, duals and expressions) to
`<path>/results.nc`, as docs/outputs.md describes. Each table in long form (DateTime, name, value) becomes one
(time x component) array named `<key>_<stage>`, with characters other than letters, digits and underscores replaced by
"_". Its components' names are the coordinate `<name>_component`, where `<name>` is the array's name; names that are
all integers (buses) sort as numbers. batch/pack_results.py gives the same names to the tables it packs from CSV. A
component missing in an hour is NaN. A table with no rows, or with columns other than DateTime, name and value, is
written as `<key>_<stage>.csv` instead. `attrib` sets the file's attributes. Returns the number of arrays written.
"""
function export_results_nc(results, variables, stage, path; attrib=Pair{String,Any}[])
    tables = Tuple{String,String,DataFrame}[]
    for (kind, cont) in (("variable", variables),
                         ("aux_variable", PSI.read_realized_aux_variables(results; RESULTS_WINDOW[]...)),
                         ("parameter", PSI.read_realized_parameters(results; RESULTS_WINDOW[]...)),
                         ("dual", PSI.read_realized_duals(results; RESULTS_WINDOW[]...)),
                         ("expression", PSI.read_realized_expressions(results; RESULTS_WINDOW[]...)))
        append!(tables, [(kind, string(key), df) for (key, df) in cont])
    end
    sort!(tables; by=t -> t[2])
    times = nothing
    written = 0
    NCDataset(joinpath(path, "results.nc"), "c"; attrib=attrib) do ds
        for (kind, key, df) in tables
            stem = "$(key)_$(stage)"
            if nrow(df) == 0 || names(df) != ["DateTime", "name", "value"]
                CSV.write(joinpath(path, "$(stem).csv"), df)
                continue
            end
            t = sort!(unique(df.DateTime))
            if times === nothing
                times = t
                defDim(ds, "time", length(times))
                units = "hours since " * Dates.format(first(times), "yyyy-mm-dd HH:MM:SS")
                tv = defVar(ds, "time", Int64, ("time",); attrib=["units" => units, "calendar" => "standard"])
                tv[:] = times
            elseif t != times
                error("$(stem) has different hours from the other tables")
            end
            components = unique(df.name)
            # names that are all numbers (buses) sort as numbers, as pandas sorts them after reading a CSV
            numeric = all(c -> tryparse(Int, string(c)) !== nothing, components)
            sort!(components; by=c -> numeric ? parse(Int, string(c)) : string(c))
            row = Dict(c => i for (i, c) in enumerate(components))
            col = Dict(h => j for (j, h) in enumerate(times))
            # NCDatasets reverses the dimension order, so this (component x time) array reads as (time x component)
            array = fill(NaN, length(components), length(times))
            seen = falses(size(array))
            for (h, c, v) in zip(df.DateTime, df.name, df.value)
                i, j = row[c], col[h]
                seen[i, j] && error("$(stem) has two values for $(c) at $(h)")
                seen[i, j] = true
                array[i, j] = v
            end
            name = replace(stem, r"[^A-Za-z0-9_]" => "_")
            haskey(ds, name) && error("two tables map to the array name $(name)")
            dim = "$(name)_component"
            defDim(ds, dim, length(components))
            defVar(ds, dim, string.(components), (dim,))
            defVar(ds, name, array, (dim, "time"); deflatelevel=4, shuffle=true,
                   attrib=["key" => key, "kind" => kind])
            written += 1
        end
    end
    return written
end


###############################################################################
# Network flows, ties, interfaces, zonal shedding, CO2 and curtailment (options this fork adds to sienna_ny)
###############################################################################

# kg CO2 per MMBtu, EPA GHG Emission Factors Hub (2025 Hub, January 2025), Table 1 (stationary combustion), rows
# "Natural Gas", "Distillate Fuel Oil No. 2", "Kerosene", "Residual Fuel Oil No. 6" and, for coal, "Mixed (Electric
# Power Sector)". Hydrogen emits no CO2. Renewable natural gas ("rng", hydrogen_fuel: "rng") emits no fossil CO2; its
# CO2 is biogenic (BIOGENIC_CO2_KG_PER_MMBTU). The Shed_ units are not in thermal_units, so they have no CO2 rows.
const CO2_KG_PER_MMBTU = Dict(
    "Natural Gas" => 53.06, "NG" => 53.06,
    "Fuel Oil 2" => 73.96, "Kerosene" => 75.20, "Fuel Oil 6" => 75.10,
    "Coal" => 95.52, "hydrogen" => 0.0, "rng" => 0.0,
)

# kg biogenic CO2 per MMBtu of renewable natural gas: 52.07, from 40 CFR 98 subpart C, table C-1, row "Biogas
# (captured methane)". Upgraded RNG is near-pure methane, which we assume this row fits better than pipeline natural
# gas's 53.06.
const BIOGENIC_CO2_KG_PER_MMBTU = Dict("rng" => 52.07)

# The fuel of the hydrogen units with each value of the option hydrogen_fuel
const HYDROGEN_FUELS = ("hydrogen", "rng")

"""
    unit_co2(fuel, mmbtu) -> (fossil=, biogenic=)

The fossil and the biogenic CO2 (t) of burning `mmbtu` MMBtu of `fuel`, from CO2_KG_PER_MMBTU and
BIOGENIC_CO2_KG_PER_MMBTU.
"""
unit_co2(fuel, mmbtu) = (fossil=mmbtu * CO2_KG_PER_MMBTU[fuel] / 1000,
                         biogenic=mmbtu * get(BIOGENIC_CO2_KG_PER_MMBTU, fuel, 0.0) / 1000)

# Fuel burned in an hour (MMBtu) by a unit with heat rate `heat_rate` (MMBtu/MWh) and no-load fuel `no_load` (MMBtu/h)
# producing `mw` MW; it burns the no-load fuel in every hour with output above 1e-6 MW
_fuel_mmbtu(heat_rate, no_load, mw) = heat_rate * mw + no_load * (mw > 1e-6)

# The hours the outputs cover, as the `start_time` and `len` keywords of PowerSimulations' readers of realized results:
# none (every realized hour) without overlap_days; with it, the year's hours or the window's (FULL_SIMULATION.jl)
const RESULTS_WINDOW = Ref{NamedTuple}(NamedTuple())

# With monitored_branches "limited", PowerSimulations builds the flows of the monitored branches only
# (monitored_branch_set in network_options.jl). FULL_SIMULATION.jl then sets this to (names, ptdf, base_power), with
# `names` the other branches' names by flow table ("PTDFBranchFlow__Line" => [...]), and _read_long adds their flows
# to those tables (_unmonitored_flows).
const UNMONITORED_BRANCHES = Ref{Any}(nothing)

# One realized result in long form, as _read_psi_long reads it. A branch flow table (PTDFBranchFlow__Line or
# __Transformer2W) also has the flows of the unmonitored branches, if any, with its rows ordered by branch name as
# PowerSimulations orders its branches, so that branch_flows.csv has its columns in the same order as with every
# branch monitored.
function _read_long(res, key)
    df = _read_psi_long(res, key)
    u = UNMONITORED_BRANCHES[]
    (u === nothing || isempty(get(u.names, key, String[]))) && return df
    extra = _unmonitored_flows(res, u.names[key], u.ptdf, u.base_power)
    all_flows = df === nothing ? extra : vcat(df, extra)
    return all_flows[sortperm(all_flows.name), :]       # a stable sort, which keeps each branch's hours in order
end

"""
    _unmonitored_flows(res, branches, ptdf, base_power)

The flows of `branches` (names), which the model did not build, in long form (DateTime, name, value; MW, positive from
the from-bus to the to-bus). PowerSimulations builds a branch's flow (PTDFBranchFlow) as the sum over the buses of
its PTDF row times the bus's ActivePowerBalance expression, the bus's net injection; this is the same sum over the
stored injections (ActivePowerBalance__ACBus, in per unit of `base_power`).
"""
function _unmonitored_flows(res, branches, ptdf, base_power)
    balance = _read_psi_long(res, "ActivePowerBalance__ACBus")
    balance === nothing && error("the results have no ActivePowerBalance__ACBus, from which the flows of the " *
                                 "unmonitored branches are computed")
    wide = sort!(DataFrames.unstack(balance, :DateTime, :name, :value), :DateTime)
    buses = names(wide, DataFrames.Not(:DateTime))
    injection = Matrix{Float64}(wide[!, buses])                            # hours x buses
    rows = [ptdf[b, parse(Int, n)] for b in branches, n in buses]          # branches x buses
    flows = injection * transpose(rows) .* base_power                      # hours x branches
    return DataFrame(DateTime=repeat(wide.DateTime; outer=length(branches)),
                     name=repeat(branches; inner=nrow(wide)), value=vec(flows))
end

"""
    check_unmonitored_flows(res, ptdf, base_power; tol=1e-6)

Compute the flows of the monitored branches as `_unmonitored_flows` computes the others', and compare them with the
flows the model built (PTDFBranchFlow), apart from merged parallel circuits, which have no PTDF row of their own.
Prints the largest difference, warns if it is above `tol` MW, and returns it.
"""
function check_unmonitored_flows(res, ptdf, base_power; tol=1e-6)
    built = vcat(filter(!isnothing, [_read_psi_long(res, "PTDFBranchFlow__Line"),
                                     _read_psi_long(res, "PTDFBranchFlow__Transformer2W")])...)
    built = filter(r -> !endswith(r.name, "double_circuit"), built)
    names_built = unique(built.name)
    computed = _unmonitored_flows(res, names_built, ptdf, base_power)
    both = DataFrames.innerjoin(built, computed; on=[:DateTime, :name], makeunique=true)
    nrow(both) == nrow(built) || error("the flows computed from the injections miss hours of the built flows")
    gap = maximum(abs.(both.value .- both.value_1); init=0.0)
    println("Unmonitored branch flows from the PTDF and the buses' injections: on the $(length(names_built)) " *
            "monitored branches, the same computation is within $(round(gap; sigdigits=3)) MW of the built flows")
    gap > tol && @warn "The flows computed from the PTDF differ from the model's by up to " *
                       "$(round(gap; sigdigits=3)) MW on the monitored branches; the unmonitored branches' flows in " *
                       "branch_flows.csv may be off by as much"
    return gap
end

# One realized result (a variable, expression, auxiliary variable, parameter or dual) in long form (DateTime, name,
# value), or nothing if the model did not produce it. A result indexed by time only (an interface slack) takes the
# last part of its key, the interface's name.
function _read_psi_long(res, key)
    if key in PSI.list_variable_names(res)
        df = PSI.read_realized_variable(res, key; RESULTS_WINDOW[]...)
    elseif key in PSI.list_expression_names(res)
        df = PSI.read_realized_expression(res, key; RESULTS_WINDOW[]...)
    elseif key in PSI.list_aux_variable_names(res)
        df = PSI.read_realized_aux_variable(res, key; RESULTS_WINDOW[]...)
    elseif key in PSI.list_parameter_names(res)
        df = PSI.read_realized_parameter(res, key; RESULTS_WINDOW[]...)
    elseif key in PSI.list_dual_names(res)
        df = PSI.read_realized_dual(res, key; RESULTS_WINDOW[]...)
    else
        return nothing
    end
    if !("name" in names(df))
        df[!, :name] .= last(split(key, "__"))
    end
    df[!, :name] = string.(df[!, :name])
    return df[!, [:DateTime, :name, :value]]
end

# The row of hour `t` in the model's series (MODEL_HOURS): the inputs that the outputs read hour by hour, such as the
# rating ratios and the available hydro energy, run over the model's hours, overlap included
_hour_index(t) = Dates.value(Hour(t - first(model_hours()))) + 1

# Longest run of consecutive true values.
function _longest_run(x)
    best, run = 0, 0
    for v in x
        run = v ? run + 1 : 0
        best = max(best, run)
    end
    return best
end

function _summary_row(label, mw)
    on = mw .> 1e-3
    return (zone=label, unserved_mwh=sum(mw), hours=count(on), peak_mw=isempty(mw) ? 0.0 : maximum(mw),
            longest_run_h=_longest_run(on))
end

"""
    export_network_flows(res, sys, path; kwargs...)

Write the network, shedding and CO2 outputs for the simulated hours (MW unless stated):
- `branches.csv`: every Line and Transformer2W with its buses, zones/areas, static rating, whether it has an hourly
  rating, and hours at its limit;
- `branch_flows.csv`: hourly flow on every branch, positive from its from-bus to its to-bus; with monitored_branches
  "limited", the flows of the branches the model did not build come from the PTDF and the buses' injections
  (`_unmonitored_flows`);
- `zone_flows.csv`: hourly net flow between each pair of zones/areas joined by a branch or, with neighbors "nodes", a
  link (NY zones and the ISONE, IESO, PJM_East and PJM_Rest areas), positive from the first-named to the second,
  summed over the branches and links between them;
- `ties.csv`: hourly import and export per Source with its zone and caps (for a Source with a schedule, the
  schedule's import and export);
- `interfaces.csv`: hourly flow, limits and slack per TransmissionInterface (with neighbors "nodes", tie_limits
  "hourly" and neighbor_tie_caps "hourly", the Ties_* interfaces hold the ties to ISO-NE, PJM and IESO within their
  hourly caps; with the external buses, IF_14 is the interface between PJM_East and PJM_Rest). flow_mw is the
  directed sum of the interface's branch flows; slack_down_mw is its flow above ub_mw and slack_up_mw its flow below
  lb_mw;
- `unserved_by_zone.csv`: hourly load shed per NY load zone (sum of its Shed_<bus> units), then, with neighbors
  "nodes", per neighbor region (ISONE, PJM_East, PJM_Rest, IESO), and the PTDF reference-bus slack (unserved:
  SystemBalanceSlackUp; excess: SystemBalanceSlackDown), kept apart from the zones;
- `unserved_by_bus.csv`: hourly MW of each Shed_<bus> unit with its bus and zone, rows with shedding only;
- `unserved_summary.csv`: per NY zone and for the reference-bus slack, MWh, hours, peak MW and longest run of hours;
  `unserved_summary_neighbors.csv` (neighbors "nodes" only): the same per neighbor region;
- `co2_by_unit.csv`: generation (MWh), fuel (MMBtu), fossil CO2 and biogenic CO2 (t) per fossil or hydrogen unit;
- `co2_hourly_by_zone.csv`: hourly fossil CO2 (t) per zone.

Keywords: `interface_ratio`, `line_ratio` (hourly rating ratios, as attached), `tie_caps` (hourly MW import/export
caps), `tie_static` (source, import_mw, export_mw: the caps ties.csv shows when `tie_caps` is nothing), `shed_units`
(from add_shed_units!), `load_zones` (NY zones with load), `thermal_units` (unit, zone, fuel, heat_rate, no_load;
MMBtu/MWh and MMBtu/h), `neighbor_regions` (with neighbors "nodes", the regions with load at external buses),
`interface_bounds` (name => (lb, ub), hourly MW limits of the interfaces whose limits are not their static limits times
`interface_ratio`, from add_tie_caps!), `schedules` (hourly MW schedules of the scheduled Sources, one column each,
from attach_source_schedules!).
"""
function export_network_flows(res, sys, path; interface_ratio=nothing, line_ratio=nothing, tie_caps=nothing,
                              tie_static=nothing, shed_units=nothing, load_zones=String[], thermal_units=nothing,
                              neighbor_regions=String[], interface_bounds=Dict(), schedules=nothing)
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    zone_of_bus = Dict(PSY.get_number(b) => PSY.get_name(PSY.get_area(b)) for b in PSY.get_components(PSY.ACBus, sys))

    # --- branches and flows ---
    flows_long = vcat(filter(!isnothing, [_read_long(res, "PTDFBranchFlow__Line"),
                                          _read_long(res, "PTDFBranchFlow__Transformer2W")])...)
    flows = DataFrames.unstack(flows_long, :DateTime, :name, :value)
    sort!(flows, :DateTime)
    times = flows.DateTime
    hours = _hour_index.(times)
    pos = Dict(t => i for (i, t) in enumerate(times))
    CSV.write(joinpath(path, "branch_flows.csv"), flows)

    rows = []
    for T in (PSY.Line, PSY.Transformer2W), br in PSY.get_components(T, sys)
        name = PSY.get_name(br)
        arc = PSY.get_arc(br)
        f, t = PSY.get_number(arc.from), PSY.get_number(arc.to)
        # a branch whose flow a BR_ interface limits is built unrated (branch_rating_interfaces)
        rating = get(BRANCH_RATINGS, name, PSY.get_rating(br))
        unlimited = rating >= 99998.0
        hourly = line_ratio !== nothing && name in names(line_ratio)
        at_limit = 0
        if !unlimited && name in names(flows)
            limit = rating .* (hourly ? Float64.(line_ratio[hours, name]) : ones(length(hours)))
            at_limit = count(abs.(flows[!, name]) .>= 0.999 .* limit)
        end
        push!(rows, (branch=name, kind=string(nameof(T)), from_bus=f, to_bus=t, from_zone=zone_of_bus[f],
                     to_zone=zone_of_bus[t], rating_mw=unlimited ? missing : rating, hourly_rating=hourly,
                     hours_at_limit=at_limit))
    end
    branches = DataFrame(rows)
    CSV.write(joinpath(path, "branches.csv"), branches)

    zf = DataFrame(DateTime=times)
    for r in eachrow(branches)
        r.from_zone == r.to_zone && continue
        # PowerNetworkMatrices merges parallel circuits a-b and a-b~2 into one flow, "a-bdouble_circuit", counted once
        flow_col = r.branch in names(flows) ? r.branch : r.branch * "double_circuit"
        flow_col in names(flows) || continue
        a, b = sort([r.from_zone, r.to_zone])
        col = "$(a)->$(b)"
        sign = r.from_zone == a ? 1.0 : -1.0
        zf[!, col] = (col in names(zf) ? zf[!, col] : zeros(nrow(zf))) .+ sign .* flows[!, flow_col]
    end
    # Links (built only with neighbors "nodes"), positive from their from-bus to their to-bus
    link_long = _read_long(res, "FlowActivePowerVariable__TwoTerminalGenericHVDCLine")
    if link_long !== nothing
        link_col = Dict{String, Tuple{String, Float64}}()
        for l in PSY.get_components(PSY.TwoTerminalGenericHVDCLine, sys)
            arc = PSY.get_arc(l)
            fz, tz = zone_of_bus[PSY.get_number(arc.from)], zone_of_bus[PSY.get_number(arc.to)]
            fz == tz && continue
            a, b = sort([fz, tz])
            link_col[PSY.get_name(l)] = ("$(a)->$(b)", fz == a ? 1.0 : -1.0)
        end
        for r in eachrow(link_long)
            (haskey(link_col, r.name) && haskey(pos, r.DateTime)) || continue
            col, sign = link_col[r.name]
            col in names(zf) || (zf[!, col] = zeros(nrow(zf)))
            zf[pos[r.DateTime], col] += sign * r.value
        end
    end
    CSV.write(joinpath(path, "zone_flows.csv"), zf[!, vcat(["DateTime"], sort(setdiff(names(zf), ["DateTime"])))])

    # --- ties ---
    p_out = _read_long(res, "ActivePowerOutVariable__Source")
    p_in = _read_long(res, "ActivePowerInVariable__Source")
    if p_out !== nothing && p_in !== nothing
        ties = DataFrames.innerjoin(DataFrames.rename(p_out, :value => :import_mw), DataFrames.rename(p_in, :value => :export_mw),
                         on=[:DateTime, :name])
        DataFrames.rename!(ties, :name => :source)
        src = Dict(PSY.get_name(s) => s for s in PSY.get_components(PSY.Source, sys))
        ties.bus = [PSY.get_number(PSY.get_bus(src[s])) for s in ties.source]
        ties.zone = [zone_of_bus[b] for b in ties.bus]
        h = _hour_index.(ties.DateTime)
        st = Dict(r.source => r for r in eachrow(tie_static))
        scheduled(s) = schedules !== nothing && s in names(schedules)
        cap(i, s, dir) = scheduled(s) ? max((dir == "import" ? 1 : -1) * Float64(schedules[i, s]), 0.0) :
                         tie_caps === nothing ? Float64(getproperty(st[s], Symbol("$(dir)_mw"))) :
                         Float64(tie_caps[i, "$(s)_$(dir)"])
        ties.import_cap_mw = [cap(i, s, "import") for (i, s) in zip(h, ties.source)]
        ties.export_cap_mw = [cap(i, s, "export") for (i, s) in zip(h, ties.source)]
        sort!(ties, [:source, :DateTime])
        CSV.write(joinpath(path, "ties.csv"), ties[!, [:DateTime, :source, :bus, :zone, :import_mw, :export_mw,
                                                       :import_cap_mw, :export_cap_mw]])
    end

    # --- interfaces ---
    ifl = _read_long(res, "InterfaceTotalFlow__TransmissionInterface")
    if ifl !== nothing
        DataFrames.rename!(ifl, :name => :interface, :value => :flow_mw)
        slack = Dict{Tuple{Symbol, String, DateTime}, Float64}()
        for key in PSI.list_variable_names(res), (kind, dir) in (("InterfaceFlowSlackUp", :up), ("InterfaceFlowSlackDown", :dn))
            prefix = kind * "__TransmissionInterface__"
            startswith(key, prefix) || continue
            # one table per interface, named after it; its rows are named after the table, not the interface
            n = key[(length(prefix) + 1):end]
            for r in eachrow(_read_long(res, key))
                slack[(dir, n, r.DateTime)] = r.value
            end
        end
        h = _hour_index.(ifl.DateTime)
        ifc = Dict(PSY.get_name(i) => i for i in PSY.get_components(PSY.TransmissionInterface, sys))
        ratio(i, n) = (interface_ratio !== nothing && n in names(interface_ratio)) ? interface_ratio[i, n] : 1.0
        limit(i, n, k) = haskey(interface_bounds, n) ? interface_bounds[n][k][i] :
                         getproperty(PSY.get_active_power_flow_limits(ifc[n]), k == :lb ? :min : :max) * ratio(i, n)
        ifl.lb_mw = [limit(i, n, :lb) for (i, n) in zip(h, ifl.interface)]
        ifl.ub_mw = [limit(i, n, :ub) for (i, n) in zip(h, ifl.interface)]
        ifl.slack_up_mw = [get(slack, (:up, n, t), 0.0) for (n, t) in zip(ifl.interface, ifl.DateTime)]
        ifl.slack_down_mw = [get(slack, (:dn, n, t), 0.0) for (n, t) in zip(ifl.interface, ifl.DateTime)]
        # PowerSimulations' InterfaceTotalFlow adds the up slack to the branch flows and subtracts the down slack
        # (PowerSimulations 0.33.5, services_models/transmission_interface.jl); flow_mw is the branch flows alone
        ifl.flow_mw .= ifl.flow_mw .- ifl.slack_up_mw .+ ifl.slack_down_mw
        # "branch" for a BR_<branch> interface, which limits one branch's flow to its rating; "interface" for the others
        ifl.kind = [is_branch_rating(n) ? "branch" : "interface" for n in ifl.interface]
        sort!(ifl, [:interface, :DateTime])
        CSV.write(joinpath(path, "interfaces.csv"), ifl)
    end

    # --- zonal shedding and reference-bus slack ---
    thermal = _read_long(res, "ActivePowerVariable__ThermalStandard")
    byzone = DataFrame(DateTime=times)
    for z in vcat(sort(unique(string.(load_zones))), sort(string.(neighbor_regions)))
        byzone[!, z] = zeros(length(times))
    end
    bybus = DataFrame(DateTime=DateTime[], unit=String[], bus=Int[], zone=String[], shed_mw=Float64[])
    if shed_units !== nothing && thermal !== nothing
        unit_info = Dict(r.unit => r for r in eachrow(shed_units))
        for r in eachrow(thermal)
            haskey(unit_info, r.name) || continue
            u = unit_info[r.name]
            z = string(u.zone)
            z in names(byzone) || (byzone[!, z] = zeros(length(times)))
            byzone[pos[r.DateTime], z] += r.value
            r.value > 1e-6 && push!(bybus, (r.DateTime, r.name, u.bus, z, r.value))
        end
    end
    for (key, col) in (("SystemBalanceSlackUp__System", "reference_bus_unserved_mw"),
                       ("SystemBalanceSlackDown__System", "reference_bus_excess_mw"))
        byzone[!, col] = zeros(length(times))
        s = _read_long(res, key)
        s === nothing && continue
        for r in eachrow(DataFrames.combine(DataFrames.groupby(s, :DateTime), :value => sum => :value))
            haskey(pos, r.DateTime) && (byzone[pos[r.DateTime], col] = r.value)
        end
    end
    CSV.write(joinpath(path, "unserved_by_zone.csv"), byzone)
    sort!(bybus, [:unit, :DateTime])
    CSV.write(joinpath(path, "unserved_by_bus.csv"), bybus)
    # New York's summary leaves out the neighbor regions (batch/job.py and batch/collect.py add up its rows)
    summary = DataFrame([_summary_row(c, byzone[!, c]) for c in names(byzone)
                         if c != "DateTime" && !(c in neighbor_regions)])
    CSV.write(joinpath(path, "unserved_summary.csv"), summary)
    if !isempty(neighbor_regions)
        CSV.write(joinpath(path, "unserved_summary_neighbors.csv"),
                  DataFrame([_summary_row(c, byzone[!, c]) for c in sort(string.(neighbor_regions))]))
    end

    # --- CO2 ---
    co2_unit = DataFrame(unit=String[], zone=String[], fuel=String[], generation_mwh=Float64[], fuel_mmbtu=Float64[],
                         co2_t=Float64[], co2_biogenic_t=Float64[])
    co2_zone = DataFrame(DateTime=times)
    if thermal_units !== nothing && thermal !== nothing && nrow(thermal_units) > 0
        info = Dict(r.unit => r for r in eachrow(thermal_units))
        gen = filter(r -> haskey(info, r.name), thermal)
        for g in DataFrames.groupby(gen, :name)
            u = info[first(g.name)]
            haskey(CO2_KG_PER_MMBTU, u.fuel) || error("no CO2 factor for fuel $(u.fuel) ($(u.unit))")
            fuel = _fuel_mmbtu.(u.heat_rate, u.no_load, g.value)
            emitted = unit_co2.(u.fuel, fuel)
            co2 = getproperty.(emitted, :fossil)
            push!(co2_unit, (u.unit, string(u.zone), u.fuel, sum(g.value), sum(fuel), sum(co2),
                             sum(getproperty.(emitted, :biogenic))))
            z = string(u.zone)
            z in names(co2_zone) || (co2_zone[!, z] = zeros(length(times)))
            for (t, c) in zip(g.DateTime, co2)
                co2_zone[pos[t], z] += c
            end
        end
    end
    CSV.write(joinpath(path, "co2_by_unit.csv"), sort!(co2_unit, :unit))
    CSV.write(joinpath(path, "co2_hourly_by_zone.csv"), co2_zone)

    not_zones = vcat(["DateTime", "reference_bus_unserved_mw", "reference_bus_excess_mw"], neighbor_regions)
    zone_cols = [c for c in names(byzone) if !(c in not_zones)]
    shed_total = sum((sum(byzone[!, c]) for c in zone_cols); init=0.0)
    neighbor_shed = isempty(neighbor_regions) ? "" : "; neighbor shedding " *
        join(["$(c) $(round(sum(byzone[!, c]); digits=1)) MWh" for c in sort(neighbor_regions)], ", ")
    println("Network outputs in $(path): $(nrow(branches)) branches, $(ncol(zf) - 1) zone pairs; zonal shedding " *
            "$(round(shed_total; digits=1)) MWh; reference-bus unserved " *
            "$(round(sum(byzone.reference_bus_unserved_mw); digits=1)) MWh; fossil CO2 " *
            "$(round(sum(co2_unit.co2_t); digits=1)) t, biogenic CO2 " *
            "$(round(sum(co2_unit.co2_biogenic_t); digits=1)) t" * neighbor_shed)
    return
end

# Hourly available, dispatched and curtailed MW (DateTime, name, available_mw, dispatched_mw, curtailed_mw) of the
# units named in `units` that the model can curtail, as export_curtailment describes: wind, utility-scale solar and
# run-of-river hydro, and large hydro on energy periods (HydroTurbine).
function _curtailment_hourly(res, units; hydro_available, base_power)
    none = DataFrame(DateTime=DateTime[], name=String[], available_mw=Float64[], dispatched_mw=Float64[])
    parts = [(_read_long(res, "ActivePowerTimeSeriesParameter__$(T)"), _read_long(res, "ActivePowerVariable__$(T)"))
             for T in ("RenewableDispatch", "HydroDispatch")]
    d = reduce(vcat, [DataFrames.innerjoin(DataFrames.rename(a, :value => :available_mw),
                                           DataFrames.rename(v, :value => :dispatched_mw), on=[:DateTime, :name])
                      for (a, v) in parts if a !== nothing && v !== nothing]; init=none)
    d = filter(r -> r.name in units, d)
    d.curtailed_mw = max.(d.available_mw .- d.dispatched_mw, 0.0)
    turbine = _read_long(res, "ActivePowerVariable__HydroTurbine")
    if turbine !== nothing
        spill = DataFrames.rename(_read_long(res, "WaterSpillageVariable__HydroReservoir"), :value => :curtailed_mw)
        spill.curtailed_mw .*= base_power
        h = DataFrames.innerjoin(DataFrames.rename(turbine, :value => :dispatched_mw), spill, on=[:DateTime, :name])
        h.available_mw = [hydro_available[n][_hour_index(t)] for (t, n) in zip(h.DateTime, h.name)]
        d = vcat(d, filter(r -> r.name in units, h); cols=:union)
    end
    return d
end

_curtail_totals(g) = DataFrames.combine(g, :available_mw => sum => :available_mwh, :dispatched_mw => sum => :dispatched_mwh,
                                        :curtailed_mw => sum => :curtailed_mwh,
                                        :curtailed_mw => (x -> count(>(1e-3), x)) => :hours_curtailed)

"""
    export_curtailment(res, path; renewable_units, behind_meter=nothing)

Write the curtailment files for the simulated hours. Curtailment is available energy that the model did not use.

Wind, utility-scale solar (RenewableDispatch) and large hydro (HydroDispatch, run of river) are available up to the
hourly capacity factor times Pmax (PSI's ActivePowerTimeSeriesParameter); their curtailment is that minus their
dispatch. Distributed solar and small hydro are not dispatched: FULL_SIMULATION.jl subtracts them from the bus loads
before the optimization. In hours when they exceed a zone's gross load, every bus load in the zone is clamped at 0
and the excess is lost. `behind_meter` maps each zone to two hourly MW vectors, `available` (the zone's distributed
solar and small hydro) and `dropped` (the part lost to the clamp); the rows built from it have type "behind_meter",
with dispatched = available - dropped. A large hydro unit on energy periods (a HydroTurbine; `hydro_available` maps
its name to its hourly MW share of its periods' energy) has that share as its available energy, and its curtailment
is what its reservoir spills (`base_power` converts the spill from per unit), at the end of each period. Its reservoir
moves energy between hours, so hour by hour available - dispatched differs from the curtailment by the change in the
reservoir's level; over a period they agree.

- `curtailment_by_unit.csv`: per unit, type, zone, bus, Pmax (MW), available, dispatched and curtailed MWh, hours with
  curtailment and the curtailed share of available energy;
- `curtailment_hourly.csv`: hourly available, dispatched and curtailed MW per zone and type (wind, solar_upv, hydro,
  behind_meter);
- `curtailment_summary.csv`: per zone and type, totals of `curtailment_hourly.csv` (including behind_meter);
  `hours_curtailed` counts the hours in which more than 0.001 MW of that type was curtailed in the zone.

`renewable_units`: unit, type, zone, bus, pmax_mw for the wind, utility-scale solar and large hydro units.
"""
function export_curtailment(res, path; renewable_units, behind_meter=nothing,
                            hydro_available=Dict{String, Vector{Float64}}(), base_power=100.0)
    info = Dict(r.unit => r for r in eachrow(renewable_units))
    d = _curtailment_hourly(res, keys(info); hydro_available=hydro_available, base_power=base_power)
    d.type = [info[n].type for n in d.name]
    d.zone = [info[n].zone for n in d.name]

    by_unit = DataFrames.innerjoin(renewable_units,
                                   DataFrames.rename(_curtail_totals(DataFrames.groupby(d, :name)), :name => :unit), on=:unit)
    by_unit.curtailed_share = by_unit.curtailed_mwh ./ max.(by_unit.available_mwh, 1e-9)
    CSV.write(joinpath(path, "curtailment_by_unit.csv"), sort!(by_unit, [:type, :unit]))

    hourly = DataFrames.combine(DataFrames.groupby(d, [:DateTime, :zone, :type]), :available_mw => sum => :available_mw,
                                :dispatched_mw => sum => :dispatched_mw, :curtailed_mw => sum => :curtailed_mw)
    if behind_meter !== nothing
        for (z, bm) in behind_meter, t in sort(unique(d.DateTime))
            i = _hour_index(t)
            push!(hourly, (t, string(z), "behind_meter", bm.available[i], bm.available[i] - bm.dropped[i], bm.dropped[i]))
        end
    end
    sort!(hourly, [:type, :zone, :DateTime])
    CSV.write(joinpath(path, "curtailment_hourly.csv"), hourly)
    summary = _curtail_totals(DataFrames.groupby(hourly, [:zone, :type]))
    summary.curtailed_share = summary.curtailed_mwh ./ max.(summary.available_mwh, 1e-9)
    CSV.write(joinpath(path, "curtailment_summary.csv"), sort!(summary, [:type, :zone]))

    by_type = _curtail_totals(DataFrames.groupby(hourly, :type))
    println("Curtailment (MWh curtailed of available): " *
            join(["$(r.type) $(round(r.curtailed_mwh; digits=1)) of $(round(r.available_mwh; digits=1))"
                  for r in eachrow(by_type)], "; "))
    return
end
