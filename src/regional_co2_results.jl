# New York's consumption CO2 in an ACORN results folder: reads zonal.nc, attributes CO2 with regional_co2
# (src/regional_co2.jl), and builds the tables that scripts/co2_attribution.jl writes, co2_summary.csv and
# co2_hourly.csv (docs/outputs.md).

# Charging and discharging efficiencies by zonal.nc's storage_type, as FULL_SIMULATION.jl and neighbors.jl build the
# units (_add_storage): batteries 0.92 each way, pumped hydro 0.866 each way
const STORAGE_EFFICIENCY = Dict("battery" => (0.92, 0.92), "pumped_hydro" => (0.866, 0.866))

# The label of New York's own units' CO2
const NY_ORIGIN = "NY"

# A zonal.nc array with time first, as xarray reads it (NCDatasets reverses the dimensions), in Float64
function _zonal_array(ds, name)
    a = Array(ds[name].var)
    return Float64.(ndims(a) > 1 ? permutedims(a, ndims(a):-1:1) : a)
end
_zero_nan(a) = map(v -> isnan(v) ? 0.0 : v, a)

"""
    regional_co2_results(dir; storage_efficiency=STORAGE_EFFICIENCY) -> NamedTuple

Attribute the CO2 of New York's consumption in the ACORN results in `dir` with [`regional_co2`](@ref), from
`<dir>/zonal.nc`:

- New York is one pool: the zones with `zone_in_new_york` 1. Its generation and CO2 are its zones' `generation_mw`
  (all types) and `co2_t`, and its served load their `load_after_flex_mw` less `unserved_mw`.
- Each other zone or region joined to New York by a branch or link is a partner. Its net flow into New York is the sum
  of `flow_mw` over the zone pairs that join it to a New York zone; the positive part is an import, the negative part
  an export. Its imports carry its own units' intensity in the hour, `co2_t` over `generation_mw` (0 in an hour with no
  generation); storage is in neither.
- The Sources are one more partner, from `source_import_mw` and `source_export_mw` summed over New York's zones, at
  0 t/MWh: "HQ" in a run with `neighbors: "nodes"` (Hydro-Québec is the only Source left), and "Sources" otherwise,
  whose CO2 the model does not represent.
- New York's storage is one stock per storage type, with the efficiencies in `storage_efficiency`.
- The reference bus's slacks, when the reference zone is in New York: the unserved slack is taken from the served load
  and the excess slack leaves as excess.

Returns `regional_co2`'s result with `time`, `zones`, `in_ny`, `storage_types`, `mode` ("nodes" or "sources"),
`ny_generation_mw`, `ny_production_co2_t`, `served_load_mw`, the partners' `import_mw`, `export_mw` and
`partner_intensity`, `region_production_co2_t` (each zone outside New York, hours × zones) and `checks`: the largest
balance residual of New York's pool (MW) and the largest storage energy residual (MWh: the change in a stock's energy
less its charging times its efficiency, plus its discharging over its efficiency).
"""
function regional_co2_results(dir::AbstractString; storage_efficiency=STORAGE_EFFICIENCY)
    z = NCDatasets.NCDataset(joinpath(dir, "zonal.nc")) do ds
        arr(name) = _zonal_array(ds, name)
        (; time=collect(ds["time"][:]), zones=String.(ds["zone"][:]), in_ny=ds["zone_in_new_york"][:] .== 1,
         storage_types=String.(ds["storage_type"][:]), pair_from=String.(ds["zone_pair_from"][:]),
         pair_to=String.(ds["zone_pair_to"][:]), reference_zones=String(get(ds.attrib, "reference_zones", "")),
         generation=dropdims(sum(_zero_nan(arr("generation_mw")); dims=3); dims=3), co2=_zero_nan(arr("co2_t")),
         load=arr("load_mw"), flow=arr("flow_mw"), load_after_flex=arr("load_after_flex_mw"),
         unserved=arr("unserved_mw"), slack_up=arr("reference_bus_unserved_mw"),
         slack_down=arr("reference_bus_excess_mw"), charge=arr("storage_charge_mw"),
         discharge=arr("storage_discharge_mw"), energy=arr("storage_energy_mwh"),
         source_import=arr("source_import_mw"), source_export=arr("source_export_mw"))
    end
    T = length(z.time)
    ny, other = findall(z.in_ny), findall(.!z.in_ny)
    isempty(ny) && error("$(joinpath(dir, "zonal.nc")) has no zone with zone_in_new_york 1")
    nysum(a) = vec(sum(a[:, ny]; dims=2))
    mode = any(i -> any(>(0), @view z.load[:, i]), other) ? "nodes" : "sources"

    # Partners: the zones and regions joined to New York, then the Sources
    net = Dict{String, Vector{Float64}}()
    for (p, (a, b)) in enumerate(zip(z.pair_from, z.pair_to))
        ia, ib = findfirst(==(a), z.zones), findfirst(==(b), z.zones)
        (ia === nothing || ib === nothing) && error("zonal.nc's zone pair $a->$b names a zone it does not have")
        z.in_ny[ia] == z.in_ny[ib] && continue
        # flow_mw is positive from a to b: into New York when b is New York's
        partner, sign = z.in_ny[ia] ? (b, -1.0) : (a, 1.0)
        net[partner] = get(net, partner, zeros(T)) .+ sign .* z.flow[:, p]
    end
    regions = [zn for zn in z.zones[other] if haskey(net, zn)]
    source_label = mode == "nodes" ? "HQ" : "Sources"
    partners = vcat(regions, source_label)
    K = length(partners)
    import_mw, export_mw, intensity = zeros(T, K), zeros(T, K), zeros(T, K)
    for (k, r) in enumerate(regions)
        import_mw[:, k] .= max.(net[r], 0.0)
        export_mw[:, k] .= max.(.-net[r], 0.0)
        i = findfirst(==(r), z.zones)
        intensity[:, k] .= [g > 0 ? c / g : 0.0 for (c, g) in zip(z.co2[:, i], z.generation[:, i])]
    end
    import_mw[:, K] .= max.(nysum(z.source_import), 0.0)
    export_mw[:, K] .= max.(nysum(z.source_export), 0.0)

    # New York's storage, one stock per type
    storage, storage_types = StorageStock[], String[]
    energy_residual = 0.0
    for (s, st) in enumerate(z.storage_types)
        ch, dis, en = nysum(z.charge[:, :, s]), nysum(z.discharge[:, :, s]), nysum(z.energy[:, :, s])
        any(!=(0), ch) || any(!=(0), dis) || any(!=(0), en) || continue
        haskey(storage_efficiency, st) || error("no efficiencies for storage type $st (storage_efficiency)")
        ηc, ηd = storage_efficiency[st]
        push!(storage, StorageStock(ch, dis, en, ηc, ηd))
        push!(storage_types, st)
        for t in 2:T
            energy_residual = max(energy_residual, abs(en[t] - en[t - 1] - ηc * ch[t] + dis[t] / ηd))
        end
    end

    served = nysum(z.load_after_flex .- z.unserved)
    excess = zeros(T)
    ref = filter(!isempty, split(z.reference_zones, ","))
    ny_ref = [r for r in ref if (i = findfirst(==(r), z.zones)) !== nothing && z.in_ny[i]]
    if !isempty(ny_ref)
        length(ref) > 1 && (any(!=(0), z.slack_up) || any(!=(0), z.slack_down)) &&
            @warn "zonal.nc has several reference zones ($(z.reference_zones)); its reference-bus slacks are " *
                  "counted in New York"
        served .-= z.slack_up
        excess .+= z.slack_down
    end

    generation, production = nysum(z.generation), nysum(z.co2)
    res = regional_co2(generation, production, served; partners, import_mw, export_mw, partner_intensity=intensity,
                       region=NY_ORIGIN, storage, excess_mw=excess)
    checks = (; balance_residual_mw=maximum(abs, res.balance_residual_mw; init=0.0),
              storage_energy_residual_mwh=energy_residual)
    return merge(res, (; time=z.time, zones=z.zones, in_ny=z.in_ny, storage_types, mode, partners,
                       ny_generation_mw=generation, ny_production_co2_t=production, served_load_mw=served, import_mw,
                       export_mw, partner_intensity=intensity, region_production_co2_t=z.co2[:, other],
                       regions_outside=z.zones[other], checks))
