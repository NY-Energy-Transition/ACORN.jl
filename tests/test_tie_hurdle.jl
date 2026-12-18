# Tests of the tie_hurdle option's checks (src/options.jl), its border (tie_borders in src/neighbors.jl),
# branch_flow_key (src/network_options.jl), and the cost in a two-bus model solved as ACORNProblem: its objective from
# the first step, its duals and the prices they give (tie_price_row). From the repository root:
#
#     julia --project=. tests/test_tie_hurdle.jl
using Test
using CSV, DataFrames, Dates, JuMP, HiGHS, TimeSeries
using InfrastructureSystems, PowerSystems, PowerSimulations, HydroPowerSimulations
import PowerNetworkMatrices as PNM
import ACORN
import JSON
const PSY = PowerSystems
const PSI = PowerSimulations
include(joinpath(@__DIR__, "..", "src", "network_options.jl"))
include(joinpath(@__DIR__, "..", "src", "neighbors.jl"))
include(joinpath(@__DIR__, "..", "src", "year_overlap.jl"))      # hydro_periods.jl's SeriesYears
include(joinpath(@__DIR__, "..", "src", "hydro_periods.jl"))       # ACORNProblem

# New York's zones A and D, and buses of IESO, ISO-NE, PJM_East and PJM_Rest
function border_system()
    sys = PSY.System(100.0)
    areas = Dict(a => PSY.Area(a, 0.0, 0.0) for a in ("A", "D", "IESO", "ISONE", "PJM_East", "PJM_Rest"))
    foreach(a -> PSY.add_component!(sys, a), values(areas))
    buses = Dict{Int, PSY.ACBus}()
    for (n, a) in ((1, "A"), (2, "D"), (100, "IESO"), (21, "ISONE"), (124, "PJM_East"), (132, "PJM_Rest"))
        buses[n] = PSY.ACBus(; number=n, name="bus$n", available=true,
                             bustype=n == 1 ? PSY.ACBusTypes.REF : PSY.ACBusTypes.PV, angle=0.0, magnitude=1.0,
                             voltage_limits=(min=0.9, max=1.1), base_voltage=345.0, area=areas[a])
        PSY.add_component!(sys, buses[n])
    end
    line(name, f, t; available=true) = PSY.add_component!(sys, PSY.Line(; name=name, available=available,
        active_power_flow=0.0, reactive_power_flow=0.0, arc=PSY.Arc(; from=buses[f], to=buses[t]), r=0.0, x=0.01,
        b=(from=0.0, to=0.0), rating=10.0, angle_limits=PSY.MinMax((-1.5, 1.5))))
    line("A-IESO", 1, 100)              # into IESO: -1
    line("IESO-D", 100, 2)              # into New York: 1
    line("A-D", 1, 2)                   # inside New York
    line("PJME-PJMR", 124, 132)         # between two neighbor regions
    line("ISONE-PJME", 21, 124)         # between two neighbors
    line("A-ISONE", 1, 21; available=false)
    PSY.add_component!(sys, PSY.Transformer2W(; name="PJMR-D", available=true, active_power_flow=0.0,
        reactive_power_flow=0.0, arc=PSY.Arc(; from=buses[132], to=buses[2]), r=0.0, x=0.1, primary_shunt=0.0,
        rating=5.0, base_power=100.0))
    limits = PSY.MinMax((-6.6, 6.6))
    PSY.add_component!(sys, PSY.TwoTerminalGenericHVDCLine(; name="Neptune", available=true, active_power_flow=0.0,
        arc=PSY.Arc(; from=buses[124], to=buses[2]), active_power_limits_from=limits, active_power_limits_to=limits,
        reactive_power_limits_from=PSY.MinMax((0.0, 0.0)), reactive_power_limits_to=PSY.MinMax((0.0, 0.0)),
        loss=PSY.LinearCurve(0.0)))
    return sys
end

@testset "tie_borders" begin
    b = tie_borders(border_system())
    # ISO-NE's only branch to New York is unavailable, and its branch to PJM_East is not a border
    @test sort(collect(keys(b))) == ["IESO", "PJM"]
    @test b["IESO"].branches == ["A-IESO" => -1.0, "IESO-D" => 1.0]
    @test isempty(b["IESO"].links)
    # PJM is PJM_East and PJM_Rest: the line between them is inside PJM
    @test b["PJM"].branches == ["PJMR-D" => 1.0]
    @test b["PJM"].links == ["Neptune" => 1.0]
end

@testset "branch_flow_key" begin
    built = Set(["L1", "Xdouble_circuit", "T2"])
    @test branch_flow_key("L1", built) == "L1"
    @test branch_flow_key("X", built) == "Xdouble_circuit"
    @test branch_flow_key("X~2", built) == "Xdouble_circuit"
    @test branch_flow_key("Xa", built) === nothing
    @test branch_flow_key("Y", built) === nothing
end

@testset "tie_hurdle option" begin
    test_run = JSON.parsefile(joinpath(@__DIR__, "..", "runs", "test_run", "simulation.json"))
    with(changes...) = merge(test_run, Dict{String, Any}(changes...))
    @test ACORN.read_options(test_run)["tie_hurdle"] === 0.0
    nodes = with("tie_hurdle" => 2, "neighbors" => "nodes", "zonal_shedding" => true)
    @test ACORN.read_options(nodes)["tie_hurdle"] === 2.0
    @test_throws "non-negative" ACORN.read_options(with("tie_hurdle" => -1.0))
    @test_throws "non-negative" ACORN.read_options(with("tie_hurdle" => true))
    # test_run's neighbors are Sources
    @test_throws "needs neighbors" ACORN.read_options(with("tie_hurdle" => 1.0))
