# Energy periods for large hydro (the `hydro_energy_periods` option). A unit with a column in
# hydro_periods_<YEAR>.csv may produce, in each of its periods, the energy its hourly series gives over that period, in
# any hours of the period up to its Pmax. Before the simulation, `peak_shave` splits each period's energy across the
# period's hours, giving it to the hours of highest New York net load first; each daily step may then use, within the
# day, at most the day's share (HydroDispatchRunOfRiverBudget with a 24-hour budget interval).

"""
    read_hydro_periods(path, units)

The period of every hour for each unit in `units` that has a column in `path` (hydro_periods_<YEAR>.csv: a datetime
column, then one column of integer period numbers per unit, 8,760 rows). Returns a Dict from unit name to the 8,760
period numbers.
"""
function read_hydro_periods(path, units)
    isfile(path) || error("hydro_energy_periods is true, but $path does not exist")
    df = CSV.read(path, DataFrame)
    nrow(df) == 8760 || error("$path: $(nrow(df)) rows, not 8760")
    cols = [c for c in names(df) if c != "datetime"]
    unknown = setdiff(cols, units)
    isempty(unknown) || error("$path: columns $(unknown) are not large hydro units of hydro_config.csv")
    return Dict(c => Int.(df[!, c]) for c in cols)
end

"""
    period_energy(cf, pmax, period)

The energy (MWh) of each period: the sum over the period's hours of the hourly capacity factor `cf` times `pmax`.
Returns a Dict from period number to (hours, energy).
"""
function period_energy(cf, pmax, period)
    out = Dict{Int, Tuple{Vector{Int}, Float64}}()
    for p in unique(period)
        h = findall(==(p), period)
        out[p] = (h, pmax * sum(cf[h]))
    end
    return out
end

"""
    peak_shave(net, energy, cap)

Split `energy` (MWh) across the hours of `net` (MW), at most `cap` MW in any hour: hour t gets clamp(net[t] - L, 0,
cap), with the level L chosen so that the hours sum to `energy`. The hours of highest net load get the most.
"""
function peak_shave(net, energy, cap)
    n = length(net)
    energy <= 0 && return zeros(n)
    energy > cap * n * (1 + 1e-9) && error("energy $(energy) MWh exceeds $(cap) MW over $(n) hours")
    energy >= cap * n && return fill(cap, n)
    total(level) = sum(clamp.(net .- level, 0.0, cap))
    lo, hi = minimum(net) - cap, maximum(net)          # total(lo) = cap * n > energy >= 0 = total(hi)
    while hi - lo > 1e-7
        mid = (lo + hi) / 2
        total(mid) > energy ? (lo = mid) : (hi = mid)
    end
    return clamp.(net .- (lo + hi) / 2, 0.0, cap)
end
