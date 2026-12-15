# The "neighbors": "nodes" option (docs/neighbors.md): ISO-NE, PJM and IESO as load and generators on their external
# buses instead of Sources on New York's buses. Hydro-Québec stays a Source.
#
# Inputs, in <RUN_DIR>/config/neighbors/:
#   loads.csv             region, bus_id, share (each region's shares sum to 1)
#   monthly_factors.csv   month, factor (12 rows)
#   thermal_config.csv    the columns of config/gen/thermal_config.csv, plus region and fuel_price_column (a column of
#                         the run's fuel price file, or empty for a unit with a constant marginal cost of COST_1 $/MWh,
#                         such as nuclear and hydrogen-fired units)
#   renewable_config.csv  the columns of config/gen/wind_config.csv, plus region and kind ("wind" or "solar")
#   hydro_config.csv      the columns of config/gen/hydro_config.csv, plus region
#   storage_config.csv    (optional) the columns of config/gen/storage_config.csv, plus region
# and in TIMESERIES_DIR: neighbor_load_<year>.csv (datetime, then one MW column per region, at the 2019 level), and
# neighbor_wind_<year>.csv, neighbor_solar_<year>.csv and neighbor_hydro_<year>.csv (capacity factors, one column per
# Name). A capacity-factor file is read only when its table has units.

const NEIGHBOR_REGIONS = ("ISONE", "PJM", "IESO")

function _neighbor_table(dir, file, cols; required=true)
    path = joinpath(dir, file)
    if !isfile(path)
        required && error("neighbors \"nodes\": missing input $path")
        return nothing
    end
    df = CSV.read(path, DataFrame)
    absent = setdiff(cols, names(df))
    isempty(absent) || error("$path has no columns $(absent)")
    return df
end

# Check that each row's region is a neighbor and that its bus lies in that region (the bus's zone in bus_config.csv).
function _check_regions(df, file, bus_zone_cfg)
    for r in eachrow(df)
        region = string(r.region)
        region in NEIGHBOR_REGIONS || error("$file: region $region is not one of $(NEIGHBOR_REGIONS)")
        b = Int(r.bus_id)
        haskey(bus_zone_cfg, b) || error("$file: bus $b is not in bus_config.csv")
        bus_zone_cfg[b] == region ||
            error("$file: bus $b is in zone $(bus_zone_cfg[b]) of bus_config.csv, not in region $region")
    end
    return
end

_bus(sys, b) = first(PSY.get_components(x -> PSY.get_number(x) == b, PSY.ACBus, sys))

function _cf_series(series_dir, kind, year, unit_names)
    isempty(unit_names) && return nothing
    path = joinpath(series_dir, "neighbor_$(kind)_$(year).csv")
    df = read_hourly_csv(path)
    absent = setdiff(string.(unit_names), names(df))
    isempty(absent) || error("$path has no columns for $(absent)")
    for n in string.(unit_names)
        col = df[!, n]
        all(x -> !ismissing(x) && isfinite(x) && x >= 0, col) ||
            error("$path, column $n: missing, non-finite or negative capacity factors")
        maximum(col) > 1 && @warn "$path, column $n: capacity factors up to $(maximum(col)), above 1"
    end
    return df
end

