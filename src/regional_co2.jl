# CO2 attribution for one region of a power-system simulation: the CO2 embodied in the region's consumption, by
# origin, from average intensities. It takes plain hourly arrays, so it can be applied to other simulations' results
# that give these series; src/regional_co2_results.jl applies it to New York in ACORN's zonal.nc.

"""
    StorageStock(charge_mw, discharge_mw, energy_mwh, eta_charge, eta_discharge)

A region's storage of one type, pooled into one stock of energy and embodied CO2. `charge_mw` and `discharge_mw` are
the hourly charging and discharging (MW, on the grid side), `energy_mwh` the energy stored at the end of each hour,
and `eta_charge` and `eta_discharge` the efficiencies, so that the stored energy changes by
`eta_charge * charge - discharge / eta_discharge` in an hour.
"""
struct StorageStock
    charge_mw::Vector{Float64}
    discharge_mw::Vector{Float64}
    energy_mwh::Vector{Float64}
    eta_charge::Float64
    eta_discharge::Float64
end

# The origin of the CO2 in the storage stock at the start
const INITIAL_STOCK_ORIGIN = "initial_storage"

# Charging or discharging below minus this (MW) is an error; solvers leave smaller negatives
const NEGATIVE_TOLERANCE = 1e-6

"""
    regional_co2(generation_mw, co2_t, served_load_mw; partners, import_mw, export_mw, partner_intensity,
                 region="region", storage=StorageStock[], excess_mw=nothing, tol=1e-9) -> NamedTuple

Attribute the CO2 embodied in a region's consumption, hour by hour, from average intensities. The region is one pool
in each hour: every MWh that leaves the pool carries the pool's intensity

    x(t) = (CO2 of the region's units + CO2 of storage discharge + sum over partners of imports × partner intensity)
           / (generation + storage discharge + imports)

whatever unit, import or storage discharge supplied it: the proportional sharing of flow tracing (Bialek 1996, IEE
Proc. Gener. Transm. Distrib. 143(4):313-320), applied to the region as a whole. Imports from a partner carry the
partner's intensity in that hour, as given; power that the partner itself imported is not followed further. The CO2
is tagged by origin: the region's own units (`region`), each partner, and the storage stock at the start
(`"$(INITIAL_STOCK_ORIGIN)"`). The function is linear in the CO2 and the intensities, so other emissions of the units
(CH4, N2O or upstream emissions) can be attributed by calling it again with those in place of `co2_t` and
`partner_intensity`.

Arguments, for T hours and K partners:
- `generation_mw`, `co2_t`, `served_load_mw` (T): the region's generation (without storage), its units' CO2 and its
  served load.
- `partners` (K labels); `import_mw`, `export_mw` (T × K, MW, not negative): the imports from and exports to each
  partner; `partner_intensity` (T × K, t/MWh): the intensity of each partner's imports.
- `storage`: [`StorageStock`](@ref)s, such as one per type of storage. Charging adds its MWh times x(t) to the stock.
  Discharge takes from the stock the same share of its CO2 as of its energy: `(discharge / eta_discharge) / stored
  energy`, the stored energy being that at the start of the hour, before the hour's charging. The CO2 of the energy
  lost in charging stays in the stock, and that of the energy lost in discharging enters the pool with the discharge,
  so CO2 leaves the stock only by discharge. The energy stored at the start is assigned the first hour's intensity of
  the region's units and imports, `(co2_t + imports × partner intensity) / (generation + imports)`.
- `excess_mw` (T): other power that leaves the region without a consumer, such as a balance slack's excess.
- `tol`: in an hour whose supply is at most `tol` MW (1e-9 by default), the intensity is 0 and the hour's CO2 is
  reported as unattributed.

Returns a NamedTuple, with R origins and S stocks:
- `origins` (R): `region`, the partners, then `"$(INITIAL_STOCK_ORIGIN)"` if there is storage;
- `intensity` (T × R, t/MWh): x(t) by origin;
- `consumption_co2_t` (T × R): the CO2 embodied in served load;
- `imported_co2_t` (T × K): each partner's imports times its intensity;
- `export_co2_t` (T × K × R): the CO2 embodied in the exports to each partner;
- `storage_charge_co2_t`, `storage_discharge_co2_t`, `storage_co2_t` (T × S × R): CO2 into and out of each stock,
  and the stock at the end of the hour; `storage_initial_co2_t` (S × R): the stock at the start;
- `excess_co2_t` (T × R), `unattributed_co2_t` (T);
- `balance_residual_mw` (T): supply less demand (served load, storage charging, exports, excess), as the inputs give
  them.
"""
function regional_co2(generation_mw::AbstractVector, co2_t::AbstractVector, served_load_mw::AbstractVector;
                      partners::AbstractVector{<:AbstractString}, import_mw::AbstractMatrix,
                      export_mw::AbstractMatrix, partner_intensity::AbstractMatrix, region::AbstractString="region",
                      storage::AbstractVector{StorageStock}=StorageStock[], excess_mw=nothing, tol::Real=1e-9)
    T, K, S = length(co2_t), length(partners), length(storage)
    length(generation_mw) == T || throw(DimensionMismatch("generation_mw has $(length(generation_mw)) hours, not $T"))
    length(served_load_mw) == T ||
        throw(DimensionMismatch("served_load_mw has $(length(served_load_mw)) hours, not $T"))
    for (name, a) in (("import_mw", import_mw), ("export_mw", export_mw), ("partner_intensity", partner_intensity))
        size(a) == (T, K) || throw(DimensionMismatch("$name is $(size(a)), not ($T, $K)"))
    end
    (any(<(0), import_mw) || any(<(0), export_mw)) && throw(ArgumentError("imports and exports must not be negative"))
    for (name, a) in (("generation_mw", generation_mw), ("co2_t", co2_t), ("served_load_mw", served_load_mw),
                      ("partner_intensity", partner_intensity))
        any(isnan, a) && throw(ArgumentError("$name has NaN values"))
    end
    excess = excess_mw === nothing ? zeros(T) : excess_mw
    length(excess) == T || throw(DimensionMismatch("excess_mw has $(length(excess)) hours, not $T"))
    for (k, s) in enumerate(storage)
        length(s.charge_mw) == length(s.discharge_mw) == length(s.energy_mwh) == T ||
            throw(DimensionMismatch("storage $k's series do not all have $T hours"))
        0 < s.eta_charge <= 1 && 0 < s.eta_discharge <= 1 ||
            throw(ArgumentError("storage $k's efficiencies must be in (0, 1]"))
        (any(<(-NEGATIVE_TOLERANCE), s.charge_mw) || any(<(-NEGATIVE_TOLERANCE), s.discharge_mw)) &&
            throw(ArgumentError("storage $k charges or discharges a negative amount (below -$(NEGATIVE_TOLERANCE) MW)"))
    end
    origins = vcat(String(region), String.(partners), S > 0 ? [INITIAL_STOCK_ORIGIN] : String[])
    length(unique(origins)) == length(origins) ||
        throw(ArgumentError("the region, the partners and \"$(INITIAL_STOCK_ORIGIN)\" need distinct labels"))
    R = length(origins)

    intensity = zeros(T, R)
    consumption_co2 = zeros(T, R)
    imported_co2 = import_mw .* partner_intensity
    export_co2 = zeros(T, K, R)
    charge_co2, discharge_co2, stock_co2 = zeros(T, S, R), zeros(T, S, R), zeros(T, S, R)
    excess_co2 = zeros(T, R)
    unattributed = zeros(T)
    residual = zeros(T)

    # Energy stored at the start of hour t, from the end-of-hour energy and the hour's charging and discharging
    start_energy(s, t) = max(s.energy_mwh[t] - s.eta_charge * s.charge_mw[t] + s.discharge_mw[t] / s.eta_discharge, 0.0)
    supply(t) = generation_mw[t] + sum(s.discharge_mw[t] for s in storage; init=0.0) + sum(@view import_mw[t, :])

    # The stock at the start, at the first hour's intensity of units and imports (in the origin INITIAL_STOCK_ORIGIN)
    stock = zeros(S, R)
    if S > 0
        units_and_imports = generation_mw[1] + sum(@view import_mw[1, :])
        x1 = units_and_imports > tol ? (co2_t[1] + sum(@view imported_co2[1, :])) / units_and_imports : 0.0
        for (k, s) in enumerate(storage)
            stock[k, R] = start_energy(s, 1) * x1
        end
    end
    initial_stock = copy(stock)

    e = zeros(R)
    for t in 1:T
        fill!(e, 0.0)
        e[1] = co2_t[t]
        for k in 1:K
            e[1 + k] = imported_co2[t, k]
        end
        for (k, s) in enumerate(storage)
            drawn = s.discharge_mw[t] / s.eta_discharge
            stored = start_energy(s, t)
            share = drawn <= 0 ? 0.0 : (stored > drawn ? drawn / stored : 1.0)
            @views discharge_co2[t, k, :] .= share .* stock[k, :]
            @views stock[k, :] .-= discharge_co2[t, k, :]
            @views e .+= discharge_co2[t, k, :]
        end
        total_supply = supply(t)
        if total_supply > tol
            @views intensity[t, :] .= e ./ total_supply
        else
            unattributed[t] = sum(e)
        end
        x = @view intensity[t, :]
        @views consumption_co2[t, :] .= served_load_mw[t] .* x
        @views excess_co2[t, :] .= excess[t] .* x
        for k in 1:K
            @views export_co2[t, k, :] .= export_mw[t, k] .* x
        end
        for (k, s) in enumerate(storage)
            @views charge_co2[t, k, :] .= s.charge_mw[t] .* x
            @views stock[k, :] .+= charge_co2[t, k, :]
            @views stock_co2[t, k, :] .= stock[k, :]
        end
        residual[t] = total_supply - served_load_mw[t] - excess[t] - sum(@view export_mw[t, :]) -
                      sum(s.charge_mw[t] for s in storage; init=0.0)
    end

    return (; origins, intensity, consumption_co2_t=consumption_co2, imported_co2_t=imported_co2,
            export_co2_t=export_co2, storage_charge_co2_t=charge_co2, storage_discharge_co2_t=discharge_co2,
            storage_co2_t=stock_co2, storage_initial_co2_t=initial_stock, excess_co2_t=excess_co2,
            unattributed_co2_t=unattributed, balance_residual_mw=residual)
end
