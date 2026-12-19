# The "neighbors": "nodes" option (docs/neighbors.md): ISO-NE, PJM (as PJM_East and PJM_Rest) and IESO as load and
# generators on their external buses instead of Sources on New York's buses. Hydro-Québec stays a Source.
#
# Inputs, in <RUN_DIR>/config/neighbors/:
#   loads.csv             region, bus_id, share (each region's shares sum to 1)
#   monthly_factors.csv   month, factor (12 rows, for every region), or region, month, factor (12 rows a region); and
#                         optionally add_mw, MW added to the region's load in every hour of the month
#   thermal_config.csv    the columns of config/gen/thermal_config.csv, plus region and fuel_price_column (a column of
#                         the run's fuel price file, or empty for a unit with a constant marginal cost of COST_1 $/MWh,
#                         such as nuclear and hydrogen-fired units)
#   renewable_config.csv  the columns of config/gen/wind_config.csv, plus region and kind ("wind" or "solar")
#   hydro_config.csv      the columns of config/gen/hydro_config.csv, plus region
#   storage_config.csv    (optional) the columns of config/gen/storage_config.csv, plus region
# and in TIMESERIES_DIR: neighbor_load_<year>.csv (datetime, then one MW column per region, at the 2019 level), and
# neighbor_wind_<year>.csv, neighbor_solar_<year>.csv and neighbor_hydro_<year>.csv (capacity factors, one column per
# Name). A capacity-factor file is read only when its table has units. With the neighbor_ev option,
# neighbor_ev_<year>.csv (the columns of neighbor_load_<year>.csv) adds each region's EV load. With the
# neighbor_renewables option "bus", each bus's wind, solar and hydro units are built as one unit of each kind
# (merge_by_bus).

# The neighbor regions, each a zone of bus_config.csv: ISO-NE, GenX's PJM_East (buses 124 and 125) and PJM_Rest (132,
# 134 and 138), and IESO.
const NEIGHBOR_REGIONS = ("ISONE", "PJM_East", "PJM_Rest", "IESO")

"""
    check_neighbor_zones(df_bus)

Stop if bus_config.csv has the zone PJM, as runs written before PJM was split between PJM_East and PJM_Rest do; ACORN
would otherwise take those buses for New York's.
"""
function check_neighbor_zones(df_bus)
    old = Int.(df_bus.busIdx[string.(df_bus.zone) .== "PJM"])
    isempty(old) || error("bus_config.csv puts buses $(join(old, ", ")) in zone PJM, which is now split: buses 124 " *
                          "and 125 are PJM_East, and 132, 134 and 138 PJM_Rest (docs/neighbors.md)")
    return
end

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

"""
    neighbor_factors(dir, regions)

The monthly load factors of `monthly_factors.csv` in `dir`, as a Dict from each region of `regions` to a Dict from
month (1-12) to factor. A file with columns month and factor gives every region the same factors. A file with a
region column as well gives each region its own: it must have the twelve months of each region in `regions`, and a
region it lists must be a neighbor region.
"""
function neighbor_factors(dir, regions)
    mf = _neighbor_table(dir, "monthly_factors.csv", ["month", "factor"])
    if !("region" in names(mf))
        f = _month_factors(mf, "")
        return Dict(string(r) => f for r in regions)
    end
    factors = Dict{String, Dict{Int, Float64}}()
    for g in DataFrames.groupby(mf, :region)
        region = string(first(g.region))
        region in NEIGHBOR_REGIONS || error("monthly_factors.csv: region $region is not one of $(NEIGHBOR_REGIONS)")
        factors[region] = _month_factors(g, " of $region")
    end
    absent = setdiff(string.(regions), keys(factors))
    isempty(absent) || error("monthly_factors.csv has no factors for $(join(absent, ", "))")
    return factors
end

# The factor of each month 1 to 12 in `rows` (of monthly_factors.csv); `what` ends the error messages.
function _month_factors(rows, what)
    sort(Int.(rows.month)) == collect(1:12) ||
        error("monthly_factors.csv must have one row for each month 1 to 12$what")
    f = Dict(Int(r.month) => Float64(r.factor) for r in eachrow(rows))
    all(>(0), values(f)) || error("monthly_factors.csv: the factors must be positive$what")
    return f
end

