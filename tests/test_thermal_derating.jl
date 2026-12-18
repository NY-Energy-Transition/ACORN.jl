# Tests of thermal_derating (src/model/thermal_derating.jl): the option, the forced outage rates by temperature, the
# table of units to derate, their availability at a quantile, the check of the temperature series, and the limits in a
# small model with a reserve, solved with HiGHS. From the repository root:
#
#     julia --project=. tests/test_thermal_derating.jl
using Test
using DataFrames
import ACORN
import Dates
import Distributions
import HiGHS
import JuMP
import PowerSimulations as PSI
import PowerSystems as PSY
import TimeSeries

@testset "check_thermal_derating" begin
    @test ACORN.check_thermal_derating(nothing) === nothing
    @test ACORN.check_thermal_derating(false) === nothing
    @test ACORN.check_thermal_derating(0.5) === 0.5
    @test ACORN.check_thermal_derating(0.9) === 0.9
    for bad in (0, 1, 0.0, 1.0, -0.1, 1.5, true, "0.9", "false")
        @test_throws ErrorException ACORN.check_thermal_derating(bad)
    end
end

@testset "outage_rate" begin
    # Table 5's values at its temperatures
    @test ACORN.outage_rate("CC", -15) ≈ 0.149
    @test ACORN.outage_rate("CT", -10) ≈ 0.099
    @test ACORN.outage_rate("NU", 35) ≈ 0.124
    @test ACORN.outage_rate("ST", 10) ≈ 0.083
    # linear between them
    @test ACORN.outage_rate("CC", -12.5) ≈ (0.149 + 0.081) / 2
    @test ACORN.outage_rate("DS", 32) ≈ 0.143 + 0.4 * (0.175 - 0.143)
    # held at the ends of the table
    @test ACORN.outage_rate("CC", -30) ≈ 0.149
    @test ACORN.outage_rate("NU", 42) ≈ 0.124
end

thermal = DataFrame(Name=["CC_A", "CT_J", "IC_K"], UnitType=["Combined Cycle", "Combustion Turbine",
                    "Internal Combustion"], zone=["A", "J", "K"], Pmax=[400.0, 60.0, 4.0])
nuclear = DataFrame(Name=["Nuke_B"], zone=["B"], Pmax=[600.0])
hydrogen = DataFrame(name=["H2_J", "H2_G"], zone=["J", "G"], pmax=[1000.0, 100.0])
neighbor_units = DataFrame(unit=["PJMR_st", "PJME_cc", "ISONE_ct", "IESO_nu", "ISONE_wind"],
                           technology=["thermal", "thermal", "thermal", "thermal", "wind"],
                           region=["PJM_Rest", "PJM_East", "ISONE", "IESO", "ISONE"], bus=[1, 2, 3, 4, 3],
                           pmax_mw=[20_000.0, 10_000.0, 30.0, 9_000.0, 500.0])
neighbor_thermal = DataFrame(Name=["PJMR_st", "PJME_cc", "ISONE_ct", "IESO_nu"],
                             UnitType=["Steam Turbine", "Combined Cycle", "Combustion Turbine", "Nuclear"])

@testset "derating_units" begin
    u = ACORN.derating_units(; thermal, nuclear, hydrogen, neighbor_units, neighbor_thermal)
    row(name) = u[only(findall(==(name), u.unit)), :]
    @test nrow(u) == 10                                    # the wind unit is not thermal
    @test row("CC_A").type == "CC" && row("CC_A").column == "A" && row("CC_A").fleet == "NY"
    @test row("CT_J").type == "CT" && row("IC_K").type == "DS" && row("Nuke_B").type == "NU"
    # every row stands for generators of UNIT_SIZE_MW, or for one generator if it is smaller
    @test row("CC_A").unit_mw ≈ 53_400 / 224 && row("Nuke_B").unit_mw == 600.0
    @test row("H2_J").type == "CC" && row("H2_J").unit_mw ≈ 53_400 / 224
    @test row("H2_G").unit_mw == 100.0
    @test row("PJMR_st").type == "ST" && row("PJMR_st").unit_mw ≈ 119_500 / 443
    @test row("ISONE_ct").unit_mw == 30.0
    # PJM_East and PJM_Rest are one fleet; each unit keeps its region's temperature
    @test row("PJMR_st").fleet == "PJM" && row("PJME_cc").fleet == "PJM"
    @test row("PJMR_st").column == "PJM_Rest" && row("PJME_cc").column == "PJM_East"
    @test row("IESO_nu").fleet == "IESO" && row("ISONE_ct").fleet == "ISONE"
    # New York only (neighbors "sources")
    @test nrow(ACORN.derating_units(; thermal, nuclear, hydrogen)) == 6
    # combined cycles with carbon capture take the CC rates
    ccs = DataFrame(Name=["CCS_J"], UnitType=["Combined Cycle CCS"], zone=["J"], Pmax=[500.0])
    @test only(ACORN.derating_units(; thermal=ccs, nuclear=nuclear[1:0, :], hydrogen=hydrogen[1:0, :]).type) == "CC"
    # a type without rates stops the run
    odd = DataFrame(Name=["Fuel_cell"], UnitType=["Fuel Cell"], zone=["J"], Pmax=[10.0])
    @test_throws ErrorException ACORN.derating_units(; thermal=odd, nuclear=nuclear[1:0, :], hydrogen=hydrogen[1:0, :])
