# Tests of heat_rate_basis (src/model/heat_rate_basis.jl): each fuel's ratio of higher to lower heating value, "hhv"
# leaving the tables as they are, the conversion of New York's and the neighbors' tables with "lhv", and the errors for
# a fuel without a ratio. From the repository root:
#
#     julia --project=. tests/test_heat_rate_basis.jl
using Test
using DataFrames
import ACORN

@testset "hhv_ratio" begin
    gas = 1_089 / 983
    distillate = 137_380 / 128_450
    @test ACORN.hhv_ratio("Natural Gas", "lhv") ≈ gas
    @test ACORN.hhv_ratio("NG", "lhv") ≈ gas
    @test ACORN.hhv_ratio(" Natural Gas ", "lhv") ≈ gas
    @test ACORN.hhv_ratio("rng", "lhv") ≈ gas
    @test ACORN.hhv_ratio("Fuel Oil 2", "lhv") ≈ distillate
    @test ACORN.hhv_ratio("Kerosene", "lhv") ≈ distillate
    @test ACORN.hhv_ratio("Fuel Oil 6", "lhv") ≈ 150_110 / 140_352.5
    @test ACORN.hhv_ratio("Coal", "lhv") ≈ 20_608_570 / 19_546_300
    # hydrogen, in any case, from the heating values of the hydrogen query, which GREET's table matches
    for name in ("hydrogen", "Hydrogen", "HYDROGEN")
        @test ACORN.hhv_ratio(name, "lhv") ≈ 61_013 / 51_585
        @test isapprox(ACORN.hhv_ratio(name, "lhv"), 61_012.6 / 51_585.0; rtol=1e-5)
    end
    # hydrogen units burning renewable natural gas take natural gas's ratio
    @test ACORN.hhv_ratio("Hydrogen", "lhv"; hydrogen_fuel="rng") ≈ gas
    # every ratio is above 1 and below 1.2
    @test all(r -> 1 < r < 1.2, values(ACORN.HHV_PER_LHV))
    # "hhv" is the identity, whatever the fuel
    for fuel in ("Natural Gas", "Coal", "Hydrogen", "Uranium", "Unobtainium")
        @test ACORN.hhv_ratio(fuel, "hhv") === 1.0
    end
    # a fuel without a ratio stops "lhv", naming the fuel and the unit
    err = try
        ACORN.hhv_ratio("Unobtainium", "lhv"; unit="Plant 1")
    catch e
        e
    end
    @test err isa ErrorException
    @test occursin("\"Unobtainium\"", err.msg) && occursin("Plant 1", err.msg)
    @test_throws ErrorException ACORN.hhv_ratio("Natural Gas", "HHV")
end

@testset "heat_rates_to_hhv! (New York's tables)" begin
    thermal() = DataFrame(Name=["Gas 1", "Oil 1", "Coal 1"], FuelType=["Natural Gas", "Fuel Oil 2", "Coal"],
                          HeatRateLM_1=[7.0, 10.0, 9.5], HeatRateLM_0=[100.0, 0.0, missing])
    t = thermal()
    @test ACORN.heat_rates_to_hhv!(t, "hhv"; fuels=t.FuelType, columns=(:HeatRateLM_1, :HeatRateLM_0)) === t
    @test isequal(t, thermal())

    t = thermal()
    ACORN.heat_rates_to_hhv!(t, "lhv"; fuels=t.FuelType, columns=(:HeatRateLM_1, :HeatRateLM_0), units=t.Name)
    r = [ACORN.hhv_ratio(f, "lhv") for f in thermal().FuelType]
    @test t.HeatRateLM_1 ≈ thermal().HeatRateLM_1 .* r
    @test t.HeatRateLM_0[1:2] ≈ thermal().HeatRateLM_0[1:2] .* r[1:2]
    @test ismissing(t.HeatRateLM_0[3])
    @test t.Name == thermal().Name && t.FuelType == thermal().FuelType

    # the hydrogen table, whose units burn hydrogen or, with hydrogen_fuel "rng", renewable natural gas
    for (hf, ratio) in (("hydrogen", 61_013 / 51_585), ("rng", 1_089 / 983))
        h = DataFrame(name=["H2 1", "H2 2"], hydrogen_heat_rate=[6.08, 9.0])
        ACORN.heat_rates_to_hhv!(h, "lhv"; fuels=fill("hydrogen", nrow(h)), columns=(:hydrogen_heat_rate,),
                                 hydrogen_fuel=hf, units=h.name)
        @test h.hydrogen_heat_rate ≈ [6.08, 9.0] .* ratio
    end

    # an empty table
    e = DataFrame(Name=String[], FuelType=String[], HeatRateLM_1=Float64[], HeatRateLM_0=Float64[])
    ACORN.heat_rates_to_hhv!(e, "lhv"; fuels=e.FuelType, columns=(:HeatRateLM_1, :HeatRateLM_0))
    @test nrow(e) == 0

    # a fuel without a ratio stops the run
    t = thermal()
    t.FuelType[2] = "Wood"
    @test_throws ErrorException ACORN.heat_rates_to_hhv!(t, "lhv"; fuels=t.FuelType,
                                                         columns=(:HeatRateLM_1, :HeatRateLM_0), units=t.Name)
