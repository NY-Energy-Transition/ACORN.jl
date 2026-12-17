# New York's consumption emissions in an ACORN results folder: reads zonal.nc, attributes each emitted gas with
# regional_co2 (src/regional_co2.jl), applies accounting conventions to the result, and builds the tables that
# scripts/co2_attribution.jl writes: co2_summary.csv, co2_hourly.csv and co2_accounting.csv (docs/outputs.md).

# Charging and discharging efficiencies by zonal.nc's storage_type, as FULL_SIMULATION.jl and neighbors.jl build the
# units (_add_storage): batteries 0.92 each way, pumped hydro 0.866 each way
const STORAGE_EFFICIENCY = Dict("battery" => (0.92, 0.92), "pumped_hydro" => (0.866, 0.866))

# The largest storage energy residual (MWh) accepted before the efficiencies are taken not to match the model's
const STORAGE_ENERGY_TOLERANCE = 1.0

# The label of New York's own units
const NY_ORIGIN = "NY"

# The physical components attributed, each in tonnes of its gas: fossil and biogenic stack CO2 (zonal.nc's co2_t and
# co2_biogenic_t), stack CH4 and N2O, and the upstream CO2 and CH4 of the fuel burned
const COMPONENTS = ["fossil_co2", "biogenic_co2", "ch4", "n2o", "upstream_co2", "upstream_ch4"]

# Stack CH4 and N2O, kg per MMBtu of fuel, from 40 CFR 98 subpart C, table C-2: the rows "Natural Gas", "Petroleum
# Products (All fuel types in Table C-1)" for the fuel oils and kerosene, and "Coal and Coke (All fuel types in Table
# C-1)" for coal's N2O. Coal's CH4 is 1.0e-3, the value that the table's note allows for coal burned in the IPCC
# "Energy Industry" category, to which power plants belong. Renewable natural gas ("rng") takes the row "Biomass
# Fuels—Gaseous (All fuel types in Table C-1)": upgraded RNG is near-pure methane, which we assume EPA's biomass-gas
# rows fit better than those of pipeline natural gas. Hydrogen's CH4 and N2O are 0 for want of a factor; we assume none.
const STACK_CH4_N2O_KG_PER_MMBTU = Dict(
    "Natural Gas" => (ch4=1.0e-3, n2o=1.0e-4), "rng" => (ch4=3.2e-3, n2o=6.3e-4),
    "Fuel Oil 2" => (ch4=3.0e-3, n2o=6.0e-4), "Kerosene" => (ch4=3.0e-3, n2o=6.0e-4),
    "Fuel Oil 6" => (ch4=3.0e-3, n2o=6.0e-4), "Coal" => (ch4=1.0e-3, n2o=1.6e-3), "hydrogen" => (ch4=0.0, n2o=0.0),
)

# Global warming potentials of CH4 and N2O by horizon (years), from IPCC AR5 (Myhre et al. 2013, WG1 chapter 8,
# table 8.7, without climate-carbon feedbacks): CH4 84 and N2O 264 over 20 years, CH4 28 and N2O 265 over 100 years.
# 6 NYCRR Part 496 uses the 20-year values.
const GWP = Dict(20 => (ch4=84.0, n2o=264.0), 100 => (ch4=28.0, n2o=265.0))

"""
    Convention(name, scope, gwp_horizon, biogenic_co2, upstream, ch4_n2o)

An accounting convention for [`co2_accounting`](@ref): `scope` is "production" (New York's units only: source-based,
as RGGI counts emissions) or "consumption" (New York's served load, imports included); `gwp_horizon` is 20 or 100
years; `biogenic_co2`, `upstream` and `ch4_n2o` say whether biogenic stack CO2, upstream emissions and CH4 and N2O
count. With `ch4_n2o` false only CO2 counts, so upstream CH4 counts only when both `upstream` and `ch4_n2o` are true.
"""
struct Convention
    name::String
    scope::String
    gwp_horizon::Int
    biogenic_co2::Bool
    upstream::Bool
    ch4_n2o::Bool
    function Convention(name, scope, gwp_horizon, biogenic_co2, upstream, ch4_n2o)
        scope in ("production", "consumption") ||
            throw(ArgumentError("convention $name: scope must be production or consumption, not $scope"))
        haskey(GWP, gwp_horizon) ||
            throw(ArgumentError("convention $name: gwp_horizon must be 20 or 100, not $gwp_horizon"))
        return new(String(name), String(scope), gwp_horizon, biogenic_co2, upstream, ch4_n2o)
    end
