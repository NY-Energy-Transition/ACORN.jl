# Tests of the run options (src/options.jl): the defaults, each option's check and the checks of combinations, and
# unknown and missing keys. From the repository root:
#
#     julia --project=. tests/test_options.jl
using Test
import ACORN
import JSON

const REPO = normpath(joinpath(@__DIR__, ".."))
const TEST_RUN = JSON.parsefile(joinpath(REPO, "runs", "test_run", "simulation.json"))

config_with(changes...) = merge(TEST_RUN, Dict{String, Any}(changes...))
config_without(keys...) = filter(kv -> !(kv.first in keys), TEST_RUN)
# read_options's output on stdout (its notes; warnings go to the logger)
function printed(f)
    path, io = mktemp()
    redirect_stdout(f, io)
    close(io)
    return read(path, String)
end

@testset "defaults" begin
    o = ACORN.read_options(TEST_RUN)
    @test Set(keys(o)) == Set(opt.name for opt in ACORN.OPTIONS)
    for opt in ACORN.OPTIONS
        (opt.default === ACORN.REQUIRED || haskey(TEST_RUN, opt.name)) && continue
        opt.name in ("thermal_derating", "flexible_demand") && continue
        @test o[opt.name] == opt.default
    end
    @test o["thermal_derating"] === nothing
    @test o["ny_output_floor"] === nothing
    @test o["flexible_demand"]["ev"] == (fraction=0.2, max_advance_hours=6, max_delay_hours=6)
    @test o["flexible_demand"]["res"] == (fraction=0.1, max_advance_hours=4, max_delay_hours=4)
    @test o["base_power"] === 100.0
    @test o["mip_gap"] === 0.01 && o["time_limit"] === 10000.0
    @test o["start_step"] === 1 && o["ny_load_multiplier"] === 1.0
    @test o["solver"] == "gurobi" && o["neighbors"] == "sources" && o["overlap_days"] == 0
    @test o["fuel_price_file"] == "time_series/fuelPriceWeekly_2023.csv"
    # conversions
    o = ACORN.read_options(config_with("solver" => "HiGHS", "mip_gap" => 0, "start_step" => 15.0,
                                       "ny_load_multiplier" => 2, "thermal_formulation" => "full_load_dispatch",
                                       "thermal_derating" => 0.9, "ny_output_floor" => 1))
    @test o["solver"] == "highs" && o["mip_gap"] === 0.0 && o["start_step"] === 15
    @test o["ny_load_multiplier"] === 2.0 && o["thermal_derating"] === 0.9 && o["ny_output_floor"] === 1.0
    # a default that the run could change is a copy
    o = ACORN.read_options(TEST_RUN)
    o["floor_ramp"]["nuclear"] = 1
    @test isempty(ACORN.read_options(TEST_RUN)["floor_ramp"])
end

@testset "each option's check" begin
    cases = [
        "transmission_ratings" => ("hourly", "transmission_ratings must be \"static\" or \"dynamic\""),
        "branch_flow_limits" => ("never", "branch_flow_limits must be \"auto\" or \"always\""),
        "monitored_branches" => ("some", "monitored_branches must be \"limited\" or \"all\""),
        "external_buses" => ("yes", "external_buses must be true or false"),
        "neighbors" => ("ties", "neighbors must be \"sources\" or \"nodes\""),
        "neighbor_ev" => (1, "neighbor_ev must be true or false, not 1"),
        "neighbor_renewables" => ("zone", "neighbor_renewables must be \"units\" or \"bus\", not \"zone\""),
        "tie_limits" => ("daily", "tie_limits must be \"static\" or \"hourly\""),
        "neighbor_tie_caps" => ("daily", "neighbor_tie_caps must be \"static\" or \"hourly\""),
        "source_schedules" => ("hourly", "source_schedules must be \"none\" or \"fixed\""),
        "export_price" => (-1, "export_price must be a non-negative number (\$/MWh)"),
        "ny_load_multiplier" => (-0.5, "ny_load_multiplier must be a number of at least 0, not -0.5"),
        "ny_load_multiplier" => (true, "ny_load_multiplier must be a number of at least 0, not true"),
        "flexible_demand" => (Dict("ev" => Dict("fraction" => 2)),
                              "flexible_demand.ev.fraction must be a number from 0 to 1, not 2"),
        "flexible_demand" => (Dict("pv" => Dict()), "flexible_demand: unknown component(s) pv"),
        "flexible_demand" => (Dict("res" => Dict("max_delay_hours" => 48)),
                              "flexible_demand.res.max_delay_hours must be a whole number of hours from 0 to 47"),
        "thermal_formulation" => ("uc", "thermal_formulation must be one of [\"basic_dispatch\", \"basic_uc\", " *
                                        "\"dispatch_no_min\", \"full_load_dispatch\"]"),
        "output_floor" => (0.6, "output_floor must be one of \"practice\", \"engineering\", \"none\", not 0.6; a " *
                                "fraction of Pmax for New York's nuclear units goes in ny_output_floor"),
        "ny_output_floor" => (1.5, "ny_output_floor must be a number in [0, 1], a fraction of Pmax, not 1.5"),
        "floor_ramp" => (0.25, "floor_ramp must map unit types to {\"up\": u, \"down\": d}"),
        "thermal_derating" => (1.0, "thermal_derating must be false or a quantile between 0 and 1"),
        "thermal_derating" => (true, "thermal_derating must be false or a quantile between 0 and 1"),
        "storage_discharge_cost" => (-1, "storage_discharge_cost must be a non-negative number (\$/MWh)"),
        "storage_reservation" => ("no", "storage_reservation must be true or false"),
        "hydro_energy_periods" => (1, "hydro_energy_periods must be true or false"),
        "solver" => ("cplex", "solver must be \"gurobi\" or \"highs\""),
        "overlap_days" => (40, "overlap_days must be a whole number of days from 0 to 31, not 40"),
        "overlap_days" => (2.5, "overlap_days must be a whole number of days from 0 to 31, not 2.5"),
        "warm_start" => ("yes", "warm_start must be true or false"),
        "results_detail" => ("nodal", "results_detail must be \"zonal\" or \"full\""),
        "hydrogen_fuel" => ("ammonia", "hydrogen_fuel must be \"hydrogen\" or \"rng\""),
    ]
    for (key, (value, message)) in cases
        @test_throws message ACORN.read_options(config_with(key => value))
    end
    # a value that Float64 or Int can't convert throws Julia's own error
    @test_throws MethodError ACORN.read_options(config_with("base_power" => "100"))
    @test_throws InexactError ACORN.read_options(config_with("start_step" => 1.5))
