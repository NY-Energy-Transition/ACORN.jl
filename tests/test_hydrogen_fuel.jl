# Tests of hydrogen_fuel's CO2 accounting (src/post_process.jl, src/zonal_results.jl): the fossil and biogenic CO2 of
# each fuel, and the hydrogen units' fuel in the unit catalog. From the repository root:
#
#     julia --project=. tests/test_hydrogen_fuel.jl
using Test
using CSV, DataFrames, Dates, JSON, NCDatasets, Statistics, TimeSeries
using InfrastructureSystems, PowerSystems, PowerSimulations
import ACORN
include(joinpath(@__DIR__, "..", "src", "post_process.jl"))
include(joinpath(@__DIR__, "..", "src", "zonal_results.jl"))

@testset "fossil and biogenic CO2 by fuel" begin
    # 100 MMBtu of each fuel: renewable natural gas emits biogas's CO2, all of it biogenic
    @test unit_co2("Natural Gas", 100.0) == (fossil=5.306, biogenic=0.0)
    @test unit_co2("rng", 100.0) == (fossil=0.0, biogenic=5.207)
    @test unit_co2("hydrogen", 100.0) == (fossil=0.0, biogenic=0.0)
    @test unit_co2("Coal", 100.0).biogenic == 0
    @test_throws KeyError unit_co2("wood", 100.0)
end

# New York's gas and hydrogen units, and neighbor units: a hydrogen unit with a fuel price; hydrogen units with a
# constant cost and a heat rate, one with ACORN's fuel name "hydrogen" and one with genx-tools' "Hydrogen" (both
# counted as hydrogen); and a unit burning renewable natural gas at a constant cost, as genx-tools adds them
function catalog(hydrogen_fuel)
    none(cols...) = DataFrame([c => [] for c in cols])
    thermal = DataFrame(Name=["CC_1"], UnitType=["Combined Cycle"], FuelType=["NG"], zone=["J"], bus_id=[1],
                        Pmax=[300.0], HeatRateLM_1=[7.0], HeatRateLM_0=[50.0])
    hydrogen = DataFrame(name=["H2_1"], zone=["K"], bus_id=[2], pmax=[200.0], hydrogen_heat_rate=[6.08])
    names = ["PJM_h2_1", "ISONE_h2_1", "IESO_h2_1", "IESO_added_rng_ct_1"]
    neighbor_units = DataFrame(unit=names, technology=fill("thermal", 4),
                               region=["PJM_East", "ISONE", "IESO", "IESO"], bus=[3, 4, 5, 5],
                               pmax_mw=[100.0, 50.0, 80.0, 60.0])
    neighbor_thermal = DataFrame(Name=names, UnitType=["Combined Cycle", "Combined Cycle", "Combustion Turbine",
                                                       "Combustion Turbine"],
                                 FuelType=["hydrogen", "hydrogen", "Hydrogen", "rng"],
                                 HeatRateLM_1=[6.5, 6.5, 9.5, 9.7], HeatRateLM_0=zeros(4),
                                 fuel_price_column=["h2_price", missing, missing, missing])
    kw = hydrogen_fuel === nothing ? (;) : (; hydrogen_fuel)   # nothing: the default
    return unit_catalog(; thermal, nuclear=none(:Name, :zone, :bus_id, :Pmax), hydrogen,
                        hydro_large=none(:Name, :zone, :bus_id), hydro_cap=Dict{String, Float64}(),
                        wind=none(:Name, :zone, :bus_id, :Pmax), solar_upv=none(:Name, :zone, :bus_id, :Pmax),
                        storage=none(:Name, :zone, :bus_id, :EndCap), pumped=none(:name, :zone, :bus_id, :power_mw),
                        neighbor_units, neighbor_thermal, kw...)
end
fuel_of(cat) = Dict(zip(cat.unit, cat.fuel))

@testset "the hydrogen units' fuel" begin
    @test fuel_of(catalog(nothing)) == Dict("CC_1" => "Natural Gas", "H2_1" => "hydrogen", "PJM_h2_1" => "hydrogen",
                                            "ISONE_h2_1" => "hydrogen", "IESO_h2_1" => "hydrogen",
                                            "IESO_added_rng_ct_1" => "rng")
    rng = catalog("rng")
    @test fuel_of(rng) == Dict("CC_1" => "Natural Gas", "H2_1" => "rng", "PJM_h2_1" => "rng", "ISONE_h2_1" => "rng",
                               "IESO_h2_1" => "rng", "IESO_added_rng_ct_1" => "rng")
    # The units keep their generation type; only the fuel changes. A turbine burning renewable natural gas is a gas
    # turbine, and its heat rate is counted.
    type = Dict(zip(rng.unit, rng.type))
    @test type["H2_1"] == "hydrogen" && type["IESO_h2_1"] == "hydrogen" && type["IESO_added_rng_ct_1"] == "gas_ct"
    @test only(rng.heat_rate[rng.unit .== "IESO_added_rng_ct_1"]) == 9.7
    @test only(rng.heat_rate[rng.unit .== "IESO_h2_1"]) == 9.5
end

@testset "every fuel with a CO2 factor has a heating-value ratio" begin
    # so that heat_rate_basis "lhv" converts every fuel the outputs count (src/model/heat_rate_basis.jl)
    @test issubset(keys(CO2_KG_PER_MMBTU), keys(ACORN.HHV_PER_LHV))
end
