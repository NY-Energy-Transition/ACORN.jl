# Tests of full_load_dispatch's floors (src/model/full_load_dispatch.jl): reading output_floor and ny_output_floor, and
# setting the floors on a system's units. From the repository root:
#
#     julia --project=. tests/test_floors.jl
using Test
using DataFrames
import ACORN
import PowerSystems as PSY

# Two New York nuclear units and three neighbor units, one without a floor
nuclear = DataFrame(Name=["GinnaGen", "NineMilePoint2Gen"], Pmax=[581.3, 1297.2], floor_practice=[0.6, 0.6],
                    floor_engineering=[0.5, 0.5])
neighbor = DataFrame(Name=["IESO_Nuclear_1", "ISONE_nuclear_1", "ISONE_gas_1"], region=["IESO", "ISONE", "ISONE"],
                     Pmax=[3395.3, 834.9, 500.0], floor_practice=[0.7935, 0.6, missing],
                     floor_engineering=[0.6, 0.5, missing])

floor_of(t) = Dict(zip(t.unit, t.floor))
region_of(t) = Dict(zip(t.unit, t.region))

@testset "check_ny_output_floor" begin
    @test ACORN.check_ny_output_floor(nothing) === nothing
    @test ACORN.check_ny_output_floor(1) === 1.0
    @test ACORN.check_ny_output_floor(0.6) === 0.6
    @test ACORN.check_ny_output_floor(0) === 0.0
    for bad in (1.5, -0.1, "1.0", true, "practice", Dict("NY" => 1.0))
        @test_throws "ny_output_floor must be a number in [0, 1]" ACORN.check_ny_output_floor(bad)
    end
end

@testset "read_floors" begin
    # output_floor alone: each unit at its table's column
    t = ACORN.read_floors("practice", nuclear, neighbor)
    @test floor_of(t) == Dict("GinnaGen" => 0.6, "NineMilePoint2Gen" => 0.6, "IESO_Nuclear_1" => 0.7935,
                              "ISONE_nuclear_1" => 0.6)
    @test region_of(t) == Dict("GinnaGen" => "NY", "NineMilePoint2Gen" => "NY", "IESO_Nuclear_1" => "IESO",
                               "ISONE_nuclear_1" => "ISONE")
    @test floor_of(ACORN.read_floors("engineering", nuclear, neighbor))["IESO_Nuclear_1"] == 0.6
    @test nrow(ACORN.read_floors("none", nuclear, neighbor)) == 0
    @test floor_of(ACORN.read_floors("practice", nuclear)) == Dict("GinnaGen" => 0.6, "NineMilePoint2Gen" => 0.6)

    # ny_output_floor sets every New York unit's floor and leaves the neighbors' at output_floor's column
    neighbors_only(t) = Dict(u => f for (u, f) in floor_of(t) if region_of(t)[u] != "NY")
    for ny in (1.0, 0.6, 0.25)
        for set in ("practice", "engineering")
            t = ACORN.read_floors(set, nuclear, neighbor; ny_floor=ny)
            @test floor_of(t)["GinnaGen"] == ny
            @test floor_of(t)["NineMilePoint2Gen"] == ny
            @test neighbors_only(t) == neighbors_only(ACORN.read_floors(set, nuclear, neighbor))
        end
    end
    # with output_floor "none", the neighbors have no floor and New York's units have ny_output_floor's
    @test floor_of(ACORN.read_floors("none", nuclear, neighbor; ny_floor=1)) ==
          Dict("GinnaGen" => 1.0, "NineMilePoint2Gen" => 1.0)
    # a nuclear table without floor columns takes ny_output_floor too
    @test floor_of(ACORN.read_floors("practice", select(nuclear, :Name, :Pmax); ny_floor=1.0)) ==
          Dict("GinnaGen" => 1.0, "NineMilePoint2Gen" => 1.0)
    # 0 gives New York's units no floor
    @test all(!=("NY"), ACORN.read_floors("practice", nuclear, neighbor; ny_floor=0).region)

    # bad values stop the run
    @test_throws "output_floor must be one of" ACORN.read_floors(1.0, nuclear, neighbor)
    @test_throws "output_floor must be one of" ACORN.read_floors("full", nuclear, neighbor)
    @test_throws "ny_output_floor must be a number in [0, 1]" ACORN.read_floors("practice", nuclear; ny_floor=1.2)
    @test_throws "floor_practice of GinnaGen is 1.2" ACORN.read_floors("practice",
        transform(nuclear, :floor_practice => (f -> [1.2, 0.6]) => :floor_practice))
    @test_throws "GinnaGen has a floor in two tables" ACORN.read_floors("practice", nuclear,
        DataFrame(Name=["GinnaGen"], region=["ISONE"], floor_practice=[0.5]))