end

# The conventions co2_accounting applies by default; the script prints the first. A new convention is one more line
# here, or a vector of Conventions passed to co2_accounting as `conventions`.
const DEFAULT_CONVENTIONS = [
    # This study's: biogenic CO2 counts, with stack CH4 and N2O at 100 years and no upstream emissions
    Convention("study", "consumption", 100, true, false, true),
    # The CLCPA as amended in 2026: 100-year GWP; biogenic CO2 is reported separately (ECL 75-0105(2)(f)), so it is
    # left out; the out-of-state upstream emissions of imported fuels are left out, and since the model cannot split
    # upstream emissions between New York and other states, no upstream emissions count
    Convention("clcpa_2026", "consumption", 100, false, false, true),
    # The CLCPA of 2019 and 6 NYCRR Part 496, gross: 20-year GWP, with upstream emissions and biogenic CO2, which DEC
    # counts in the gross total that the 2030 and 2050 limits apply to
    Convention("clcpa_2019", "consumption", 20, true, true, true),
    # The same without biogenic CO2, which DEC's net total omits (the model has no sinks to subtract)
    Convention("clcpa_2019_net", "consumption", 20, false, true, true),
    Convention("co2_stack", "consumption", 100, false, false, false),
    # New York's units only: source-based, as RGGI counts emissions
    Convention("source_based", "production", 100, false, false, false),
]

# The weight of each of COMPONENTS in a convention's CO2e
function component_weights(c::Convention)
    gwp = GWP[c.gwp_horizon]
    return Dict("fossil_co2" => 1.0, "biogenic_co2" => c.biogenic_co2 ? 1.0 : 0.0,
                "ch4" => c.ch4_n2o ? gwp.ch4 : 0.0, "n2o" => c.ch4_n2o ? gwp.n2o : 0.0,
                "upstream_co2" => c.upstream ? 1.0 : 0.0, "upstream_ch4" => c.upstream && c.ch4_n2o ? gwp.ch4 : 0.0)
end

"""
    check_upstream(upstream; source="upstream")

Stops with an error unless each fuel of `upstream` (fuel => `(co2=, ch4=)`, kg per MMBtu) is one that ACORN names, a
key of STACK_CH4_N2O_KG_PER_MMBTU, and its factors are finite and at least 0.
"""
function check_upstream(upstream; source="upstream")
    for (fuel, f) in upstream
        haskey(STACK_CH4_N2O_KG_PER_MMBTU, fuel) ||
            error("$source: ACORN names no fuel $(repr(fuel)); its fuels are " *
                  join(sort(collect(keys(STACK_CH4_N2O_KG_PER_MMBTU))), ", "))
        for gas in (:co2, :ch4)
            x = getproperty(f, gas)
            x isa Real && isfinite(x) && x >= 0 ||
                error("$source: the upstream $gas factor of $fuel must be a finite number of at least 0, not $x")
        end
    end
    return upstream
end

# A number in a cell of an upstream factor file
function _factor(path, row, fuel, col, v)
    (ismissing(v) || isempty(strip(v))) && error("$path, row $row ($fuel): $col is blank")
    x = tryparse(Float64, strip(v))
    x === nothing && error("$path, row $row ($fuel): $col is not a number: $v")
    return x
end