"""
    neighbor_adders(dir, regions)

The MW that `monthly_factors.csv` in `dir` adds to each region's load in every hour of a month, as a Dict from each
region of `regions` to a Dict from month (1-12) to MW: the file's optional column `add_mw`, by region and month as
`neighbor_factors` reads `factor`, or 0 in every month if the file has no `add_mw` column. genx-tools writes it for a
region whose growth is added to its load instead of scaling it.
"""
function neighbor_adders(dir, regions)
    mf = _neighbor_table(dir, "monthly_factors.csv", ["month", "factor"])
    "add_mw" in names(mf) || return Dict(string(r) => Dict(m => 0.0 for m in 1:12) for r in regions)
    function month_adders(rows, what)
        all(x -> !ismissing(x) && isfinite(x), rows.add_mw) ||
            error("monthly_factors.csv: add_mw must be a number in every month$what")
        return Dict(Int(r.month) => Float64(r.add_mw) for r in eachrow(rows))
    end
    "region" in names(mf) || return Dict(string(r) => month_adders(mf, "") for r in regions)
    return Dict(string(first(g.region)) => month_adders(g, " of $(first(g.region))")
                for g in DataFrames.groupby(mf, :region))
end

function _cf_series(year_series, kind, unit_names)
    isempty(unit_names) && return nothing
    path = series_path(year_series, "neighbor_$(kind)")
    df = read_hourly_csv(year_series, "neighbor_$(kind)")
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
    merge_by_bus(rows, cf, kind)

One unit for each bus of `rows` (the rows of renewable_config.csv of one kind, or of hydro_config.csv), from them and
their capacity factors `cf` (a table with a column per Name): named `<region>_<kind>_<bus>`, with Pmax the sum of the
bus's units' and capacity factors their mean weighted by Pmax, so that the bus's available power in each hour, Pmax
times capacity factor, is the sum of its units'. The unit's `technology` is `kind`, since it may mix technologies
(onshore and offshore wind, utility and distributed solar); unit_catalog reports it as the type `kind`. Returns the
units, sorted by bus (Name, bus_id, region, Pmax, kind and technology), and their capacity factors, a table with a
column per Name.
"""
function merge_by_bus(rows, cf, kind)
    merged = DataFrame(Name=String[], bus_id=Int[], region=String[], Pmax=Float64[], kind=String[],
                       technology=String[])
    series = DataFrame()
    for b in sort(unique(Int.(rows.bus_id)))
        g = rows[Int.(rows.bus_id) .== b, :]
        region = only(unique(string.(g.region)))
        name = "$(region)_$(kind)_$(b)"
        P = Float64.(g.Pmax)
        total = sum(P)
        available = sum(P[i] .* Float64.(cf[!, string(g.Name[i])]) for i in eachindex(P))
        series[!, name] = total > 0 ? available ./ total : zeros(length(available))
        push!(merged, (name, b, region, total, kind, kind))
    end
    return merged, series
end

"""
    build_neighbors!(sys, dir, year_series, fuelcost, df_bus; fuel_mapping, pm_mapping, renewable_cost,
                     storage_cost, ev=false, renewables="units", heat_rate_basis="hhv", hydrogen_fuel="hydrogen")

Add the neighbors' load, thermal, wind, solar, hydro and storage units to `sys` from the tables in `dir`
(`config/neighbors`) and the series of `year_series` (a SeriesYears, src/year_overlap.jl). Each bus of `loads.csv`
gets a StandardLoad `load_<bus>`: its region's series times the bus's share times the factor of the hour's month in
`monthly_factors.csv` (the month of the hour's timestamp: 2019's, or December 2018 and January 2020 in an overlap),
the region's own factor if the file has a region column (`neighbor_factors`), plus the bus's share of the month's
`add_mw` if the file has that column (`neighbor_adders`). With `ev`, the bus's share of its region's column of
`neighbor_ev_<year>.csv` (MW) is added to that load, without the monthly factor. A bus whose load would be negative in
an hour stops the run.
A thermal unit's fuel is priced at the column `fuel_price_column` of the hourly fuel price
table `fuelcost`; a unit whose `fuel_price_column` is empty costs COST_1 \$/MWh. With `heat_rate_basis` "lhv", the
heat rates (and the COST_1 of hydrogen-fired units) are first converted to the higher heating value
(`neighbor_heat_rates_to_hhv!`, src/model/heat_rate_basis.jl). Wind and solar units take
`renewable_cost` and storage units `storage_cost`, New York's operating costs; otherwise thermal, wind, solar and
storage units are built as New York's are. Every hydro unit is a
dispatchable run-of-river unit, as New York's large hydro, whatever its `is_small`. With `renewables = "bus"`, each
bus's wind units are built as one wind unit, its solar units as one solar unit and its hydro units as one hydro unit
(`merge_by_bus`); with `"units"`, the default, each row is a unit.