end

@testset "neighbor_heat_rates_to_hhv! (the neighbors' table)" begin
    # as genx-tools writes it: priced gas and coal (COST_1 0), constant-cost nuclear, biomass and hydrogen (COST_1 the
    # heat rate times the hydrogen price), a turbine added to burn renewable natural gas at a constant cost, and a
    # constant-cost hydrogen unit without a heat rate
    neighbors() = DataFrame(
        Name=["PJM gas", "PJM coal", "PJM nuclear", "ISNE biomass", "PJM hydrogen", "IESO rng ct", "ISNE hydrogen"],
        FuelType=["Natural Gas", "Coal", "Uranium", "Biomass", "Hydrogen", "rng", "Hydrogen"],
        fuel_price_column=["NG_A2E", "coal_NY", missing, missing, "", missing, missing],
        HeatRateLM_1=[7.2, 10.1, 10.4, 13.5, 6.5, 9.9, 0.0], HeatRateLM_0=[50.0, 80.0, 0.0, 0.0, 0.0, 0.0, 0.0],
        COST_1=[0.0, 0.0, 7.0, 35.0, 6.5 * 20.0, 9.9 * 29.26, 150.0])
    th = neighbors()
    @test ACORN.neighbor_heat_rates_to_hhv!(th, "hhv") === th
    @test isequal(th, neighbors())

    th = ACORN.neighbor_heat_rates_to_hhv!(neighbors(), "lhv")
    gas, coal, h2 = 1_089 / 983, 20_608_570 / 19_546_300, 61_013 / 51_585
    @test th.HeatRateLM_1 ≈ [7.2 * gas, 10.1 * coal, 10.4, 13.5, 6.5 * h2, 9.9 * gas, 0.0]
    @test th.HeatRateLM_0 ≈ [50.0 * gas, 80.0 * coal, 0.0, 0.0, 0.0, 0.0, 0.0]
    # COST_1 scales only for the constant-cost units whose cost is a heat rate times a fuel price: the hydrogen unit
    # with a heat rate and the renewable natural gas turbine
    @test th.COST_1 ≈ [0.0, 0.0, 7.0, 35.0, 6.5 * 20.0 * h2, 9.9 * 29.26 * gas, 150.0]

    # with hydrogen_fuel "rng", the hydrogen-fired unit takes natural gas's ratio
    th = ACORN.neighbor_heat_rates_to_hhv!(neighbors(), "lhv"; hydrogen_fuel="rng")
    @test th.COST_1[5] ≈ 6.5 * 20.0 * gas

    # a priced fuel without a ratio stops the run, naming the unit
    th = neighbors()
    th.FuelType[1] = "Wood"
    err = try
        ACORN.neighbor_heat_rates_to_hhv!(th, "lhv")
    catch e
        e
    end
    @test err isa ErrorException
    @test occursin("\"Wood\"", err.msg) && occursin("PJM gas", err.msg)
end