end

"""
    co2_summary(res) -> DataFrame

One row of totals over the hours of [`regional_co2_results`](@ref)'s result `res` (t, unless a column says otherwise):

- `hours`; `ny_production_co2_t`, and `production_co2_<region>_t` for each zone or region outside New York;
- `ny_generation_mwh`, `ny_served_load_mwh`; `import_<partner>_mwh`, `export_<partner>_mwh` and
  `imported_co2_<partner>_t` for each partner; `sources_co2`: "not modeled" with `neighbors: "sources"`, whose
  Sources import at 0 t/MWh, and "0 (HQ)" with `"nodes"`;
- `ny_consumption_co2_t`, `ny_consumption_co2_from_<origin>_t` for each origin, `ny_consumption_external_co2_t` (the
  partners' part) and `ny_consumption_external_share`;
- `ny_co2_exported_t`, New York's own CO2 in its exports (consumed outside New York), and
  `exported_co2_to_<partner>_t` (all origins);
- `storage_co2_start_t`, `storage_co2_end_t` and `storage_co2_change_from_<origin>_t`;
- `excess_co2_t`, `unattributed_co2_t`, `conservation_residual_t` (New York's CO2 and the imported CO2 less
  consumption, exports, excess, unattributed CO2 and the change in the storage stock);
- `max_balance_residual_mw`, `max_storage_energy_residual_mwh`.
"""
function co2_summary(res)
    total(a) = sum(a; init=0.0)
    ri = Dict(o => r for (r, o) in enumerate(res.origins))
    row = Pair{String, Any}["hours" => length(res.time), "ny_production_co2_t" => total(res.ny_production_co2_t)]
    for (j, zn) in enumerate(res.regions_outside)
        push!(row, "production_co2_$(zn)_t" => total(res.region_production_co2_t[:, j]))
    end
    push!(row, "ny_generation_mwh" => total(res.ny_generation_mw), "ny_served_load_mwh" => total(res.served_load_mw))
    for (k, p) in enumerate(res.partners)
        push!(row, "import_$(p)_mwh" => total(res.import_mw[:, k]), "export_$(p)_mwh" => total(res.export_mw[:, k]),
              "imported_co2_$(p)_t" => total(res.imported_co2_t[:, k]))
    end
    push!(row, "sources_co2" => res.mode == "nodes" ? "0 (HQ)" : "not modeled")
    consumption = vec(sum(res.consumption_co2_t; dims=1))
    push!(row, "ny_consumption_co2_t" => total(consumption))
    for (r, o) in enumerate(res.origins)
        push!(row, "ny_consumption_co2_from_$(o)_t" => consumption[r])
    end
    external = total(consumption[r] for (r, o) in enumerate(res.origins) if o in res.partners)
    push!(row, "ny_consumption_external_co2_t" => external,
          "ny_consumption_external_share" => total(consumption) > 0 ? external / total(consumption) : 0.0)
    push!(row, "ny_co2_exported_t" => total(res.export_co2_t[:, :, ri[NY_ORIGIN]]))
    for (k, p) in enumerate(res.partners)
        push!(row, "exported_co2_to_$(p)_t" => total(res.export_co2_t[:, k, :]))
    end
    start_stock = vec(sum(res.storage_initial_co2_t; dims=1))
    end_stock = isempty(res.storage_co2_t) ? zeros(length(res.origins)) : vec(sum(res.storage_co2_t[end, :, :]; dims=1))
    push!(row, "storage_co2_start_t" => total(start_stock), "storage_co2_end_t" => total(end_stock))
    for (r, o) in enumerate(res.origins)
        push!(row, "storage_co2_change_from_$(o)_t" => end_stock[r] - start_stock[r])
    end
    push!(row, "excess_co2_t" => total(res.excess_co2_t), "unattributed_co2_t" => total(res.unattributed_co2_t))
    push!(row, "conservation_residual_t" =>
               total(res.ny_production_co2_t) + total(res.imported_co2_t) - total(consumption) -
               total(res.export_co2_t) - total(res.excess_co2_t) - total(res.unattributed_co2_t) -
               (total(end_stock) - total(start_stock)))
    push!(row, "max_balance_residual_mw" => res.checks.balance_residual_mw,
          "max_storage_energy_residual_mwh" => res.checks.storage_energy_residual_mwh)
    return DataFrame([k => [v] for (k, v) in row])