end

@testset "combinations of options" begin
    nodes = ("neighbors" => "nodes", "zonal_shedding" => true)
    @test ACORN.read_options(config_with(nodes...))["neighbors"] == "nodes"
    @test_throws "neighbors \"nodes\" needs \"zonal_shedding\": true" ACORN.read_options(
        config_with("neighbors" => "nodes"))
    @test_throws "so external_buses can't be false" ACORN.read_options(config_with(nodes..., "external_buses" => false))
    @test_throws "thermal_derating needs thermal_formulation \"full_load_dispatch\"" ACORN.read_options(
        config_with("thermal_derating" => 0.5))
    # overlap_days against horizon and interval: with horizon 48 and interval 24 the last step needs 1 day
    @test ACORN.read_options(config_with("overlap_days" => 1))["overlap_days"] == 1
    @test_throws "overlap_days (1) must be a whole number of steps of interval (36 h)" ACORN.read_options(
        config_with("overlap_days" => 1, "interval" => 36))
    @test_throws "at least 3 days with horizon 96 h and interval 24 h" ACORN.read_options(
        config_with("overlap_days" => 1, "horizon" => 96))
    # warnings and notes
    @test_logs (:warn, r"^storage_discharge_cost 0 without storage_reservation") ACORN.read_options(
        config_with("storage_discharge_cost" => 0))
    @test_logs ACORN.read_options(config_with("storage_discharge_cost" => 0, "storage_reservation" => true))
    @test_logs (:warn, r"apply only to thermal_formulation \"full_load_dispatch\"") ACORN.read_options(
        config_with("output_floor" => "none"))
    @test_logs (:warn, r"^Hard internal interfaces without zonal_shedding") ACORN.read_options(
        config_with("internal_interface_slack" => false))
    @test printed(() -> ACORN.read_options(config_with("neighbor_ev" => true))) ==
          "neighbor_ev: no neighbors' load with neighbors \"sources\", so their EV load is not read\n"
    @test printed(() -> ACORN.read_options(config_with(nodes..., "neighbor_ev" => true))) == ""
end

@testset "unknown and missing keys" begin
    @test_throws "simulation.json: unknown key \"transmision_ratings\" (did you mean \"transmission_ratings\"?)" *
                 "; docs/options.md lists the keys" ACORN.read_options(config_with("transmision_ratings" => "static"))
    @test_throws "unknown keys \"neighbour_ev\" (did you mean \"neighbor_ev\"?), \"overlap\" (did you mean " *
                 "\"overlap_days\"?)" ACORN.read_options(config_with("overlap" => 7, "neighbour_ev" => true))
    # keys that start with "_" and sim_years are accepted (test_run has both)
    @test haskey(TEST_RUN, "_comment") && haskey(TEST_RUN, "sim_years")
    @test ACORN.read_options(config_with("_note" => "anything"))["sim_years"] == TEST_RUN["sim_years"]
    @test_throws "simulation.json has no \"horizon\", which every run needs" ACORN.read_options(
        config_without("horizon"))
    @test_throws "simulation.json has no \"horizon\" or \"interval\"" ACORN.read_options(
        config_without("horizon", "interval"))
    @test_throws "has no \"fuel_price_file\"" ACORN.read_options(config_without("fuel_price_file"))
end

squeeze(text) = replace(text, r"\s+" => " ")

@testset "docs/options.md describes every option" begin
    docs = read(joinpath(REPO, "docs", "options.md"), String)
    for opt in ACORN.OPTIONS
        @test occursin("`$(opt.name)`", docs)
        @test occursin("## $(opt.section)\n", docs)
        @test !isempty(strip(opt.doc)) && !startswith(opt.doc, " ")
        # the page and the table have the same description, line breaks and indents aside
        @test occursin(squeeze(opt.doc), squeeze(docs))
    end
end