Returns `(bus_load, bus_zone, units, regions, renewable, thermal)`: each neighbor bus's hourly load (MW) and region, a
table of the units (unit, region, technology, bus, pmax_mw), the regions in `loads.csv`, the wind and solar units built
(the rows of `renewable_config.csv`, or the merged units, with their Name and `technology`) and `thermal_config.csv`
with its heat rates (and `COST_1`) as the model uses them.
"""
function build_neighbors!(sys, dir, year_series, fuelcost, df_bus; fuel_mapping, pm_mapping, renewable_cost,
                          storage_cost, ev=false, renewables="units", heat_rate_basis="hhv", hydrogen_fuel="hydrogen")
    renewables in ("units", "bus") ||
        error("neighbor_renewables must be \"units\" or \"bus\", not $(repr(renewables))")
    by_bus = renewables == "bus"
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
    factor = neighbor_factors(dir, regions)
    months = Dates.month.(model_hours())
    hourly_factor = Dict(r => [factor[r][m] for m in months] for r in regions)
    adder = neighbor_adders(dir, regions)
    hourly_adder = Dict(r => [adder[r][m] for m in months] for r in regions)

    load_path = series_path(year_series, "neighbor_load")
    region_load = read_hourly_csv(year_series, "neighbor_load")
    absent = setdiff(regions, names(region_load))
    isempty(absent) || error("$load_path has no columns for $(absent)")
    if ev
        ev_path = series_path(year_series, "neighbor_ev")
        region_ev = read_hourly_csv(year_series, "neighbor_ev")
        absent = setdiff(regions, names(region_ev))
        isempty(absent) || error("$ev_path has no columns for $(absent)")
    end
    bus_load = Dict{Int, Vector{Float64}}()
    bus_zone = Dict{Int, String}()
    for r in eachrow(loads)
        b, region = Int(r.bus_id), string(r.region)
        series = Float64.(region_load[!, region])
        all(>=(0), series) || error("$load_path: negative load in $region")
        bus_load[b] = (series .* hourly_factor[region] .+ hourly_adder[region]) .* Float64(r.share)
        all(>=(0), bus_load[b]) ||
            error("monthly_factors.csv: add_mw makes $region's load negative in $(count(<(0), bus_load[b])) hours " *
                  "of $load_path (as low as $(round(minimum(bus_load[b]) / Float64(r.share); digits=1)) MW)")
        if ev
            ev_series = region_ev[!, region]
            all(x -> !ismissing(x) && isfinite(x) && x >= 0, ev_series) ||
                error("$ev_path: missing, non-finite or negative EV load in $region")
            bus_load[b] .+= Float64.(ev_series) .* Float64(r.share)
        end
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
    ACORN.neighbor_heat_rates_to_hhv!(th, heat_rate_basis; hydrogen_fuel)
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
    built = by_bus ? DataFrame() : ren
    for kind in ("wind", "solar")
        rows = filter(r -> string(r.kind) == kind, ren)
        cf = _cf_series(year_series, kind, rows.Name)
        if by_bus && nrow(rows) > 0
            rows, cf = merge_by_bus(rows, cf, kind)
            built = vcat(built, rows)
        end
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
    cf = _cf_series(year_series, "hydro", hy.Name)
    n_hydro = nrow(hy)
    if by_bus && n_hydro > 0
        hy, cf = merge_by_bus(hy, cf, "hydro")
    end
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

    by_bus && println("  Neighbor wind, solar and hydro: $(nrow(ren)) wind and solar and $(n_hydro) hydro units " *
                      "built as $(nrow(built)) and $(nrow(hy)), one of each kind per bus")

    # A region with units but no load would be outside `regions`: its units would count as New York's (for reserves)
    # and its border branches would not be reported as ties.
    extra = setdiff(unique(units.region), regions)
    isempty(extra) || error("config/neighbors has units in $(extra), which have no rows in loads.csv")

    for region in regions
        mean_load = sum(sum(v) for (b, v) in bus_load if bus_zone[b] == region) / length(model_hours())
        u = filter(r -> r.region == region, units)
        caps = DataFrames.combine(DataFrames.groupby(u, :technology; sort=true), :pmax_mw => sum => :mw)
        println("  Neighbor $(region): mean load $(round(mean_load; digits=0)) MW; capacity (MW) " *
                join(["$(r.technology) $(round(r.mw; digits=0))" for r in eachrow(caps)], ", "))
    end
    return (bus_load=bus_load, bus_zone=bus_zone, units=units, regions=regions, renewable=built, thermal=th)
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
        # A rated branch's rating is on its BR_ interface (BRANCH_RATINGS); the branch itself carries 99999 MW
        rating = T === PSY.TwoTerminalGenericHVDCLine ? PSY.get_active_power_limits_from(br).max :
                 get(BRANCH_RATINGS, PSY.get_name(br), PSY.get_rating(br))
        push!(rows, (PSY.get_name(br), kind, from_ext ? fa : ta, PSY.get_number(ext), PSY.get_number(ny),
                     from_ext ? 1.0 : -1.0, rating >= 99998.0 ? missing : rating))
    end
    return rows
end

# Each branch and link between two neighbor regions (PJM_East's and PJM_Rest's buses), as name => (from-bus region,
# to-bus region).
function _between_regions(sys, regions)
    area(b) = PSY.get_name(PSY.get_area(b))
    out = Dict{String, Tuple{String, String}}()
    for T in (PSY.Line, PSY.Transformer2W, PSY.TwoTerminalGenericHVDCLine), br in PSY.get_components(T, sys)
        fa, ta = area(PSY.get_arc(br).from), area(PSY.get_arc(br).to)
        (fa in regions && ta in regions && fa != ta) && (out[PSY.get_name(br)] = (fa, ta))
    end
    return out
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

# The `interface` column of external_interconnects.csv names each neighbor's Sources: NEISO is ISO-NE's. `name` labels
# the neighbor's tie interfaces (Ties_<name>_AC), and `regions` are the regions its border branches and links reach:
# PJM's reach PJM_East (75-124, Neptune, HTP and VFT) and PJM_Rest (66-134 and 67-138).
const SOURCE_REGIONS = Dict("NEISO" => (name="ISONE", regions=("ISONE",)),
                            "PJM" => (name="PJM", regions=("PJM_East", "PJM_Rest")),
                            "IESO" => (name="IESO", regions=("IESO",)))

"""
    into_new_york(sys, branches, regions)

