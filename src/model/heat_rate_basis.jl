# heat_rate_basis: the heating value at which the unit tables give their heat rates. ACORN's fuel prices and CO2 factors
# are per MMBtu at the higher heating value (HHV), as U.S. data give them: 40 CFR 98's table C-1, whose factors
# CO2_KG_PER_MMBTU takes (src/post_process.jl), gives them per MMBtu at the "high heat value". With "lhv", the heat
# rates are read as lower heating value (LHV) rates, and each fuel-burning unit's rates are multiplied by its fuel's
# ratio of higher to lower heating value before the model is built, so that its fuel use, fuel cost and CO2 rise by that
# ratio in the dispatch and in every output.

# Higher and lower heating values from GREET (Argonne National Laboratory), as the Hydrogen Analysis Resource Center
# publishes them in "Lower and Higher Heating Values of Fuels", the values of the page's calculator, accessed
# 18 December 2026: https://h2tools.org/hyarc/calculator-tools/lower-and-higher-heating-values-fuels. The table has no
# kerosene, which takes conventional diesel's ratio: both are distillates.
"""Natural gas: 983 Btu/scf LHV, 1,089 HHV."""
const NATURAL_GAS_HHV_PER_LHV = 1_089 / 983
"""U.S. conventional diesel, for distillate fuel oil (Fuel Oil 2) and kerosene: 128,450 Btu/gal LHV, 137,380 HHV."""
const DISTILLATE_HHV_PER_LHV = 137_380 / 128_450
"""Residual oil (Fuel Oil 6): 140,352.5 Btu/gal LHV, 150,110 HHV."""
const RESIDUAL_OIL_HHV_PER_LHV = 150_110 / 140_352.5
"""Coal (wet basis), with the characteristics GREET assumes for electric power production: 19,546,300 Btu/ton LHV,
20,608,570 HHV."""
const COAL_HHV_PER_LHV = 20_608_570 / 19_546_300

"""
Each fuel's ratio of higher to lower heating value, by its name in the unit tables. Renewable natural gas ("rng", from
`hydrogen_fuel`) takes natural gas's ratio. Hydrogen's comes from the heating values of src/queries/hydrogen_balance.jl
(61,013 and 51,585 Btu/lb, from the Alternative Fuels Data Center), which GREET's table matches (61,012.6 and 51,585.0).
"""
const HHV_PER_LHV = Dict(
    "Natural Gas" => NATURAL_GAS_HHV_PER_LHV, "NG" => NATURAL_GAS_HHV_PER_LHV, "rng" => NATURAL_GAS_HHV_PER_LHV,
    "Fuel Oil 2" => DISTILLATE_HHV_PER_LHV, "Kerosene" => DISTILLATE_HHV_PER_LHV,
    "Fuel Oil 6" => RESIDUAL_OIL_HHV_PER_LHV,
    "Coal" => COAL_HHV_PER_LHV,
    "hydrogen" => HYDROGEN_HHV_MMBTU_PER_KG / HYDROGEN_LHV_MMBTU_PER_KG,
)

"""
    heat_rate_fuel(fueltype, hydrogen_fuel)

A table's `FuelType` as HHV_PER_LHV names it: Hydrogen, in any case, becomes `hydrogen_fuel` ("hydrogen", or "rng"
when the hydrogen units burn renewable natural gas), as in the CO2 outputs.
"""
function heat_rate_fuel(fueltype, hydrogen_fuel)
    fuel = strip(string(fueltype))
    return lowercase(fuel) == "hydrogen" ? String(hydrogen_fuel) : String(fuel)
end