"""
    read_upstream(path) -> Dict{String, NamedTuple}

Upstream emission factors from a CSV file with the columns `fuel` (one of the fuels ACORN names, as in zonal.nc's fuel
dimension), `co2_kg_per_mmbtu` and `ch4_kg_per_mmbtu`: the CO2 and CH4 emitted before the stack, per MMBtu burned. The
fuel names are stripped of spaces; each fuel may appear once, and [`check_upstream`](@ref) checks the factors.
"""
function read_upstream(path::AbstractString)
    df = CSV.read(path, DataFrame; types=String)
    missing_cols = setdiff(["fuel", "co2_kg_per_mmbtu", "ch4_kg_per_mmbtu"], names(df))
    isempty(missing_cols) || error("$path lacks the columns $(join(missing_cols, ", "))")
    factors = Dict{String, NamedTuple{(:co2, :ch4), Tuple{Float64, Float64}}}()
    for (row, r) in enumerate(eachrow(df))
        fuel = String(strip(coalesce(r.fuel, "")))
        isempty(fuel) && error("$path, row $row: the fuel is blank")
        haskey(factors, fuel) && error("$path names the fuel $fuel more than once")
        factors[fuel] = (co2=_factor(path, row, fuel, "co2_kg_per_mmbtu", r.co2_kg_per_mmbtu),
                         ch4=_factor(path, row, fuel, "ch4_kg_per_mmbtu", r.ch4_kg_per_mmbtu))
    end
    return check_upstream(factors; source=path)
end

# A zonal.nc array with time first, as xarray reads it (NCDatasets reverses the dimensions), in Float64
function _zonal_array(ds, name)
    a = Array(ds[name].var)
    return Float64.(ndims(a) > 1 ? permutedims(a, ndims(a):-1:1) : a)
end

# The run's neighbors option from timing.json beside zonal.nc, or nothing
function _neighbors_option(dir)
    path = joinpath(dir, "timing.json")
    isfile(path) || return nothing
    n = get(get(JSON.parsefile(path), "options", Dict()), "neighbors", nothing)
    return n isa AbstractString ? String(n) : nothing
end

