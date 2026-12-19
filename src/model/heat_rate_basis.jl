# heat_rate_basis: the heating value at which the unit tables give their heat rates, in MMBtu of fuel per MWh. ACORN's
# CO2 factors (CO2_KG_PER_MMBTU, src/post_process.jl, from the EPA GHG Emission Factors Hub) are per MMBtu at the higher
# heating value (HHV). Its fuel prices, the hydrogen units' hydrogen_fuel_price (hydrogen_config.csv) and the COST_1 of
# the neighbors' constant-cost hydrogen and renewable natural gas units are taken to be per HHV MMBtu too, as U.S. fuel
# prices are quoted; their sources do not state a basis. GenX's gas and renewable natural gas prices are those of the
# 2025 New York State Energy Plan's pathways analysis, and NYSERDA's New York State Hydrogen Assessment (April 2025,
# appendix A.3.1) converts the hydrogen burned for power to mass at hydrogen's HHV, which suggests, but does not state,
# an HHV basis for the plan's prices. With "lhv", the heat rates are read as lower heating value (LHV) rates. Each
# fuel-burning unit's rates are then multiplied by its fuel's ratio of higher to lower heating value before the model is
# built. Its fuel use, fuel cost and CO2 per MWh rise by that ratio, in the dispatch and in every output.

# Higher and lower heating values from GREET (Argonne National Laboratory), as the Hydrogen Analysis Resource Center
# publishes them in "Lower and Higher Heating Values of Fuels", the values of the page's calculator, accessed
# 18 December 2026: https://h2tools.org/hyarc/calculator-tools/lower-and-higher-heating-values-fuels. The table has no
# kerosene, which takes conventional diesel's ratio: both are distillates.
"""Natural gas: 983 Btu/scf LHV, 1,089 HHV."""
const NATURAL_GAS_HHV_PER_LHV = 1_089 / 983
"""U.S. conventional diesel, for distillate fuel oil (Fuel Oil 2) and kerosene: 128,450 Btu/gal LHV, 137,380 HHV."""
const DISTILLATE_HHV_PER_LHV = 137_380 / 128_450
"""Residual oil (Fuel Oil 6): 140,352.5 Btu/gal LHV, 150,110 HHV. GREET derives this LHV from the HHV with conventional
diesel's ratio, so the ratio is diesel's, not one measured for residual oil."""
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
of each unit priced from the fuel price file (one with a `fuel_price_column`) by its fuel's ratio, stopping if the
fuel has none. A unit without a `fuel_price_column` costs a constant `COST_1` \$/MWh. If its fuel has a ratio and its
`HeatRateLM_1` is positive, as for genx-tools' hydrogen and renewable natural gas units (whose `COST_1` is the heat
rate times the fuel price), its heat rates and `COST_1` are multiplied too. Uranium and biomass have no ratio, so
nuclear and biomass units are left as they are. With "hhv", `th` is left as it is.
"""
function neighbor_heat_rates_to_hhv!(th, basis; hydrogen_fuel="hydrogen")
    basis == "hhv" && return th
    priced = [!ismissing(c) && !isempty(strip(string(c))) for c in th.fuel_price_column]
    factor = map(eachrow(th), priced) do r, p
        p && return hhv_ratio(r.FuelType, basis; hydrogen_fuel, unit=string(r.Name))
        fuel = heat_rate_fuel(r.FuelType, hydrogen_fuel)
        return haskey(HHV_PER_LHV, fuel) && !ismissing(r.HeatRateLM_1) && r.HeatRateLM_1 > 0 ? HHV_PER_LHV[fuel] : 1.0
    end
    _scale_column!(th, :HeatRateLM_1, factor)
    _scale_column!(th, :HeatRateLM_0, factor)
    _scale_column!(th, :COST_1, ifelse.(priced, 1.0, factor))
    return th
end
