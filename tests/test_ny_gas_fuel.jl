# Tests of ny_gas_fuel and rng_fuel_price (src/options.jl, src/parsing_utils.jl, src/zonal_results.jl): the options'
# checks, the flat price of New York's gas units burning renewable natural gas, their FuelType, and their generation
# type and fuel in the unit catalog. From the repository root:
#
#     julia --project=. tests/test_ny_gas_fuel.jl
using Test
using CSV, DataFrames, Dates, JSON, NCDatasets, Statistics, TimeSeries
using InfrastructureSystems, PowerSystems, PowerSimulations
import ACORN
include(joinpath(@__DIR__, "..", "src", "parsing_utils.jl"))
include(joinpath(@__DIR__, "..", "src", "post_process.jl"))
include(joinpath(@__DIR__, "..", "src", "zonal_results.jl"))

const TEST_RUN = JSON.parsefile(joinpath(@__DIR__, "..", "runs", "test_run", "simulation.json"))
config_with(changes...) = merge(TEST_RUN, Dict{String, Any}(changes...))

@testset "the options" begin
    o = ACORN.read_options(TEST_RUN)
    @test o["ny_gas_fuel"] == "gas" && o["rng_fuel_price"] === nothing
    o = ACORN.read_options(config_with("ny_gas_fuel" => "rng", "rng_fuel_price" => 29.26))
    @test o["ny_gas_fuel"] == "rng" && o["rng_fuel_price"] == 29.26
    @test ACORN.read_options(config_with("ny_gas_fuel" => "rng", "rng_fuel_price" => 29))["rng_fuel_price"] == 29
    @test_throws "ny_gas_fuel \"rng\" needs rng_fuel_price" ACORN.read_options(config_with("ny_gas_fuel" => "rng"))
    @test_throws "ny_gas_fuel must be \"gas\" or \"rng\", not \"RNG\"" ACORN.read_options(
        config_with("ny_gas_fuel" => "RNG", "rng_fuel_price" => 29.26))
    for bad in (0, -1.0, true, "29.26")
        @test_throws "rng_fuel_price must be a positive number" ACORN.read_options(
            config_with("ny_gas_fuel" => "rng", "rng_fuel_price" => bad))
    end
    # a price without "rng" is ignored, with a warning; with "rng", no warning
    @test_logs (:warn, r"^rng_fuel_price applies only with ny_gas_fuel \"rng\"") ACORN.read_options(
        config_with("rng_fuel_price" => 29.26))
    @test_logs ACORN.read_options(config_with("ny_gas_fuel" => "rng", "rng_fuel_price" => 29.26))
end

@testset "the fuel price of a unit burning renewable natural gas" begin
    prices = DataFrame(NG_J=[3.0, 5.0, 4.0], FO2_DSNY=[18.0, 18.5, 19.0])
    curve, price = _add_fuel_cost(7.0, 50.0, "J", "rng", 100.0, prices; rng_price=29.26)
    @test price == fill(29.26, 3)
    @test curve == LinearCurve(7.0, 50.0)
    @test _add_fuel_cost(7.0, 50.0, "J", "rng", 100.0, prices; rng_price=29)[2] == fill(29.0, 3)
    # the other fuels keep their zone's price, with or without rng_price
    @test _add_fuel_cost(7.0, 50.0, "J", "Natural Gas", 100.0, prices; rng_price=29.26)[2] == prices.NG_J
    @test _add_fuel_cost(10.0, 0.0, "J", "Fuel Oil 2", 10.0, prices)[2] == prices.FO2_DSNY
    @test_throws "needs rng_fuel_price" _add_fuel_cost(7.0, 50.0, "J", "rng", 100.0, prices)
end

# New York's thermal table as CSV.read gives it, whose FuelType is a column of short strings (InlineStrings)
thermal_table() = CSV.read(IOBuffer("""
    Name,UnitType,FuelType,zone,bus_id,Pmax,HeatRateLM_1,HeatRateLM_0
    CC_1,Combined Cycle,Natural Gas,J,1,300.0,7.0,50.0
    CT_1,Combustion Turbine,NG,K,2,50.0,10.5,0.0
    Oil_1,Combustion Turbine,Fuel Oil 2,J,1,40.0,12.0,0.0
    Coal_1,Steam Turbine,Coal,A,3,500.0,9.5,0.0
    """), DataFrame)

@testset "burn_rng!" begin
    thermal = thermal_table()
    gas = burn_rng!(thermal)
    @test gas == [true, true, false, false]
    @test thermal.FuelType == ["rng", "rng", "Fuel Oil 2", "Coal"]
    @test eltype(thermal.FuelType) == String
    @test thermal.Name == thermal_table().Name && thermal.Pmax == thermal_table().Pmax
    # a table with no gas units is left as it is
    oil = thermal_table()[3:4, :]
    @test !any(burn_rng!(oil)) && oil.FuelType == ["Fuel Oil 2", "Coal"]
end

@testset "the unit catalog" begin
    none(cols...) = DataFrame([c => [] for c in cols])
    thermal = thermal_table()
    burn_rng!(thermal)
    cat = unit_catalog(; thermal, nuclear=none(:Name, :zone, :bus_id, :Pmax),
                       hydrogen=DataFrame(name=["H2_1"], zone=["K"], bus_id=[2], pmax=[200.0],
                                          hydrogen_heat_rate=[6.08]),
                       hydro_large=none(:Name, :zone, :bus_id), hydro_cap=Dict{String, Float64}(),
                       wind=none(:Name, :zone, :bus_id, :Pmax), solar_upv=none(:Name, :zone, :bus_id, :Pmax),
                       storage=none(:Name, :zone, :bus_id, :EndCap), pumped=none(:name, :zone, :bus_id, :power_mw),
                       neighbor_units=none(:unit, :technology, :region, :bus, :pmax_mw),
                       neighbor_thermal=none(:Name, :UnitType, :FuelType, :HeatRateLM_1, :HeatRateLM_0,
                                             :fuel_price_column))
    type = Dict(zip(cat.unit, cat.type))
    fuel = Dict(zip(cat.unit, cat.fuel))
    # the gas units keep their generation type and burn rng; the hydrogen units keep hydrogen_fuel's default
    @test type["CC_1"] == "gas_cc" && type["CT_1"] == "gas_ct"
    @test fuel["CC_1"] == "rng" && fuel["CT_1"] == "rng"
    @test fuel["Oil_1"] == "Fuel Oil 2" && fuel["Coal_1"] == "Coal" && fuel["H2_1"] == "hydrogen"
    @test only(cat.heat_rate[cat.unit .== "CT_1"]) == 10.5
    # their stack CO2 is biogenic
    @test unit_co2(fuel["CC_1"], 100.0) == (fossil=0.0, biogenic=5.207)
end