The direction of each border branch in `branches` (names) that counts its flow into New York from the regions
`regions` as positive: 1.0 for a branch whose from-bus is in one of them, -1.0 for one whose to-bus is. For a
TransmissionInterface's `direction_mapping`, so that its upper limit is on imports and its lower limit on exports.
"""
function into_new_york(sys, branches, regions)
    area(b) = PSY.get_name(PSY.get_area(b))
    dirs = Dict{String, Float64}()
    for b in branches
        br = PSY.get_component(PSY.ACBranch, sys, b)
        br === nothing && error("external_interconnects.csv: border branch $b is not in the system")
        fa, ta = area(PSY.get_arc(br).from), area(PSY.get_arc(br).to)
        (fa in regions) != (ta in regions) ||
            error("border branch $b does not join $(join(regions, " or ")) and New York")
        dirs[b] = fa in regions ? 1.0 : -1.0
    end
    return dirs
end

"""
    add_tie_caps!(sys, df_ext, caps, penalty)

With neighbors "nodes" and tie_limits "hourly", hold the flows between New York and ISO-NE, PJM and IESO within the
hourly caps in `caps` (tie_limits_<year>.csv, MW columns <Source>_import and <Source>_export), which the Sources of
external_interconnects.csv (`df_ext`) have in a "sources" run. For each neighbor, one TransmissionInterface
`Ties_<neighbor>_AC` (ISONE, PJM or IESO, `SOURCE_REGIONS`) holds the flow into New York over the border branches of
its Sources with `border_branches` within the sum of their caps, and one interface per Source without border branches
(an HVDC Source) holds the links between that Source's bus and the neighbor's regions (`Ties_<Source name>`, for
example `Ties_PJM_HTP_VFT` for HTP and VFT) within its caps. `Ties_PJM_AC` spans PJM_East's and PJM_Rest's border
branches and holds their flow into New York within the summed caps of PJM's three Sources with border branches (at
buses 66, 67 and 75). Positive flow is into New York. Each interface's static limits are its Sources' static caps, and
its hourly limits are attached as fractions of them (VariableMaxInterfaceFlow); a violation takes a slack at
`penalty`, as the corridors' do. Returns each interface's hourly limits in MW, name => (lb, ub).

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
    for (iface, src) in sort(collect(SOURCE_REGIONS); by=x -> last(x).name)
        rows = filter(r -> string(r.interface) == iface, df_ext)
        nrow(rows) == 0 && continue
        ac = filter(has_branches, rows)
        nrow(ac) == 0 && error("external_interconnects.csv has no $iface Source with border branches")
        branches = unique(vcat([strip.(split(string(r.border_branches), ",")) for r in eachrow(ac)]...))
        dirs = into_new_york(sys, branches, src.regions)
        push!(groups, (name="Ties_$(src.name)_AC", rows=ac, dirs=dirs, links=Pair{String, Float64}[]))
        for r in eachrow(filter(!has_branches, rows))
            ls = Pair{String, Float64}[]
            for l in links
                f, t = PSY.get_arc(l).from, PSY.get_arc(l).to
                if PSY.get_number(t) == r.bus_id && area(f) in src.regions
                    push!(ls, PSY.get_name(l) => 1.0)
                elseif PSY.get_number(f) == r.bus_id && area(t) in src.regions
                    push!(ls, PSY.get_name(l) => -1.0)
                end
            end
            isempty(ls) && error("no link in hvdc_config.csv joins bus $(r.bus_id) and $(join(src.regions, " or ")) " *
                                 "for $(source(r))")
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