"""
    regional_co2_results(dir; storage_efficiency=STORAGE_EFFICIENCY, upstream=Dict()) -> NamedTuple

Attribute the emissions embodied in New York's consumption in the ACORN results in `dir`, from `<dir>/zonal.nc`, with
[`regional_co2`](@ref), once for each of `COMPONENTS`, in tonnes of each gas:

- `fossil_co2`: the units' stack CO2, `co2_t`;
- `biogenic_co2`: their biogenic stack CO2, `co2_biogenic_t` (0 if the file has no such variable);
- `ch4`, `n2o`: their stack CH4 and N2O, `fuel_mmbtu` times STACK_CH4_N2O_KG_PER_MMBTU (kg per MMBtu);
- `upstream_co2`, `upstream_ch4`: the CO2 and CH4 emitted before the stack, `fuel_mmbtu` times `upstream[fuel]`
  (a NamedTuple `(co2=, ch4=)`, kg per MMBtu, which [`check_upstream`](@ref) checks); 0 for a fuel without factors.

The neighbors' fuel goes through the same factors, so each partner's imports carry its own CH4, N2O and upstream
emissions.

The pool is New York's zones (`zone_in_new_york` 1) and the transit areas: the zones outside New York with no
generation and no load in any hour, such as the external areas of a run with `external_buses`, which only pass power
on. Its generation, emissions, storage and Sources are its zones' sums, and its served load their `load_after_flex_mw`
less `unserved_mw`.

Every other zone or region joined to the pool by a branch or link is a partner. Its net flow into the pool is
`flow_mw` summed over the zone pairs that join it to the pool; the positive part is an import, the negative part an
export. For each component, a partner's imports carry its units' emissions over their generation in the hour (0 in
an hour with no generation); storage is in neither.

The Sources are one more partner, from `source_import_mw` and `source_export_mw` summed over the pool, at an
intensity of 0 in every component: "HQ" in a run with `neighbors: "nodes"` (Hydro-Québec is the only Source left),
and "Sources" otherwise, whose emissions the model does not represent. The option comes from `timing.json` beside
`zonal.nc`; without it, a run with load outside the pool is taken to have `neighbors: "nodes"`.

The pool's storage is one stock per storage type, with the efficiencies in `storage_efficiency`. The function stops
with an error if a stock's energy differs from its charging and discharging at those efficiencies by more than
`STORAGE_ENERGY_TOLERANCE` (1 MWh) in an hour. When the reference zone is in the pool, the reference bus's unserved
slack is taken from the served load and its excess slack leaves the pool as excess.

Returns a NamedTuple: `time`, `zones`, `in_ny`, `transit` (the transit areas), `regions_outside` (the zones that are
neither), `partners`, `mode` ("nodes" or "sources"), `storage_types`, `upstream`, `components` (those written hourly:
`fossil_co2`, `ch4` and `n2o`, with `biogenic_co2` if the file has `co2_biogenic_t` and the upstream gases with a
factor above 0), `ny_generation_mw`, `served_load_mw`, the partners' `import_mw` and `export_mw`, and `by_component`:
for each of `COMPONENTS`, `regional_co2`'s result with `ny_production_t` (hours), `region_production_t` (hours ×
`regions_outside`) and `partner_intensity`. `checks` holds the largest balance residual of the pool (MW) and the
largest storage energy residual (MWh).
"""
function regional_co2_results(dir::AbstractString; storage_efficiency=STORAGE_EFFICIENCY,
                              upstream::AbstractDict=Dict{String, Any}())
    check_upstream(upstream)
    path = joinpath(dir, "zonal.nc")
    z = NCDatasets.NCDataset(path) do ds
        arr(name) = _zonal_array(ds, name)
        (; time=collect(ds["time"][:]), zones=String.(ds["zone"][:]), in_ny=ds["zone_in_new_york"][:] .== 1,
         storage_types=String.(ds["storage_type"][:]), fuels=String.(ds["fuel"][:]),
         pair_from=String.(ds["zone_pair_from"][:]), pair_to=String.(ds["zone_pair_to"][:]),
         reference_zones=String(get(ds.attrib, "reference_zones", "")),
         generation=dropdims(sum(arr("generation_mw"); dims=3); dims=3), co2=arr("co2_t"),
         co2_biogenic=haskey(ds, "co2_biogenic_t") ? arr("co2_biogenic_t") : nothing, fuel_mmbtu=arr("fuel_mmbtu"),
         load=arr("load_mw"), flow=arr("flow_mw"), load_after_flex=arr("load_after_flex_mw"),
         unserved=arr("unserved_mw"), slack_up=arr("reference_bus_unserved_mw"),
         slack_down=arr("reference_bus_excess_mw"), charge=arr("storage_charge_mw"),
         discharge=arr("storage_discharge_mw"), energy=arr("storage_energy_mwh"),
         source_import=arr("source_import_mw"), source_export=arr("source_export_mw"))
    end
    for (name, a) in (("generation_mw", z.generation), ("co2_t", z.co2), ("co2_biogenic_t", z.co2_biogenic),
                      ("fuel_mmbtu", z.fuel_mmbtu))
        a !== nothing && any(isnan, a) && error("$path: $name has NaN values")
    end
    T, N = length(z.time), length(z.zones)
    any(z.in_ny) || error("$path has no zone with zone_in_new_york 1")

    # The pool: New York's zones and the transit areas
    quiet(a, i) = all(==(0), selectdim(a, 2, i))
    transit = [!z.in_ny[i] && quiet(z.generation, i) && quiet(z.load, i) for i in 1:N]
    pool = z.in_ny .| transit
    members, outside = findall(pool), findall(.!pool)
    poolsum(a) = vec(sum(a[:, members]; dims=2))

    option = _neighbors_option(dir)
    mode = option !== nothing ? option : (any(i -> any(>(0), @view z.load[:, i]), outside) ? "nodes" : "sources")

    # Partners: the zones and regions joined to the pool, then the Sources
    net = Dict{String, Vector{Float64}}()
    for (p, (a, b)) in enumerate(zip(z.pair_from, z.pair_to))
        ia, ib = findfirst(==(a), z.zones), findfirst(==(b), z.zones)
        (ia === nothing || ib === nothing) && error("$path: the zone pair $a->$b names a zone it does not have")
        pool[ia] == pool[ib] && continue
        # flow_mw is positive from a to b: into the pool when b is in it
        partner, sign = pool[ia] ? (b, -1.0) : (a, 1.0)
        net[partner] = get(net, partner, zeros(T)) .+ sign .* z.flow[:, p]
    end
    regions = [zn for zn in z.zones[outside] if haskey(net, zn)]
    partners = vcat(regions, mode == "nodes" ? "HQ" : "Sources")
    K = length(partners)
    import_mw, export_mw = zeros(T, K), zeros(T, K)
    for (k, r) in enumerate(regions)
        import_mw[:, k] .= max.(net[r], 0.0)
        export_mw[:, k] .= max.(.-net[r], 0.0)
    end
    import_mw[:, K] .= max.(poolsum(z.source_import), 0.0)
    export_mw[:, K] .= max.(poolsum(z.source_export), 0.0)

    # The pool's storage, one stock per type
    storage, storage_types = StorageStock[], String[]
    energy_residual = 0.0
    for (s, st) in enumerate(z.storage_types)
        ch, dis, en = poolsum(z.charge[:, :, s]), poolsum(z.discharge[:, :, s]), poolsum(z.energy[:, :, s])
        any(!=(0), ch) || any(!=(0), dis) || any(!=(0), en) || continue
        haskey(storage_efficiency, st) || error("no efficiencies for storage type $st (storage_efficiency)")
        ηc, ηd = storage_efficiency[st]
        push!(storage, StorageStock(ch, dis, en, ηc, ηd))
        push!(storage_types, st)
        for t in 2:T
            energy_residual = max(energy_residual, abs(en[t] - en[t - 1] - ηc * ch[t] + dis[t] / ηd))
        end
    end
    energy_residual > STORAGE_ENERGY_TOLERANCE &&
        error("$path: New York's stored energy differs from its charging and discharging by up to " *
              "$(round(energy_residual; sigdigits=3)) MWh in an hour; does storage_efficiency match the model's " *
              "efficiencies?")

    served = poolsum(z.load_after_flex .- z.unserved)
    excess = zeros(T)
    ref = [r for r in split(z.reference_zones, ",") if !isempty(r)]
    if any(r -> (i = findfirst(==(r), z.zones)) !== nothing && pool[i], ref)
        length(ref) > 1 && (any(!=(0), z.slack_up) || any(!=(0), z.slack_down)) &&
            @warn "$path has several reference zones ($(z.reference_zones)); its reference-bus slacks are counted " *
                  "in New York"
        served .-= z.slack_up
        excess .+= z.slack_down
    end

    # Each component's emissions by zone (hours × zones), in tonnes. check_upstream has stopped on any fuel ACORN
    # doesn't name; a known fuel that this run doesn't burn only warns.
    for (f, fuel) in enumerate(z.fuels)
        haskey(STACK_CH4_N2O_KG_PER_MMBTU, fuel) || all(==(0), z.fuel_mmbtu[:, :, f]) ||
            error("$path burns $fuel, which has no CH4 and N2O factors (STACK_CH4_N2O_KG_PER_MMBTU)")
    end
    unused = setdiff(keys(upstream), z.fuels)
    isempty(unused) ||
        @warn "$path burns none of $(join(sort(collect(unused)), ", ")), which have upstream factors; its fuels are " *
              "$(join(z.fuels, ", "))"
    stack(fuel, gas) = haskey(STACK_CH4_N2O_KG_PER_MMBTU, fuel) ? getproperty(STACK_CH4_N2O_KG_PER_MMBTU[fuel], gas) :
                       0.0
    up(fuel, gas) = haskey(upstream, fuel) ? Float64(getproperty(upstream[fuel], gas)) : 0.0
    function per_fuel(kg_per_mmbtu)
        out = zeros(T, N)
        for (f, fuel) in enumerate(z.fuels)
            kg = kg_per_mmbtu(fuel)
            kg == 0 || (out .+= z.fuel_mmbtu[:, :, f] .* (kg / 1000))
        end
        return out
    end
    emissions = Dict("fossil_co2" => z.co2, "biogenic_co2" => something(z.co2_biogenic, zeros(T, N)),
                     "ch4" => per_fuel(f -> stack(f, :ch4)), "n2o" => per_fuel(f -> stack(f, :n2o)),
                     "upstream_co2" => per_fuel(f -> up(f, :co2)), "upstream_ch4" => per_fuel(f -> up(f, :ch4)))
    components = ["fossil_co2"]
    z.co2_biogenic !== nothing && push!(components, "biogenic_co2")
    push!(components, "ch4", "n2o")
    any(f -> up(f, :co2) > 0, keys(upstream)) && push!(components, "upstream_co2")
    any(f -> up(f, :ch4) > 0, keys(upstream)) && push!(components, "upstream_ch4")

    generation = poolsum(z.generation)
    by_component = Dict{String, Any}()
    for c in COMPONENTS
        em = emissions[c]
        intensity = zeros(T, K)
        for (k, r) in enumerate(regions)
            i = findfirst(==(r), z.zones)
            intensity[:, k] .= [g > 0 ? v / g : 0.0 for (v, g) in zip(em[:, i], z.generation[:, i])]
        end
        res = regional_co2(generation, poolsum(em), served; partners, import_mw, export_mw,
                           partner_intensity=intensity, region=NY_ORIGIN, storage, excess_mw=excess)
        by_component[c] = merge(res, (; ny_production_t=poolsum(em), region_production_t=em[:, outside],
                                      partner_intensity=intensity))
    end
    checks = (; balance_residual_mw=maximum(abs, by_component["fossil_co2"].balance_residual_mw; init=0.0),
              storage_energy_residual_mwh=energy_residual)
    return (; time=z.time, zones=z.zones, in_ny=z.in_ny, transit=z.zones[transit], regions_outside=z.zones[outside],
            partners, mode, storage_types, upstream, components, ny_generation_mw=generation, served_load_mw=served,
            import_mw, export_mw, by_component, checks)