end

"""
    co2_hourly(res) -> DataFrame

One row per hour of [`regional_co2_results`](@ref)'s result `res`: `DateTime`, New York's intensity
(`ny_intensity_t_per_mwh`), served load, consumption CO2 in all and by origin (`consumption_co2_from_<origin>_t`),
each partner's imports, exports and intensity, and each storage type's CO2 stock at the end of the hour
(`storage_co2_<type>_t`).
"""
function co2_hourly(res)
    cols = Pair{String, Any}["DateTime" => res.time,
                             "ny_intensity_t_per_mwh" => vec(sum(res.intensity; dims=2)),
                             "ny_served_load_mw" => res.served_load_mw,
                             "ny_consumption_co2_t" => vec(sum(res.consumption_co2_t; dims=2))]
    for (r, o) in enumerate(res.origins)
        push!(cols, "consumption_co2_from_$(o)_t" => res.consumption_co2_t[:, r])
    end
    for (k, p) in enumerate(res.partners)
        push!(cols, "import_$(p)_mw" => res.import_mw[:, k], "export_$(p)_mw" => res.export_mw[:, k],
              "intensity_$(p)_t_per_mwh" => res.partner_intensity[:, k])
    end
    for (k, st) in enumerate(res.storage_types)
        push!(cols, "storage_co2_$(st)_t" => vec(sum(res.storage_co2_t[:, k, :]; dims=2)))
    end
    return DataFrame(cols)
end