# --- tie_hurdle: a cost on each neighbor's net flow with New York ---

"""
The cost of the `tie_hurdle` option in \$/MWh, which FULL_SIMULATION.jl sets before the model is built and
`ACORNProblem`'s build reads (src/hydro_periods.jl). At 0 the model has no such cost.
"""
const TIE_HURDLE = Ref(0.0)

struct TieNetImport <: PSI.VariableType end
struct TieNetExport <: PSI.VariableType end
struct TieNetFlowConstraint <: PSI.ConstraintType end

"""
    tie_borders(sys)

Each neighbor's border with New York, with the neighbors as `SOURCE_REGIONS` groups the regions (ISONE, PJM, IESO):
the AC branches (`Line`, `Transformer2W`) and the HVDC links (`TwoTerminalGenericHVDCLine`) with one end in the
neighbor's regions and the other outside every region of `NEIGHBOR_REGIONS`. Each comes with the direction that counts
its flow into New York as positive: 1.0 when its from-bus is the neighbor's, -1.0 when its to-bus is. Returns
neighbor => (branches=[name => direction], links=[name => direction]) for each neighbor with a border.
"""
function tie_borders(sys)
    area(b) = PSY.get_name(PSY.get_area(b))
    borders = Dict{String, NamedTuple{(:branches, :links),
                                      Tuple{Vector{Pair{String, Float64}}, Vector{Pair{String, Float64}}}}}()
    for src in values(SOURCE_REGIONS)
        function direction(component)
            f, t = area(PSY.get_arc(component).from), area(PSY.get_arc(component).to)
            f in src.regions && !(t in NEIGHBOR_REGIONS) && return 1.0
            t in src.regions && !(f in NEIGHBOR_REGIONS) && return -1.0
            return 0.0
        end
        branches, links = Pair{String, Float64}[], Pair{String, Float64}[]
        for br in PSY.get_components(PSY.get_available, PSY.ACBranch, sys)
            br isa PSY.TwoTerminalGenericHVDCLine && continue     # an ACBranch in PowerSystems; a link below
            d = direction(br)
            iszero(d) && continue
            br isa Union{PSY.Line, PSY.Transformer2W} ||
                error("tie_hurdle: border branch $(PSY.get_name(br)) is a $(nameof(typeof(br))), whose flow the " *
                      "model does not build (only Line and Transformer2W)")
            push!(branches, PSY.get_name(br) => d)
        end
        for l in PSY.get_components(PSY.get_available, PSY.TwoTerminalGenericHVDCLine, sys)
            d = direction(l)
            iszero(d) || push!(links, PSY.get_name(l) => d)
        end
        isempty(branches) && isempty(links) && continue
        borders[src.name] = (branches=sort(branches), links=sort(links))
    end
    return borders