end

@testset "availability" begin
    u = ACORN.derating_units(; thermal, nuclear, hydrogen, neighbor_units, neighbor_thermal)
    cols = ["A", "B", "G", "J", "K", "ISONE", "IESO", "PJM_East", "PJM_Rest"]
    temps = DataFrame([c => [-20.0, -7.5, 10.0, 33.0] for c in cols])
    rate = [ACORN.outage_rate(r.type, temps[t, r.column]) for t in 1:4, r in eachrow(u)]

    # At the median each unit's share out is its rate
    @test ACORN.availability(u, temps, 0.5) ≈ 1 .- rate

    # At q = 0.9 each fleet's capacity out is its mean plus z √variance, shared in proportion to the rates
    a = ACORN.availability(u, temps, 0.9)
    z = Distributions.quantile(Distributions.Normal(), 0.9)
    for fleet in unique(u.fleet), t in 1:4
        idx = findall(==(fleet), u.fleet)
        c, s, p = u.capacity_mw[idx], u.unit_mw[idx], rate[t, idx]
        expected = min(sum(c), sum(c .* p) + z * sqrt(sum(c .* s .* p .* (1 .- p))))
        @test sum(c .* (1 .- a[t, idx])) ≈ expected
        out = 1 .- a[t, idx]
        @test out ./ p ≈ fill(out[1] / p[1], length(idx))
    end
    @test all(a .< 1 .- rate)                              # every unit is more out than at the median

    # A colder hour leaves less of a gas fleet available
    gas = DataFrame(unit=["g"], type=["CT"], column=["J"], fleet=["NY"], capacity_mw=[100.0], unit_mw=[100.0])
    @test ACORN.availability(gas, DataFrame(J=[-15.0]), 0.5)[1] < ACORN.availability(gas, DataFrame(J=[0.0]), 0.5)[1]

    # A unit's share out is at most 1, whatever the quantile
    one = DataFrame(unit=["n"], type=["NU"], column=["B"], fleet=["NY"], capacity_mw=[1000.0], unit_mw=[1000.0])
    @test 0 <= only(ACORN.availability(one, DataFrame(B=[35.0]), 0.999)) < 1 - 0.124
    @test_throws ErrorException ACORN.availability(one, DataFrame(A=[0.0]), 0.5)   # no column for B
end