end

# The upstream factors as one cell of co2_summary.csv
_upstream_text(upstream) = isempty(upstream) ? "none" :
    join(["$(f)=$(u.co2),$(u.ch4)" for (f, u) in sort(collect(upstream); by=first)], "; ")

"""
    co2_summary(res) -> DataFrame

One row of totals over the hours of [`regional_co2_results`](@ref)'s result `res`. For each component `c` of
`COMPONENTS`, in tonnes of its gas:

- `ny_production_<c>_t` and `production_<c>_<region>_t` for each zone or region outside the pool;
- `imported_<c>_<partner>_t` for each partner;
- `ny_consumption_<c>_t`, `ny_consumption_<c>_from_<origin>_t` for each origin, `ny_consumption_<c>_external_t` (the
  partners' part) and `ny_consumption_<c>_external_share` (as a fraction of the total);
- `ny_<c>_exported_t`, New York's own emissions in its exports to all partners, and `exported_<c>_to_<partner>_t` (all
  origins);
- `storage_<c>_start_t`, `storage_<c>_end_t` and `storage_<c>_change_from_<origin>_t`;
- `excess_<c>_t`, `unattributed_<c>_t` and `conservation_residual_<c>_t`: New York's and the imported emissions, less
  consumption, exports, excess, unattributed emissions and the change in the storage stock.

Also: `hours`, `ny_generation_mwh`, `ny_served_load_mwh`, `import_<partner>_mwh` and `export_<partner>_mwh`,
`sources_emissions` ("not modeled" with `neighbors: "sources"`, "0 (HQ)" with `"nodes"`), `upstream` (the factors,
kg CO2 and CH4 per MMBtu, or "none"), `max_balance_residual_mw` and `max_storage_energy_residual_mwh`.
"""
function co2_summary(res)
    total(a) = sum(a; init=0.0)
    row = Pair{String, Any}["hours" => length(res.time), "ny_generation_mwh" => total(res.ny_generation_mw),
                            "ny_served_load_mwh" => total(res.served_load_mw)]
    for (k, p) in enumerate(res.partners)
        push!(row, "import_$(p)_mwh" => total(res.import_mw[:, k]), "export_$(p)_mwh" => total(res.export_mw[:, k]))
    end
    push!(row, "sources_emissions" => res.mode == "nodes" ? "0 (HQ)" : "not modeled",
          "upstream" => _upstream_text(res.upstream))
    for c in COMPONENTS
        r = res.by_component[c]
        ri = Dict(o => i for (i, o) in enumerate(r.origins))
        push!(row, "ny_production_$(c)_t" => total(r.ny_production_t))
        for (j, zn) in enumerate(res.regions_outside)
            push!(row, "production_$(c)_$(zn)_t" => total(r.region_production_t[:, j]))
        end
        for (k, p) in enumerate(res.partners)
            push!(row, "imported_$(c)_$(p)_t" => total(r.imported_co2_t[:, k]))
        end
        consumption = vec(sum(r.consumption_co2_t; dims=1))
        external = total(consumption[i] for (i, o) in enumerate(r.origins) if o in res.partners)
        push!(row, "ny_consumption_$(c)_t" => total(consumption))
        for (i, o) in enumerate(r.origins)
            push!(row, "ny_consumption_$(c)_from_$(o)_t" => consumption[i])
        end
        push!(row, "ny_consumption_$(c)_external_t" => external,
              "ny_consumption_$(c)_external_share" => total(consumption) > 0 ? external / total(consumption) : 0.0)
        push!(row, "ny_$(c)_exported_t" => total(r.export_co2_t[:, :, ri[NY_ORIGIN]]))
        for (k, p) in enumerate(res.partners)
            push!(row, "exported_$(c)_to_$(p)_t" => total(r.export_co2_t[:, k, :]))
        end
        start_stock = vec(sum(r.storage_initial_co2_t; dims=1))
        end_stock = isempty(r.storage_co2_t) ? zeros(length(r.origins)) : vec(sum(r.storage_co2_t[end, :, :]; dims=1))
        push!(row, "storage_$(c)_start_t" => total(start_stock), "storage_$(c)_end_t" => total(end_stock))
        for (i, o) in enumerate(r.origins)
            push!(row, "storage_$(c)_change_from_$(o)_t" => end_stock[i] - start_stock[i])
        end
        push!(row, "excess_$(c)_t" => total(r.excess_co2_t), "unattributed_$(c)_t" => total(r.unattributed_co2_t))
        push!(row, "conservation_residual_$(c)_t" =>
                   total(r.ny_production_t) + total(r.imported_co2_t) - total(consumption) - total(r.export_co2_t) -
                   total(r.excess_co2_t) - total(r.unattributed_co2_t) - (total(end_stock) - total(start_stock)))
    end
    push!(row, "max_balance_residual_mw" => res.checks.balance_residual_mw,
          "max_storage_energy_residual_mwh" => res.checks.storage_energy_residual_mwh)
    return DataFrame([k => [v] for (k, v) in row])