end

"""
    add_tie_hurdle!(container, sys, cost)

Add `cost` \$/MWh on the net flow between New York and each neighbor of `tie_borders`, in either direction. In each
hour the neighbor's net flow into New York, f_t (its border branches' and links' flows with their directions), is
split as f_t = m_t - x_t with m_t, x_t >= 0, and cost × (m_t + x_t) enters the objective. At the optimum one of the two
is 0, so the cost is cost × |f_t|.

The shedding penalty is the same in every region, so without this cost the optimizer is indifferent between shedding
load in New York and in a neighbor, and it can send power to a neighbor that is shedding while New York sheds too. With
the cost, shifting shedding from one region to another costs more than it saves, so a region that is shedding keeps
its own power, as an operator who cuts exports before shedding its own load would. Power from a region with some to
spare still flows wherever the shedding it avoids is worth more than the cost, and flows that enter and leave a
neighbor's border in the same hour cancel in its net flow. Under the PTDF network model only; the model's steps must
be hourly.
"""
function add_tie_hurdle!(container, sys, cost)
    PSI.get_resolution(container) == Dates.Millisecond(Dates.Hour(1)) ||
        error("tie_hurdle is in \$/MWh over hourly steps, so the model's resolution must be 1 hour")
    borders = tie_borders(sys)
    isempty(borders) && error("tie_hurdle: no branch or link joins New York and ISO-NE, PJM or IESO")
    for src in values(SOURCE_REGIONS)
        haskey(borders, src.name) && continue
        any(b -> PSY.get_name(PSY.get_area(b)) in src.regions, PSY.get_components(PSY.ACBus, sys)) &&
            @warn "tie_hurdle: $(src.name) has buses but no available branch or link to New York, so no cost on " *
                  "its flows"
    end
    # The built flows of the AC branches, by name; a merged parallel circuit has one flow (branch_flow_key)
    flows = Dict{String, Any}()
    for T in (PSY.Line, PSY.Transformer2W)
        PSI.has_container_key(container, PSI.PTDFBranchFlow, T) || continue
        e = PSI.get_expression(container, PSI.PTDFBranchFlow(), T)
        foreach(n -> flows[n] = e, axes(e, 1))
    end
    has_links = any(b -> !isempty(b.links), values(borders))
    has_links && !PSI.has_container_key(container, PSI.FlowActivePowerVariable, PSY.TwoTerminalGenericHVDCLine) &&
        error("tie_hurdle: the model has no flows for the HVDC links")
    link_flow = has_links ? PSI.get_variable(container, PSI.FlowActivePowerVariable(),
                                              PSY.TwoTerminalGenericHVDCLine) : nothing
    names = sort(collect(keys(borders)))
    time_steps = PSI.get_time_steps(container)
    jm = PSI.get_jump_model(container)
    m = PSI.add_variable_container!(container, TieNetImport(), PSY.Area, names, time_steps)
    x = PSI.add_variable_container!(container, TieNetExport(), PSY.Area, names, time_steps)
    con = PSI.add_constraints_container!(container, TieNetFlowConstraint(), PSY.Area, names, time_steps)
    per_unit_cost = cost * PSI.get_base_power(container)   # flows are in per unit of the system base
    for g in names
        keyed = Dict{String, Float64}()     # flow key => direction, each key once
        for (b, d) in borders[g].branches
            key = branch_flow_key(b, keys(flows))
            key === nothing && error("tie_hurdle: the model has no flow for border branch $b")
            get(keyed, key, d) == d ||
                error("tie_hurdle: the merged circuit $key has border branches in opposite directions")
            keyed[key] = d
        end
        for t in time_steps
            f = JuMP.AffExpr(0.0)
            for (key, d) in keyed
                JuMP.add_to_expression!(f, d, flows[key][key, t])
            end
            for (l, d) in borders[g].links
                JuMP.add_to_expression!(f, d, link_flow[l, t])
            end
            m[g, t] = JuMP.@variable(jm, base_name="TieNetImport_$(g)_$(t)", lower_bound=0.0)
            x[g, t] = JuMP.@variable(jm, base_name="TieNetExport_$(g)_$(t)", lower_bound=0.0)
            con[g, t] = JuMP.@constraint(jm, m[g, t] - x[g, t] == f)
            PSI.add_to_objective_invariant_expression!(container, per_unit_cost * (m[g, t] + x[g, t]))
        end
    end
    # PowerSimulations gave JuMP the objective at the end of build_impl!, before this cost existed, and rebuilds it
    # from the expression above only from the second step on, so the first step needs the cost set in JuMP too
    for g in names, t in time_steps
        JuMP.set_objective_coefficient(jm, m[g, t], per_unit_cost)
        JuMP.set_objective_coefficient(jm, x[g, t], per_unit_cost)
    end
    # With price_duals, the constraint's duals too, which bus_lmps (zonal_results.jl) adds to the prices
    any(k -> PSI.get_entry_type(k) === PSI.CopperPlateBalanceConstraint, PSI.get_dual_keys(container)) &&
        PSI.add_dual_container!(container, TieNetFlowConstraint, PSY.Area, names, time_steps)
    println("  Cost on the net flow with each neighbor: $(cost) \$/MWh (" *
            join(["$g: $(length(borders[g].branches)) branches, $(length(borders[g].links)) links" for g in names],
                 "; ") * ")")
    return