"""
    build_neighbors!(sys, dir, series_dir, year, fuelcost, df_bus; fuel_mapping, pm_mapping, renewable_cost,
                     storage_cost)

Add the neighbors' load, thermal, wind, solar, hydro and storage units to `sys` from the tables in `dir`
(`config/neighbors`) and the series in `series_dir`. Each bus of `loads.csv` gets a StandardLoad `load_<bus>`: its
region's series times the bus's share times the factor of the hour's month in `monthly_factors.csv` (the month of the
hour's 2019 timestamp). A thermal unit's fuel is priced at the column `fuel_price_column` of the hourly fuel price
table `fuelcost`; a unit whose `fuel_price_column` is empty costs COST_1 \$/MWh. Wind and solar units take
`renewable_cost` and storage units `storage_cost`, New York's operating costs; otherwise thermal, wind, solar and
storage units are built as New York's are. Every hydro unit is a
dispatchable run-of-river unit, as New York's large hydro, whatever its `is_small`.

Returns `(bus_load, bus_zone, units, regions)`: each neighbor bus's hourly load (MW) and region, a table of the units
(unit, region, technology, bus, pmax_mw) and the regions in `loads.csv`.
"""
function build_neighbors!(sys, dir, series_dir, year, fuelcost, df_bus; fuel_mapping, pm_mapping, renewable_cost,
                          storage_cost)
    bus_zone_cfg = Dict(Int(r.busIdx) => string(r.zone) for r in eachrow(df_bus))

    # --- load ---
    loads = _neighbor_table(dir, "loads.csv", ["region", "bus_id", "share"])
    _check_regions(loads, "loads.csv", bus_zone_cfg)
    allunique(loads.bus_id) || error("loads.csv lists a bus more than once")
    regions = sort(unique(string.(loads.region)))
    for g in DataFrames.groupby(loads, :region)
        all(>=(0), Float64.(g.share)) || error("loads.csv: a share of $(first(g.region)) is negative")
        s = sum(Float64.(g.share))
        abs(s - 1.0) < 1e-6 || error("loads.csv: the shares of $(first(g.region)) sum to $s, not 1")
    end
    mf = _neighbor_table(dir, "monthly_factors.csv", ["month", "factor"])
    sort(Int.(mf.month)) == collect(1:12) || error("monthly_factors.csv must have one row for each month 1 to 12")
    factor = Dict(Int(r.month) => Float64(r.factor) for r in eachrow(mf))
    all(>(0), values(factor)) || error("monthly_factors.csv: the factors must be positive")
    hourly_factor = [factor[Dates.month(t)] for t in TIMESTAMPS_2019]

    load_path = joinpath(series_dir, "neighbor_load_$(year).csv")
    region_load = read_hourly_csv(load_path)
    absent = setdiff(regions, names(region_load))
    isempty(absent) || error("$load_path has no columns for $(absent)")
    bus_load = Dict{Int, Vector{Float64}}()
    bus_zone = Dict{Int, String}()
    for r in eachrow(loads)
        b, region = Int(r.bus_id), string(r.region)
        series = Float64.(region_load[!, region])
        all(>=(0), series) || error("$load_path: negative load in $region")
        bus_load[b] = series .* Float64(r.share) .* hourly_factor
        bus_zone[b] = region
    end
    for b in sort(collect(keys(bus_load)))
        _build_load(sys, _bus(sys, b), "load_$(b)", bus_load[b])
    end

    units = DataFrame(unit=String[], region=String[], technology=String[], bus=Int[], pmax_mw=Float64[])

    # --- thermal ---
    # A row with a fuel_price_column burns fuel at that column's price times its heat rate. A row without one (nuclear
    # and hydrogen-fired units, which the fuel price file does not price) has a constant marginal cost, COST_1 $/MWh.
    th = _neighbor_table(dir, "thermal_config.csv",
        ["Name", "bus_id", "UnitType", "FuelType", "Pmax", "Pmin", "maxRamp10", "HeatRateLM_1", "HeatRateLM_0",
         "COST_1", "region", "fuel_price_column"])
    _check_regions(th, "thermal_config.csv", bus_zone_cfg)
    n_constant = 0
    for gen in eachrow(th)
        name, fueltype = string(gen.Name), string(gen.FuelType)
        bus = _bus(sys, Int(gen.bus_id))
        pm = get(pm_mapping, gen.UnitType, PrimeMovers.ST)
        ramp_rate = ismissing(gen.maxRamp10) ? Float64(gen.Pmax) : Float64(gen.maxRamp10) / 10.0   # MW/min
        pmin = ismissing(gen.Pmin) ? 0.0 : Float64(gen.Pmin)
        col = ismissing(gen.fuel_price_column) ? "" : strip(string(gen.fuel_price_column))
        if isempty(col)
            ismissing(gen.COST_1) && error("thermal_config.csv: $name has neither a fuel_price_column nor a COST_1")
            fuel = lowercase(fueltype) == "nuclear" ? ThermalFuels.NUCLEAR :
                   get(fuel_mapping, fueltype, ThermalFuels.OTHER)
            op_cost = ThermalGenerationCost(;
                variable=FuelCurve(; value_curve=LinearCurve(Float64(gen.COST_1)), fuel_cost=1.0),
                fixed=0.0, start_up=0.0, shut_down=0.0)
            _add_nuclear(sys, bus; name=name, fuel=fuel, cost=op_cost, pmin=pmin, pmax=Float64(gen.Pmax),
                         ramp_rate=ramp_rate, pm=pm)
            n_constant += 1
        else
            col in names(fuelcost) ||
                error("thermal_config.csv: fuel_price_column $col of $name is not a column of the fuel price file")
            haskey(fuel_mapping, fueltype) ||
                @warn "thermal_config.csv: $name has FuelType $fueltype, not one of " *
                      "$(sort(collect(keys(fuel_mapping)))); its fuel is recorded as OTHER (its cost uses $col)"
            _add_thermal(sys, bus;
                name=name, fuel=get(fuel_mapping, fueltype, ThermalFuels.OTHER),
                heat_rate=LinearCurve(Float64(gen.HeatRateLM_1), Float64(gen.HeatRateLM_0)),
                fuel_cost_ts=Float64.(fuelcost[!, col]), pmin=pmin, pmax=Float64(gen.Pmax),
                ramp_rate=ramp_rate, pm=pm)
        end
        push!(units, (name, string(gen.region), "thermal", Int(gen.bus_id), Float64(gen.Pmax)))
    end
    println("  Neighbor thermal: $(nrow(th)) units, $(n_constant) of them at a constant marginal cost (COST_1)")

    # --- wind and solar ---
    ren = _neighbor_table(dir, "renewable_config.csv", ["Name", "bus_id", "Pmax", "region", "kind"])
    _check_regions(ren, "renewable_config.csv", bus_zone_cfg)
    all(k -> k in ("wind", "solar"), string.(ren.kind)) || error("renewable_config.csv: kind must be wind or solar")
    for kind in ("wind", "solar")
        rows = filter(r -> string(r.kind) == kind, ren)
        cf = _cf_series(series_dir, kind, year, rows.Name)
        add_unit! = kind == "wind" ? _add_wind : _add_upv
        for gen in eachrow(rows)
            add_unit!(sys, _bus(sys, Int(gen.bus_id)), string(gen.Name), Float64(gen.Pmax), renewable_cost,
                      Float64.(cf[!, string(gen.Name)]))
            push!(units, (string(gen.Name), string(gen.region), kind, Int(gen.bus_id), Float64(gen.Pmax)))
        end
    end

    # --- hydro ---
    hy = _neighbor_table(dir, "hydro_config.csv", ["Name", "bus_id", "Pmax", "region"])
    _check_regions(hy, "hydro_config.csv", bus_zone_cfg)
    cf = _cf_series(series_dir, "hydro", year, hy.Name)
    for h in eachrow(hy)
        op_cost = HydroGenerationCost(; variable=FuelCurve(; value_curve=LinearCurve(3.0), fuel_cost=1.0), fixed=0.0)
        _add_hydro(sys, _bus(sys, Int(h.bus_id));
            name=string(h.Name), pmin=0.0, pmax=Float64(h.Pmax), ramp_rate=Float64(h.Pmax), cost=op_cost,
            pm=PrimeMovers.HY, ts=Float64.(cf[!, string(h.Name)]))
        push!(units, (string(h.Name), string(h.region), "hydro", Int(h.bus_id), Float64(h.Pmax)))
    end

    # --- storage (optional), as New York's li-ion storage ---
    st = _neighbor_table(dir, "storage_config.csv", ["Name", "bus_id", "EndCap", "EndEnergyCap", "region"];
                         required=false)
    if st !== nothing
        _check_regions(st, "storage_config.csv", bus_zone_cfg)
        for s in eachrow(st)
            _add_storage(sys, _bus(sys, Int(s.bus_id)), string(s.Name), Float64(s.EndCap), Float64(s.EndEnergyCap),
                         0.92, storage_cost)
            push!(units, (string(s.Name), string(s.region), "storage", Int(s.bus_id), Float64(s.EndCap)))
        end
    end

    # A region with units but no load would be outside `regions`: its units would count as New York's (for reserves)
    # and its border branches would not be reported as ties.
    extra = setdiff(unique(units.region), regions)
    isempty(extra) || error("config/neighbors has units in $(extra), which have no rows in loads.csv")

    for region in regions
        mean_load = sum(sum(v) for (b, v) in bus_load if bus_zone[b] == region) / length(TIMESTAMPS_2019)
        u = filter(r -> r.region == region, units)
        caps = DataFrames.combine(DataFrames.groupby(u, :technology; sort=true), :pmax_mw => sum => :mw)
        println("  Neighbor $(region): mean load $(round(mean_load; digits=0)) MW; capacity (MW) " *
                join(["$(r.technology) $(round(r.mw; digits=0))" for r in eachrow(caps)], ", "))
    end
    return (bus_load=bus_load, bus_zone=bus_zone, units=units, regions=regions)