end

# New York's zone A (the reference bus) with a 150 MW load and a unit at 50 $/MWh, and IESO with a 20 MW load and a unit
# at 10 $/MWh, joined by one line from IESO into A. With a hurdle of 5 $/MWh, IESO serves both loads: its price is 10,
# New York's 15, and each hour costs 170 x 10 + 150 x 5 = 2,450 $.
function hurdle_model(cost)
    hours = Dates.DateTime(2019, 1, 1):Dates.Hour(1):Dates.DateTime(2019, 1, 1, 1)
    sys = PSY.System(100.0)
    buses = Dict{String, PSY.ACBus}()
    for (n, a) in ((1, "A"), (100, "IESO"))
        area = PSY.Area(a, 0.0, 0.0)
        PSY.add_component!(sys, area)
        buses[a] = PSY.ACBus(; number=n, name="bus$n", available=true,
                             bustype=n == 1 ? PSY.ACBusTypes.REF : PSY.ACBusTypes.PV, angle=0.0, magnitude=1.0,
                             voltage_limits=(min=0.9, max=1.1), base_voltage=345.0, area=area)
        PSY.add_component!(sys, buses[a])
    end
    PSY.add_component!(sys, PSY.Line(; name="IESO-A", available=true, active_power_flow=0.0, reactive_power_flow=0.0,
        arc=PSY.Arc(; from=buses["IESO"], to=buses["A"]), r=0.0, x=0.01, b=(from=0.0, to=0.0), rating=10.0,
        angle_limits=PSY.MinMax((-1.5, 1.5))))
    for (name, a, price, load) in (("G_A", "A", 50.0, 1.5), ("G_IESO", "IESO", 10.0, 0.2))
        PSY.add_component!(sys, PSY.ThermalStandard(; name=name, available=true, status=true, bus=buses[a],
            active_power=0.0, reactive_power=0.0, rating=5.0, active_power_limits=(min=0.0, max=5.0),
            reactive_power_limits=nothing, ramp_limits=(up=10.0, down=10.0),
            operation_cost=PSY.ThermalGenerationCost(; variable=PSY.FuelCurve(; value_curve=PSY.LinearCurve(10.0),
                fuel_cost=price / 10, power_units=PSY.UnitSystem.NATURAL_UNITS), fixed=0.0, start_up=0.0,
                shut_down=0.0),
            base_power=100.0, time_limits=nothing, must_run=false, prime_mover_type=PSY.PrimeMovers.CC,
            fuel=PSY.ThermalFuels.NATURAL_GAS))
        l = PSY.PowerLoad(; name="L_$a", available=true, bus=buses[a], active_power=load, reactive_power=0.0,
                          base_power=100.0, max_active_power=load, max_reactive_power=0.0)
        PSY.add_component!(sys, l)
        PSY.add_time_series!(sys, l, PSY.SingleTimeSeries("max_active_power",
            TimeSeries.TimeArray(collect(hours), ones(length(hours)));
            scaling_factor_multiplier=PSY.get_max_active_power))
    end
    PSY.transform_single_time_series!(sys, Dates.Hour(2), Dates.Hour(2))
    template = PSI.ProblemTemplate(PSI.NetworkModel(PSI.PTDFPowerModel; PTDF_matrix=PNM.PTDF(sys),
                                                    duals=[PSI.CopperPlateBalanceConstraint]))
    PSI.set_device_model!(template, PSI.DeviceModel(PSY.Line, PSI.StaticBranch; duals=[PSI.FlowRateConstraint]))
    PSI.set_device_model!(template, PSY.ThermalStandard, PSI.ThermalDispatchNoMin)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    TIE_HURDLE[] = cost
    model = PSI.DecisionModel{ACORNProblem}(template, sys;
        optimizer=JuMP.optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false), horizon=Dates.Hour(2))
    @test PSI.build!(model; output_dir=mktempdir()) == PSI.ModelBuildStatus.BUILT
    return model, sys
end

@testset "tie_hurdle in the model" begin
    model, sys = hurdle_model(5.0)
    container = PSI.get_optimization_container(model)
    jm = PSI.get_jump_model(container)
    m = PSI.get_variable(container, TieNetImport(), PSY.Area)
    x = PSI.get_variable(container, TieNetExport(), PSY.Area)
    @test axes(m, 1) == ["IESO"]
    # the cost is in the objective JuMP solves at the first step, in $ per unit of the system base
    obj = JuMP.objective_function(jm)
    @test all(JuMP.coefficient(obj, v) == 500.0 for v in vcat(vec(m.data), vec(x.data)))
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    @test JuMP.objective_value(jm) ≈ 2 * 2450 rtol = 1e-6
    @test all(JuMP.value.(m.data) .≈ 1.5) && all(abs.(JuMP.value.(x.data)) .< 1e-9)
    # the duals are recorded with the balance's, and give the prices on either side of the border
    key = PSI.ConstraintKey(TieNetFlowConstraint, PSY.Area)
    @test key in PSI.get_dual_keys(container)
    eta = PSI.get_duals(container)[key]
    lambda = JuMP.dual.(PSI.get_constraint(container, PSI.CopperPlateBalanceConstraint(), PSY.System))
    ptdf = PNM.PTDF(sys)
    buses = [1, 100]
    row = tie_price_row(tie_borders(sys)["IESO"].branches, br -> [ptdf[br, b] for b in buses])
    for t in 1:2
        lmp = (lambda[first(axes(lambda, 1)), t] .+ eta["IESO", t] .* row) ./ 100
        @test lmp ≈ [15.0, 10.0] atol = 1e-6
    end
    TIE_HURDLE[] = 0.0
end