end

"""
    co2_hourly(res) -> DataFrame

One row per hour of [`regional_co2_results`](@ref)'s result `res`: `DateTime`, `ny_served_load_mw`, each partner's
`ny_import_<partner>_mw` and `ny_export_<partner>_mw`, and for each component `c` in `res.components`, in tonnes of
its gas: `ny_intensity_<c>_t_per_mwh` (x(t)), `ny_consumption_<c>_t` and `ny_consumption_<c>_from_<origin>_t`, each
partner's `intensity_<c>_<partner>_t_per_mwh`, and `ny_storage_<c>_<type>_t`, each stock at the end of the hour.
"""
function co2_hourly(res)
    cols = Pair{String, Any}["DateTime" => res.time, "ny_served_load_mw" => res.served_load_mw]
    for (k, p) in enumerate(res.partners)
        push!(cols, "ny_import_$(p)_mw" => res.import_mw[:, k], "ny_export_$(p)_mw" => res.export_mw[:, k])
    end
    for c in res.components
        r = res.by_component[c]
        push!(cols, "ny_intensity_$(c)_t_per_mwh" => vec(sum(r.intensity; dims=2)),
              "ny_consumption_$(c)_t" => vec(sum(r.consumption_co2_t; dims=2)))
        for (i, o) in enumerate(r.origins)
            push!(cols, "ny_consumption_$(c)_from_$(o)_t" => r.consumption_co2_t[:, i])
        end
        for (k, p) in enumerate(res.partners)
            push!(cols, "intensity_$(c)_$(p)_t_per_mwh" => r.partner_intensity[:, k])
        end
        for (k, st) in enumerate(res.storage_types)
            push!(cols, "ny_storage_$(c)_$(st)_t" => vec(sum(r.storage_co2_t[:, k, :]; dims=2)))
        end
    end
    return DataFrame(cols)