end

"""
    in_new_york(component, regions)

Whether a component's bus lies outside the neighbor regions `regions` (the areas of the external buses).
"""
in_new_york(x, regions) = !(PSY.get_name(PSY.get_area(PSY.get_bus(x))) in regions)

# Each branch and link between a neighbor region and New York, with the sign that turns its flow (positive from its
# from-bus to its to-bus) into flow into New York. Ratings in MW (natural units); missing for an unrated branch.
function _neighbor_ties(sys, regions)
    rows = DataFrame(tie=String[], kind=String[], region=String[], ext_bus=Int[], ny_bus=Int[], sign=Float64[],
                     rating_mw=Union{Missing, Float64}[])
    area(b) = PSY.get_name(PSY.get_area(b))
    for (T, kind) in ((PSY.Line, "branch"), (PSY.Transformer2W, "branch"), (PSY.TwoTerminalGenericHVDCLine, "link")),
        br in PSY.get_components(T, sys)
        arc = PSY.get_arc(br)
        fa, ta = area(arc.from), area(arc.to)
        (fa in regions) == (ta in regions) && continue
        from_ext = fa in regions
        ext, ny = from_ext ? (arc.from, arc.to) : (arc.to, arc.from)
        rating = T === PSY.TwoTerminalGenericHVDCLine ? PSY.get_active_power_limits_from(br).max : PSY.get_rating(br)
        push!(rows, (PSY.get_name(br), kind, from_ext ? fa : ta, PSY.get_number(ext), PSY.get_number(ny),
                     from_ext ? 1.0 : -1.0, rating >= 99998.0 ? missing : rating))
    end
    return rows