@testset "attach_derating!" begin
    sys = PSY.System(100.0)
    bus = PSY.ACBus(; number=1, name="bus1", available=true, bustype=PSY.ACBusTypes.REF, angle=0.0, magnitude=1.0,
                    voltage_limits=(min=0.9, max=1.1), base_voltage=345.0)
    PSY.add_component!(sys, bus)
    for (name, pmin, must_run) in (("Nuke_B", 3.6, true), ("CC_A", 1.0, false))
        PSY.add_component!(sys, PSY.ThermalStandard(; name=name, available=true, status=true, bus=bus,
            active_power=0.0, reactive_power=0.0, rating=6.0, active_power_limits=(min=pmin, max=6.0),
            reactive_power_limits=nothing, ramp_limits=(up=0.01, down=0.01),
            operation_cost=PSY.ThermalGenerationCost(nothing), base_power=100.0, time_limits=(up=1.0, down=1.0),
            must_run=must_run, prime_mover_type=PSY.PrimeMovers.ST, fuel=PSY.ThermalFuels.NUCLEAR))
    end
    units = DataFrame(unit=["Nuke_B", "CC_A"], type=["NU", "CC"], column=["B", "A"], fleet="NY",
                      capacity_mw=600.0, unit_mw=600.0)
    hours = Dates.DateTime(2019, 1, 1):Dates.Hour(1):Dates.DateTime(2019, 1, 1, 3)
    available = [0.9 0.8; 0.95 0.85; 1.0 0.9; 0.5 0.7]
    ACORN.attach_derating!(sys, units, available, hours)
    nuke, cc = (PSY.get_component(PSY.ThermalStandard, sys, n) for n in ("Nuke_B", "CC_A"))
    @test ACORN.is_derated(nuke) && ACORN.is_derated(cc)
    @test values(PSY.get_time_series_array(PSY.SingleTimeSeries, nuke, ACORN.DERATING_SERIES)) == available[:, 1]
    # the must_run unit's floor moves to its ext; the other unit's limits stay
    @test PSY.get_active_power_limits(nuke) == (min=0.0, max=6.0)
    @test PSY.get_ext(nuke)[ACORN.FLOOR_SHARE] ≈ 0.6
    @test PSY.get_active_power_limits(cc) == (min=1.0, max=6.0)
    @test !haskey(PSY.get_ext(cc), ACORN.FLOOR_SHARE)
    @test_throws ErrorException ACORN.attach_derating!(sys, units, available[1:3, :], hours)
end

@testset "check_temperature" begin
    stamps = collect(Dates.DateTime(2019, 1, 1):Dates.Hour(1):Dates.DateTime(2019, 1, 1, 2))
    text = ["2019-01-01 00:00:00", "2019-01-01 01:00:00", "2019-01-01 02:00:00"]
    t = ACORN.check_temperature(DataFrame(datetime=text, A=[-5.0, 0.0, 3.5], J=[1, 2, 3]), stamps)
    @test names(t) == ["A", "J"] && t.A == [-5.0, 0.0, 3.5]
    @test ACORN.check_temperature(DataFrame(datetime=stamps, A=[0.0, 0.0, 0.0]), stamps).A == zeros(3)
    @test names(ACORN.check_temperature(DataFrame(A=[0.0, 0.0, 0.0]), stamps)) == ["A"]   # no datetime column
    # an overlap row from the previous year keeps its own file's label (late December 2019)
    wrap = [Dates.DateTime(2019, 12, 31, 23); stamps]
    @test nrow(ACORN.check_temperature(DataFrame(datetime=wrap, A=zeros(4)), wrap)) == 4
    @test_throws ErrorException ACORN.check_temperature(DataFrame(datetime=stamps .+ Dates.Hour(1), A=zeros(3)), stamps)
    @test_throws ErrorException ACORN.check_temperature(DataFrame(datetime=stamps[1:2], A=zeros(2)), stamps)
    @test_throws ErrorException ACORN.check_temperature(DataFrame(A=[270.0, 271.0, 272.0]), stamps)  # kelvin
    @test_throws ErrorException ACORN.check_temperature(DataFrame(A=[1.0, missing, 2.0]), stamps)
end