end

"""
    co2_accounting(res; conventions=DEFAULT_CONVENTIONS) -> DataFrame

New York's emissions in [`regional_co2_results`](@ref)'s result `res` under each [`Convention`](@ref), one row per
convention, in t CO2e over the hours. Each convention's CO2e is a weighted sum of `COMPONENTS`: weight 1 on fossil
CO2; 1 or 0 on biogenic CO2 and on upstream CO2; the GWPs (`GWP`) or 0 on CH4 and N2O.

Columns: the convention's `convention`, `scope`, `gwp_horizon`, `biogenic_co2`, `upstream` and `ch4_n2o`;
`upstream_factors`, the upstream factors of `res` (`<fuel>=<kg CO2>,<kg CH4>` per MMBtu, or "none"); `co2e_t`,
the convention's total (New York's production with scope "production", its consumption with "consumption");
`external_co2e_t`, the part from partners (0 with scope "production"), and `external_share`, as a fraction of
`co2e_t`; then `ny_production_co2e_t`, `ny_consumption_co2e_t` and `ny_consumption_co2e_from_<origin>_t` for each
origin, under the convention's weights whatever its scope.
"""
function co2_accounting(res; conventions::AbstractVector{Convention}=DEFAULT_CONVENTIONS)
    names_ = [c.name for c in conventions]
    length(unique(names_)) == length(names_) || throw(ArgumentError("conventions need distinct names"))
    origins = res.by_component["fossil_co2"].origins
    external_origin = [o in res.partners for o in origins]
    rows = map(conventions) do conv
        w = component_weights(conv)
        production = sum(w[c] * sum(res.by_component[c].ny_production_t) for c in COMPONENTS)
        consumption = sum(w[c] .* vec(sum(res.by_component[c].consumption_co2_t; dims=1)) for c in COMPONENTS)
        total = conv.scope == "production" ? production : sum(consumption)
        external = conv.scope == "production" ? 0.0 : sum(consumption[external_origin]; init=0.0)
        row = Pair{String, Any}["convention" => conv.name, "scope" => conv.scope, "gwp_horizon" => conv.gwp_horizon,
                                "biogenic_co2" => conv.biogenic_co2, "upstream" => conv.upstream,
                                "ch4_n2o" => conv.ch4_n2o, "upstream_factors" => _upstream_text(res.upstream),
                                "co2e_t" => total, "external_co2e_t" => external,
                                "external_share" => total > 0 ? external / total : 0.0,
                                "ny_production_co2e_t" => production, "ny_consumption_co2e_t" => sum(consumption)]
        for (i, o) in enumerate(origins)
            push!(row, "ny_consumption_co2e_from_$(o)_t" => consumption[i])
        end
        DataFrame([k => [v] for (k, v) in row])
    end
    return reduce(vcat, rows)
end