end

"""
    report_neighbor_placement(ptdf, sys, nb)

Print, for each neighbor region, the flow into New York on each of its border branches when its thermal units run in
proportion to their capacity to meet its mean load. A transfer between two buses of a region flows partly through New
York (the lines inside a region are unrated, but the paths through New York are parallel to them), so where a region's
thermal capacity is placed differently from its load, that flow can reach the branches' ratings, and the model then
redispatches, sheds load or uses interface slack on both sides. Warns when a flow exceeds half a branch's rating.
"""
function report_neighbor_placement(ptdf, sys, nb)
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    ties = filter(r -> r.kind == "branch", _neighbor_ties(sys, nb.regions))
    PSY.set_units_base_system!(sys, PSY.UnitSystem.SYSTEM_BASE)
    for region in nb.regions
        load = Dict(b => sum(v) / length(v) for (b, v) in nb.bus_load if nb.bus_zone[b] == region)
        total = sum(values(load))
        th = filter(r -> r.region == region && r.technology == "thermal", nb.units)
        cap = sum(th.pmax_mw; init=0.0)
        cap > 0 || continue
        injection = Dict(b => -l for (b, l) in load)
        for r in eachrow(th)
            injection[r.bus] = get(injection, r.bus, 0.0) + total * r.pmax_mw / cap
        end
        parts = String[]
        for t in eachrow(filter(r -> r.region == region, ties))
            flow = t.sign * sum(ptdf[t.tie, b] * x for (b, x) in injection)
            push!(parts, "$(t.tie) $(round(flow; digits=0)) MW (rating $(coalesce(t.rating_mw, Inf)))")
            !ismissing(t.rating_mw) && abs(flow) > 0.5 * t.rating_mw &&
                @warn "$(region): with its thermal units dispatched in proportion to capacity, $(round(abs(flow); digits=0)) " *
                      "MW flows through New York on border branch $(t.tie) (rating $(t.rating_mw) MW), because the " *
                      "region's thermal capacity and load are placed differently across its buses"
        end
        println("  $(region) placement check, flow into New York at mean load with thermal units in proportion to " *
                "capacity: " * join(parts, ", "))
    end
    return