"""
    hhv_ratio(fueltype, basis; hydrogen_fuel="hydrogen", unit="")

The factor by which `heat_rate_basis` `basis` multiplies the heat rates of a unit burning `fueltype`: 1 with "hhv", and
the fuel's ratio of higher to lower heating value (HHV_PER_LHV) with "lhv". Stops with an error naming the fuel (and
`unit`) if "lhv" finds no ratio.
"""
function hhv_ratio(fueltype, basis; hydrogen_fuel="hydrogen", unit="")
    basis == "hhv" && return 1.0
    basis == "lhv" || error("heat_rate_basis must be \"hhv\" or \"lhv\", not $(repr(basis))")
    fuel = heat_rate_fuel(fueltype, hydrogen_fuel)
    haskey(HHV_PER_LHV, fuel) && return HHV_PER_LHV[fuel]
    error("heat_rate_basis \"lhv\": no ratio of higher to lower heating value for fuel $(repr(fuel))" *
          (isempty(unit) ? "" : " (unit $(unit))") * "; add one to HHV_PER_LHV in src/model/heat_rate_basis.jl")
end

# Multiplies column `col` of `t` by `factor`, row by row, leaving missing values as they are
function _scale_column!(t, col, factor)
    t[!, col] = [ismissing(x) ? x : Float64(x) * f for (x, f) in zip(t[!, col], factor)]
    return t
end

"""
    heat_rates_to_hhv!(t, basis; fuels, columns, hydrogen_fuel="hydrogen", units=fill("", nrow(t)))

New York's unit tables: with `basis` "lhv", multiply the heat-rate `columns` of every row of `t` (`HeatRateLM_1` and
`HeatRateLM_0` of thermal_config.csv, `hydrogen_heat_rate` of hydrogen_config.csv) by the ratio of its fuel in
`fuels`; every row burns fuel at a price, so a fuel without a ratio stops the run. With "hhv", `t` is left as it is.
"""
function heat_rates_to_hhv!(t, basis; fuels, columns, hydrogen_fuel="hydrogen", units=fill("", nrow(t)))
    basis == "hhv" && return t
    factor = [hhv_ratio(f, basis; hydrogen_fuel, unit=string(u)) for (f, u) in zip(fuels, units)]
    foreach(c -> _scale_column!(t, c, factor), columns)
    return t
end

"""
    neighbor_heat_rates_to_hhv!(th, basis; hydrogen_fuel="hydrogen")

The neighbors' thermal_config.csv (src/neighbors.jl): with `basis` "lhv", multiply `HeatRateLM_1` and `HeatRateLM_0`
of each unit that burns a priced fuel (one with a `fuel_price_column`) by its fuel's ratio, stopping if the fuel has
none. A unit with a constant marginal cost (`COST_1`, no `fuel_price_column`) whose fuel has a ratio and whose
`HeatRateLM_1` is positive, as genx-tools writes its hydrogen-fired units (`COST_1` their heat rate times the hydrogen
price), has `COST_1` multiplied too. The other constant-cost units, such as nuclear (Uranium) and biomass, whose costs
do not come from a heat rate and a fuel price, are left as they are. With "hhv", `th` is left as it is.
"""
function neighbor_heat_rates_to_hhv!(th, basis; hydrogen_fuel="hydrogen")
    basis == "hhv" && return th
    factor = ones(nrow(th))
    has_cost = hasproperty(th, :COST_1)
    for (i, r) in enumerate(eachrow(th))
        priced = !ismissing(r.fuel_price_column) && !isempty(strip(string(r.fuel_price_column)))
        fuel = heat_rate_fuel(r.FuelType, hydrogen_fuel)
        if priced
            factor[i] = hhv_ratio(r.FuelType, basis; hydrogen_fuel, unit=string(r.Name))
        elseif haskey(HHV_PER_LHV, fuel) && !ismissing(r.HeatRateLM_1) && r.HeatRateLM_1 > 0
            factor[i] = HHV_PER_LHV[fuel]
        end
    end
    _scale_column!(th, :HeatRateLM_1, factor)
    _scale_column!(th, :HeatRateLM_0, factor)
    if has_cost
        constant = [ismissing(r.fuel_price_column) || isempty(strip(string(r.fuel_price_column))) for r in eachrow(th)]
        _scale_column!(th, :COST_1, ifelse.(constant, factor, 1.0))
    end
    return th
end