end

@testset "set_floors!" begin
    sys = PSY.System(100.0)
    bus = PSY.ACBus(; number=1, name="bus1", available=true, bustype=PSY.ACBusTypes.REF, angle=0.0, magnitude=1.0,
                    voltage_limits=(min=0.9, max=1.1), base_voltage=345.0)
    PSY.add_component!(sys, bus)
    for (name, pmax) in (("GinnaGen", 581.3), ("NineMilePoint2Gen", 1297.2), ("IESO_Nuclear_1", 3395.3))
        PSY.add_component!(sys, PSY.ThermalStandard(; name=name, available=true, status=true, bus=bus,
            active_power=0.0, reactive_power=0.0, rating=pmax / 100, active_power_limits=(min=0.0, max=pmax / 100),
            reactive_power_limits=nothing, ramp_limits=(up=0.01, down=0.01),
            operation_cost=PSY.ThermalGenerationCost(nothing), base_power=100.0, time_limits=(up=1.0, down=1.0),
            prime_mover_type=PSY.PrimeMovers.ST, fuel=PSY.ThermalFuels.NUCLEAR))
    end
    unit_types = DataFrame(unit=["GinnaGen", "NineMilePoint2Gen", "IESO_Nuclear_1"], type=fill("nuclear", 3))
    floors = ACORN.read_floors("practice", nuclear, neighbor[1:1, :]; ny_floor=1.0)
    rows = ACORN.set_floors!(sys, floors, unit_types; ramp=Dict("nuclear" => Dict("up" => 0.25, "down" => 0.25)))
    @test rows.unit == ["GinnaGen", "IESO_Nuclear_1", "NineMilePoint2Gen"]
    @test rows.region == ["NY", "IESO", "NY"]
    PSY.with_units_base(sys, PSY.UnitSystem.NATURAL_UNITS) do
        for name in ("GinnaGen", "NineMilePoint2Gen")
            d = PSY.get_component(PSY.ThermalStandard, sys, name)
            lim = PSY.get_active_power_limits(d)
            # a floor of 1: Pmin equals Pmax, and the output before the first step is Pmax
            @test lim.min == lim.max
            @test PSY.get_active_power(d) == lim.max
            @test PSY.get_must_run(d)
            @test 60 * PSY.get_ramp_limits(d).up ≈ 0.25 * lim.max
        end
        d = PSY.get_component(PSY.ThermalStandard, sys, "IESO_Nuclear_1")
        @test PSY.get_active_power_limits(d).min ≈ 0.7935 * 3395.3
        @test PSY.get_active_power(d) ≈ 3395.3
    end
    @test_throws "floor_ramp[\"nuclear\"]" ACORN.set_floors!(sys, floors, unit_types;
                                                             ramp=Dict("nuclear" => Dict("up" => 0.0, "down" => 0.25)))
    @test_throws "not a thermal unit" ACORN.set_floors!(sys, DataFrame(unit=["Nope"], region=["NY"], floor=[1.0]),
                                                        unit_types)
end