end

# The `interface` column of external_interconnects.csv names each neighbor's Sources: NEISO is ISO-NE's.
const SOURCE_REGION = Dict("NEISO" => "ISONE", "PJM" => "PJM", "IESO" => "IESO")

"""
    into_new_york(sys, branches, region)

The direction of each border branch in `branches` (names) that counts its flow into New York from `region` as
positive: 1.0 for a branch whose from-bus is in `region`, -1.0 for one whose to-bus is. For a TransmissionInterface's
`direction_mapping`, so that its upper limit is on imports and its lower limit on exports.
"""
function into_new_york(sys, branches, region)
    area(b) = PSY.get_name(PSY.get_area(b))
    dirs = Dict{String, Float64}()
    for b in branches
        br = PSY.get_component(PSY.ACBranch, sys, b)
        br === nothing && error("external_interconnects.csv: border branch $b is not in the system")
        fa, ta = area(PSY.get_arc(br).from), area(PSY.get_arc(br).to)
        (fa == region) != (ta == region) || error("border branch $b does not join $region and New York")
        dirs[b] = fa == region ? 1.0 : -1.0
    end
    return dirs
end

"""
    add_tie_caps!(sys, df_ext, caps, penalty)

With neighbors "nodes" and tie_limits "hourly", hold the flows between New York and ISO-NE, PJM and IESO within the
hourly caps in `caps` (tie_limits_<year>.csv, MW columns <Source>_import and <Source>_export), which the Sources of
external_interconnects.csv (`df_ext`) have in a "sources" run. For each region, one TransmissionInterface
`Ties_<region>_AC` holds the flow into New York over the border branches of its Sources with `border_branches`
within the sum of their caps, and one interface per Source without border branches (an HVDC Source) holds the links
between that Source's bus and the region (`Ties_<Source name>`, for example `Ties_PJM_HTP_VFT` for HTP and VFT) within
its caps. Positive flow is into New York. Each interface's static limits are its Sources' static caps, and its hourly
limits are attached as fractions of them (VariableMaxInterfaceFlow); a violation takes a slack at `penalty`, as the
corridors' do. Returns each interface's hourly limits in MW, name => (lb, ub).

Under the PTDF network model, PowerSimulations 0.33.5 sums an interface's flow from its branches' PTDF flows
(PTDFBranchFlow), which a link does not have, so the links are not contributing devices: their flows are added to the
interface's expression from `INTERFACE_LINKS` (network_options.jl), and a link interface lists one of the region's
border branches with direction 0 to pass PowerSimulations' check that an interface has a contributing device.
"""
function add_tie_caps!(sys, df_ext, caps, penalty)
    area(b) = PSY.get_name(PSY.get_area(b))
    links = collect(PSY.get_components(PSY.TwoTerminalGenericHVDCLine, sys))
    has_branches(r) = !ismissing(r.border_branches) && !isempty(strip(string(r.border_branches)))
    source(r) = "Source_$(r.name)_$(r.bus_id)"
    groups = []
    for (iface, region) in sort(collect(SOURCE_REGION); by=last)
        rows = filter(r -> string(r.interface) == iface, df_ext)
        nrow(rows) == 0 && continue
        ac = filter(has_branches, rows)
        nrow(ac) == 0 && error("external_interconnects.csv has no $iface Source with border branches")
        branches = unique(vcat([strip.(split(string(r.border_branches), ",")) for r in eachrow(ac)]...))
        dirs = into_new_york(sys, branches, region)
        push!(groups, (name="Ties_$(region)_AC", rows=ac, dirs=dirs, links=Pair{String, Float64}[]))
        for r in eachrow(filter(!has_branches, rows))
            ls = Pair{String, Float64}[]
            for l in links
                f, t = PSY.get_arc(l).from, PSY.get_arc(l).to
                if PSY.get_number(t) == r.bus_id && area(f) == region
                    push!(ls, PSY.get_name(l) => 1.0)
                elseif PSY.get_number(f) == r.bus_id && area(t) == region
                    push!(ls, PSY.get_name(l) => -1.0)
                end
            end
            isempty(ls) && error("no link in hvdc_config.csv joins bus $(r.bus_id) and $region for $(source(r))")
            push!(groups, (name="Ties_$(r.name)", rows=DataFrame(r), dirs=Dict(first(keys(dirs)) => 0.0), links=ls))
        end
    end
    bounds = Dict{String, NamedTuple{(:lb, :ub), Tuple{Vector{Float64}, Vector{Float64}}}}()
    for g in groups
        imp_static = sum(Float64.(g.rows.if_max_mw))
        exp_static = -sum(Float64.(g.rows.if_min_mw))
        imp, exp_ = zeros(nrow(caps)), zeros(nrow(caps))
        for r in eachrow(g.rows)
            cols = ("$(source(r))_import", "$(source(r))_export")
            all(c -> c in names(caps), cols) || error("tie_limits file has no columns $(cols)")
            imp .+= Float64.(caps[!, cols[1]])
            exp_ .+= Float64.(caps[!, cols[2]])
        end
        (all(0.0 .<= imp .<= imp_static + 1e-6) && all(0.0 .<= exp_ .<= exp_static + 1e-6)) ||
            error("$(g.name): hourly caps must lie within the static caps [0, $(imp_static)] and [0, $(exp_static)] MW")
        iface = _build_interface_flow(sys; name=g.name, rating_lb=-exp_static, rating_ub=imp_static, ifdict=g.dirs)
        PSY.set_violation_penalty!(iface, penalty)
        ratio(x, s) = s > 0 ? x ./ s : zeros(length(x))
        PSY.add_time_series!(sys, iface, _ts("max_active_power_flow_limit", ratio(imp, imp_static)))
        PSY.add_time_series!(sys, iface, _ts("min_active_power_flow_limit", ratio(exp_, exp_static)))
        isempty(g.links) || (INTERFACE_LINKS[g.name] = g.links)
        bounds[g.name] = (lb=-exp_, ub=imp)
        over = isempty(g.links) ? "border branches " * join(sort(collect(keys(g.dirs))), ", ") :
                                  "links " * join(first.(g.links), ", ")
        println("  $(g.name) over $(over): import cap mean $(round(sum(imp) / length(imp); digits=1)) of " *
                "$(imp_static) MW, export cap mean $(round(sum(exp_) / length(exp_); digits=1)) of $(exp_static) MW " *
                "($(join(source.(eachrow(g.rows)), ", ")))")
    end
    return bounds