# A bus with load L (200 MW), an upward reserve of 20 MW that only G1 provides, and three units: G1 (cheap, floor 0.6,
# derated), G2 (more expensive than P, floor 0.6, derated) and P (no floor, not derated). G1 runs at its derated
# capacity less the reserve, and G2 at its floor times its availability.
function derating_model(available)
    hours = Dates.DateTime(2019, 1, 1):Dates.Hour(1):Dates.DateTime(2019, 1, 1, size(available, 1) - 1)
    sys = PSY.System(100.0)
    bus = PSY.ACBus(; number=1, name="bus1", available=true, bustype=PSY.ACBusTypes.REF, angle=0.0, magnitude=1.0,
                    voltage_limits=(min=0.9, max=1.1), base_voltage=345.0)
    PSY.add_component!(sys, bus)
    for (name, cost, pmin, must_run, pmax) in (("G1", 10.0, 0.6, true, 1.0), ("G2", 200.0, 0.6, true, 1.0),
                                              ("P", 100.0, 0.0, false, 5.0))
        PSY.add_component!(sys, PSY.ThermalStandard(; name=name, available=true, status=true, bus=bus,
            active_power=pmin, reactive_power=0.0, rating=pmax, active_power_limits=(min=pmin, max=pmax),
            reactive_power_limits=nothing, ramp_limits=(up=10.0, down=10.0),
            # 10 MMBtu/MWh at a fuel price of cost / 10 $/MMBtu, as ACORN's fuel-burning units are priced
            operation_cost=PSY.ThermalGenerationCost(; variable=PSY.FuelCurve(; value_curve=PSY.LinearCurve(10.0),
                fuel_cost=cost / 10, power_units=PSY.UnitSystem.NATURAL_UNITS), fixed=0.0, start_up=0.0,
                shut_down=0.0),
            base_power=100.0, time_limits=nothing, must_run=must_run, prime_mover_type=PSY.PrimeMovers.CC,
            fuel=PSY.ThermalFuels.NATURAL_GAS))
    end
    load = PSY.PowerLoad(; name="L", available=true, bus=bus, active_power=2.0, reactive_power=0.0, base_power=100.0,
                         max_active_power=2.0, max_reactive_power=0.0)
    PSY.add_component!(sys, load)
    PSY.add_time_series!(sys, load, PSY.SingleTimeSeries("max_active_power",
        TimeSeries.TimeArray(collect(hours), ones(length(hours))); scaling_factor_multiplier=PSY.get_max_active_power))
    reserve = PSY.VariableReserve{PSY.ReserveUp}(; name="Up", available=true, time_frame=60.0, requirement=0.2,
        sustained_time=3600.0, max_output_fraction=1.0, max_participation_factor=1.0, deployed_fraction=0.0)
    PSY.add_service!(sys, reserve, [PSY.get_component(PSY.ThermalStandard, sys, "G1")])
    PSY.add_time_series!(sys, reserve, PSY.SingleTimeSeries("requirement",
        TimeSeries.TimeArray(collect(hours), ones(length(hours))); scaling_factor_multiplier=PSY.get_requirement))
    units = DataFrame(unit=["G1", "G2"], type="CC", column="A", fleet="NY", capacity_mw=100.0, unit_mw=100.0)
    ACORN.attach_derating!(sys, units, available, hours)
    PSY.transform_single_time_series!(sys, Dates.Hour(length(hours)), Dates.Hour(length(hours)))

    template = PSI.ProblemTemplate(PSI.NetworkModel(PSI.CopperPlatePowerModel))
    PSI.set_device_model!(template, PSI.DeviceModel(PSY.ThermalStandard, ACORN.ThermalFullLoadDispatch;
        time_series_names=merge(PSI.get_default_time_series_names(PSY.ThermalStandard, ACORN.ThermalFullLoadDispatch),
                                Dict{Any, String}(PSI.ActivePowerTimeSeriesParameter => ACORN.DERATING_SERIES))))
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    PSI.set_service_model!(template, PSI.ServiceModel(PSY.VariableReserve{PSY.ReserveUp}, PSI.RangeReserve, "Up"))
    model = PSI.DecisionModel(template, sys; optimizer=JuMP.optimizer_with_attributes(HiGHS.Optimizer,
                                                                                     "output_flag" => false),
                              horizon=Dates.Hour(length(hours)))
    @test PSI.build!(model; output_dir=mktempdir()) == PSI.ModelBuildStatus.BUILT
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    container = PSI.get_optimization_container(model)
    power = JuMP.value.(PSI.get_variable(container, PSI.ActivePowerVariable(), PSY.ThermalStandard)) .* 100
    up = JuMP.value.(PSI.get_variable(container, PSI.ActivePowerReserveVariable(),
                                      PSY.VariableReserve{PSY.ReserveUp}, "Up")) .* 100
    return power, up
end

@testset "derating in the formulation" begin
    available = [1.0 1.0; 0.7 0.9; 0.5 0.5; 0.9 0.6]
    power, up = derating_model(available)
    for t in 1:size(available, 1)
        a1, a2 = available[t, :]
        @test up["G1", t] ≈ 20 atol = 1e-6
        # G1's output and its reserve fit in its available capacity; as the cheapest unit, G1 uses all of it
        @test power["G1", t] + up["G1", t] <= 100 * a1 + 1e-6
        @test power["G1", t] ≈ 100 * a1 - 20 atol = 1e-6
        # G2 runs at its floor share (0.6) of its available capacity, under its static 60 MW floor when part is out
        @test power["G2", t] ≈ 60 * a2 atol = 1e-6
        @test power["G1", t] + power["G2", t] + power["P", t] ≈ 200 atol = 1e-6
    end
end