end

"""
    tie_price_row(branches, branch_row)

The coefficients of a neighbor's `TieNetFlowConstraint` dual in the buses' prices, with `branches` the neighbor's
border branches and directions (`tie_borders`) and `branch_row(name)` a branch's PTDF row over the buses. The
constraint is m - x - (net flow into New York) = 0, so the flows enter it with the opposite sign of an interface
limit's, and the row is minus the directed sum of the branches' rows. The links have no PTDF and add nothing.
"""
function tie_price_row(branches, branch_row)
    row = zeros(length(branch_row(first(branches).first)))
    for (br, d) in branches
        row .-= d .* branch_row(br)
    end
    return row
end

"""
    export_neighbors(res, sys, path; nb, shed_units=nothing)

Write the neighbors' outputs for the simulated hours (MW), with `nb` from `build_neighbors!` and `shed_units` from
`add_shed_units!`:
- `neighbor_ties.csv`: hourly flow into New York on each border branch and link, with its region, kind (branch or
  link), external and New York buses, and rating;
- `neighbors.csv`: per region and hour, load, generation by technology (thermal, wind, solar, hydro), storage
  discharge and charge, shedding (the region's Shed_<bus> units), net export to New York (the sum of its ties' flows
  into New York) and net export to the other neighbor regions (the flow out of the region on the branches between
  its buses and theirs, such as PJM_East's to PJM_Rest). Each row balances: thermal + wind + solar + hydro +
  storage_discharge - storage_charge + shed = load + net_export_to_ny + net_export_to_neighbors.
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
            "shed_mw", "net_export_to_ny_mw", "net_export_to_neighbors_mw"]
    acc = Dict(r => Dict(c => zeros(length(times)) for c in cols) for r in regions)
    for (b, series) in nb.bus_load, (i, t) in enumerate(times)
        acc[nb.bus_zone[b]]["load_mw"][i] += series[_hour_index(t)]
    end
    for r in eachrow(out)
        acc[r.region]["net_export_to_ny_mw"][pos[r.DateTime]] += r.flow_to_ny_mw
    end
    between = _between_regions(sys, regions)
    for r in eachrow(filter(r -> haskey(between, r.name) && haskey(pos, r.DateTime), flows))
        from, to = between[r.name]                 # flow is positive from the branch's from-bus to its to-bus
        acc[from]["net_export_to_neighbors_mw"][pos[r.DateTime]] += r.value
        acc[to]["net_export_to_neighbors_mw"][pos[r.DateTime]] -= r.value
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
               table.storage_charge_mw .+ table.shed_mw .- table.load_mw .- table.net_export_to_ny_mw .-
               table.net_export_to_neighbors_mw
    parts = String[]
    for r in regions
        g = table[table.region .== r, :]
        push!(parts, "$(r) net export to NY $(round(sum(g.net_export_to_ny_mw); digits=0)) MWh, to the other " *
                     "neighbors $(round(sum(g.net_export_to_neighbors_mw); digits=0)) MWh, shed " *
                     "$(round(sum(g.shed_mw); digits=1)) MWh")
    end
    println("Neighbor outputs in $(path): " * join(parts, "; ") *
            "; largest hourly balance residual $(round(maximum(abs.(residual); init=0.0); digits=3)) MW")
    return
end