end

"""
    export_neighbors(res, sys, path; nb, shed_units=nothing)

Write the neighbors' outputs for the simulated hours (MW), with `nb` from `build_neighbors!` and `shed_units` from
`add_shed_units!`:
- `neighbor_ties.csv`: hourly flow into New York on each border branch and link, with its region, kind (branch or
  link), external and New York buses, and rating;
- `neighbors.csv`: per region and hour, load, generation by technology (thermal, wind, solar, hydro), storage
  discharge and charge, shedding (the region's Shed_<bus> units) and net export to New York (the sum of its ties'
  flows into New York). Each row balances: thermal + wind + solar + hydro + storage_discharge - storage_charge + shed
  = load + net_export_to_ny.
"""
function export_neighbors(res, sys, path; nb, shed_units=nothing)
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    regions = nb.regions
    ties = _neighbor_ties(sys, regions)
    flows = vcat(filter(!isnothing, [_read_long(res, "PTDFBranchFlow__Line"),
                                     _read_long(res, "PTDFBranchFlow__Transformer2W"),
                                     _read_long(res, "FlowActivePowerVariable__TwoTerminalGenericHVDCLine")])...)
    info = Dict(r.tie => r for r in eachrow(ties))
    tf = filter(r -> haskey(info, r.name), flows)
    out = DataFrame(DateTime=tf.DateTime, region=[info[n].region for n in tf.name], tie=tf.name,
                    kind=[info[n].kind for n in tf.name], ext_bus=[info[n].ext_bus for n in tf.name],
                    ny_bus=[info[n].ny_bus for n in tf.name], rating_mw=[info[n].rating_mw for n in tf.name],
                    flow_to_ny_mw=[info[n].sign for n in tf.name] .* tf.value)
    sort!(out, [:region, :tie, :DateTime])
    CSV.write(joinpath(path, "neighbor_ties.csv"), out)

    times = sort(unique(flows.DateTime))
    pos = Dict(t => i for (i, t) in enumerate(times))
    cols = ["load_mw", "thermal_mw", "wind_mw", "solar_mw", "hydro_mw", "storage_discharge_mw", "storage_charge_mw",
            "shed_mw", "net_export_to_ny_mw"]
    acc = Dict(r => Dict(c => zeros(length(times)) for c in cols) for r in regions)
    for (b, series) in nb.bus_load, (i, t) in enumerate(times)
        acc[nb.bus_zone[b]]["load_mw"][i] += series[_hour_index(t)]
    end
    for r in eachrow(out)
        acc[r.region]["net_export_to_ny_mw"][pos[r.DateTime]] += r.flow_to_ny_mw
    end
    unit = Dict(r.unit => r for r in eachrow(nb.units))
    for (key, col) in (("ActivePowerVariable__ThermalStandard", nothing),
                       ("ActivePowerVariable__RenewableDispatch", nothing),
                       ("ActivePowerVariable__HydroDispatch", nothing),
                       ("ActivePowerOutVariable__EnergyReservoirStorage", "storage_discharge_mw"),
                       ("ActivePowerInVariable__EnergyReservoirStorage", "storage_charge_mw"))
        df = _read_long(res, key)
        df === nothing && continue
        for r in eachrow(df)
            (haskey(unit, r.name) && haskey(pos, r.DateTime)) || continue
            u = unit[r.name]
            acc[u.region][col === nothing ? "$(u.technology)_mw" : col][pos[r.DateTime]] += r.value
        end
    end
    if shed_units !== nothing
        shed = Dict(r.unit => string(r.zone) for r in eachrow(shed_units) if string(r.zone) in regions)
        df = _read_long(res, "ActivePowerVariable__ThermalStandard")
        for r in eachrow(df)
            (haskey(shed, r.name) && haskey(pos, r.DateTime)) || continue
            acc[shed[r.name]]["shed_mw"][pos[r.DateTime]] += r.value
        end
    end
    table = vcat([DataFrame(DateTime=times, region=fill(r, length(times)); (Symbol(c) => acc[r][c] for c in cols)...)
                  for r in regions]...)
    CSV.write(joinpath(path, "neighbors.csv"), table)

    residual = table.thermal_mw .+ table.wind_mw .+ table.solar_mw .+ table.hydro_mw .+ table.storage_discharge_mw .-
               table.storage_charge_mw .+ table.shed_mw .- table.load_mw .- table.net_export_to_ny_mw
    parts = String[]
    for r in regions
        g = table[table.region .== r, :]
        push!(parts, "$(r) net export to NY $(round(sum(g.net_export_to_ny_mw); digits=0)) MWh, shed " *
                     "$(round(sum(g.shed_mw); digits=1)) MWh")
    end
    println("Neighbor outputs in $(path): " * join(parts, "; ") *
            "; largest hourly balance residual $(round(maximum(abs.(residual); init=0.0); digits=3)) MW")
    return
end
