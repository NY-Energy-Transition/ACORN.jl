# Tests of the run options and the input check (src/options.jl, src/inputs.jl): the defaults, each option's check and
# the checks of combinations, unknown and missing keys, the files a run reads for combinations of options, and the
# batch check (scripts/check_inputs.jl). From the repository root:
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

# A file at each path, with nothing in it
touch_all(dir, names) = (mkpath(dir); foreach(n -> touch(joinpath(dir, n)), names))
core(year) = ["$(n)_$(year).csv" for n in ACORN.CORE_SERIES]
inputs_for(config, year=1983; run_dir=joinpath(REPO, "runs", "test_run"),
           series_dir=joinpath(REPO, "time_series", "historical")) =
    ACORN.required_inputs(ACORN.read_options(config), year; run_dir, series_dir, project_dir=REPO)
reasons(files) = Dict(basename(f.path) => f.reason for f in files)

@testset "required_inputs: test_run" begin
    files = inputs_for(TEST_RUN)
    @test length(files) == length(ACORN.RUN_TABLES) + length(ACORN.CORE_SERIES) + 1 == 27
    @test isempty(ACORN.missing_inputs(files))
    @test all(f -> f.required, files)
    @test reasons(files)["fuelPriceWeekly_2023.csv"] == "fuel_price_file"
    @test reasons(files)["hvdc_config.csv"] == reasons(files)["load_ev_1983.csv"] == "every run"
    # a missing core series
    dir = mktempdir()
    touch_all(dir, filter(!=("wind_1983.csv"), core(1983)))
    absent = ACORN.missing_inputs(inputs_for(TEST_RUN; series_dir=dir))
    @test [basename(f.path) for f in absent] == ["wind_1983.csv"]
    @test sprint(ACORN.print_missing_inputs, absent) == "  every run:\n    $(joinpath(dir, "wind_1983.csv"))\n"
end

@testset "required_inputs: options that read files" begin
    files = inputs_for(config_with("transmission_ratings" => "dynamic", "tie_limits" => "hourly",
                            "source_schedules" => "fixed", "hydro_energy_periods" => true,
                            "thermal_formulation" => "full_load_dispatch", "thermal_derating" => 0.9))
    r = reasons(files)
    @test r["interface_ratings_1983.csv"] == r["line_ratings_1983.csv"] == "transmission_ratings \"dynamic\""
    @test r["tie_limits_1983.csv"] == "tie_limits \"hourly\""
    @test r["tie_schedule_1983.csv"] == "source_schedules \"fixed\""
    @test r["hydro_periods_1983.csv"] == "hydro_energy_periods true"
    @test r["temperature_1983.csv"] == "thermal_derating 0.9"
    # line_ratings is read only if it exists, so it is never missing
    @test sort([basename(f.path) for f in ACORN.missing_inputs(files)]) ==
          ["hydro_periods_1983.csv", "interface_ratings_1983.csv", "temperature_1983.csv", "tie_limits_1983.csv",
           "tie_schedule_1983.csv"]
    # neighbor_ev with neighbors "sources" reads nothing more (read_options prints a note, tested above)
    @test length(redirect_stdout(() -> inputs_for(config_with("neighbor_ev" => true)), devnull)) == 27
end

@testset "required_inputs: neighbors \"nodes\"" begin
    run_dir = mktempdir()
    neighbors = joinpath(run_dir, "config", "neighbors")
    mkpath(neighbors)
    write(joinpath(neighbors, "renewable_config.csv"), "Name,bus_id,Pmax,region,kind\nw1,124,10,PJM_East,wind\n")
    write(joinpath(neighbors, "hydro_config.csv"), "Name,bus_id,Pmax,region\n")
    nodes = config_with("neighbors" => "nodes", "zonal_shedding" => true)
    files = inputs_for(nodes; run_dir)
    # reasons() keys files by name, and config/gen has tables with the same names as config/neighbors, so keep only
    # config/neighbors' tables and the series
    in_neighbors(fs) = filter(f -> dirname(f.path) == neighbors || !startswith(f.path, run_dir), fs)
    r = reasons(in_neighbors(files))
    for f in ("loads.csv", "monthly_factors.csv", "thermal_config.csv", "renewable_config.csv", "hydro_config.csv",
              "storage_config.csv", "neighbor_load_1983.csv", "neighbor_wind_1983.csv")
        @test r[f] == "neighbors \"nodes\""
    end
    # no solar or hydro units, so no capacity factors for them
    @test !haskey(r, "neighbor_solar_1983.csv") && !haskey(r, "neighbor_hydro_1983.csv")
    @test !only(f for f in files if f.path == joinpath(neighbors, "storage_config.csv")).required
    absent = Set(basename(f.path) for f in in_neighbors(ACORN.missing_inputs(files)))
    @test absent == Set(["loads.csv", "monthly_factors.csv", "thermal_config.csv", "neighbor_load_1983.csv",
                         "neighbor_wind_1983.csv"])
    # a hydro unit, a solar unit and neighbor_ev
    write(joinpath(neighbors, "renewable_config.csv"),
          "Name,bus_id,Pmax,region,kind\nw1,124,10,PJM_East,wind\ns1,124,10,PJM_East,solar\n")
    write(joinpath(neighbors, "hydro_config.csv"), "Name,bus_id,Pmax,region\nh1,124,10,PJM_East\n")
    r = reasons(inputs_for(merge(nodes, Dict("neighbor_ev" => true)); run_dir))
    @test r["neighbor_solar_1983.csv"] == r["neighbor_hydro_1983.csv"] == "neighbors \"nodes\""
    @test r["neighbor_ev_1983.csv"] == "neighbor_ev true"
end

@testset "required_inputs: overlap_days" begin
    dir = mktempdir()
    touch_all(dir, vcat(core(1982), core(1983), ["tie_limits_1983.csv", "line_ratings_1983.csv"]))
    config = config_with("overlap_days" => 7, "tie_limits" => "hourly", "transmission_ratings" => "dynamic")
    files = inputs_for(config; series_dir=dir)
    r = reasons(files)
    # 1982 has every core series, so each series the run reads is also read for 1982; 1984 has none, so no overlap
    @test r["wind_1982.csv"] == "every run (overlap_days 7, 1982)"
    @test r["tie_limits_1982.csv"] == "tie_limits \"hourly\" (overlap_days 7, 1982)"
    @test !any(f -> occursin("1984", basename(f.path)), files)
    # line_ratings_1983.csv exists, so the run reads line_ratings for 1982 too
    @test only(f for f in files if endswith(f.path, "line_ratings_1982.csv")).required
    @test sort([basename(f.path) for f in ACORN.missing_inputs(files)]) ==
          ["interface_ratings_1982.csv", "interface_ratings_1983.csv", "line_ratings_1982.csv", "tie_limits_1982.csv"]
    # without line_ratings_1983.csv, no line_ratings file is read
    rm(joinpath(dir, "line_ratings_1983.csv"))
    files = inputs_for(config; series_dir=dir)
    @test !any(f -> occursin("line_ratings_1982", basename(f.path)), files)
    @test !only(f for f in files if endswith(f.path, "line_ratings_1983.csv")).required
    # 1984 with some of its core series: the run stops (plan_overlap), and the check lists all of 1984's series as
    # required
    touch(joinpath(dir, "hydro_1984.csv"))
    @test ACORN.core_series_status(dir, 1984) == (:partial, filter(!=("hydro"), collect(ACORN.CORE_SERIES)))
    @test ACORN.core_series_status(dir, 1982) == (:present, String[])
    @test ACORN.core_series_status(dir, 1985)[1] == :absent
    absent = ACORN.missing_inputs(inputs_for(config; series_dir=dir))
    absent_1984 = [f for f in absent if occursin("1984", basename(f.path))]
    @test sort(basename.(getfield.(absent_1984, :path))) ==
          sort(vcat(filter(!=("hydro_1984.csv"), core(1984)), ["interface_ratings_1984.csv", "tie_limits_1984.csv"]))
    @test only(f for f in absent_1984 if endswith(f.path, "wind_1984.csv")).reason ==
          "every run (overlap_days 7: the series folder has some of 1984's core series, so the run needs all of " *
          "1984's series)"
    # overlap_days 0 reads the year only
    @test !any(f -> occursin("1982", basename(f.path)), inputs_for(config_with("overlap_days" => 0); series_dir=dir))
end

module CheckInputs
include(joinpath(@__DIR__, "..", "scripts", "check_inputs.jl"))
end

@testset "scripts/check_inputs.jl" begin
    dir = mktempdir()
    manifest = joinpath(dir, "manifest.csv")
    header = "job,batch,run,variant,climate,year,solver,series,options,out"
    quoted(x) = "\"" * replace(JSON.json(x), "\"" => "\"\"") * "\""
    row(job, series, options) =
        "$(job),b,test_run,v$(job),historical,1983,site,$(quoted(series)),$(quoted(options)),b/$(job)"
    write(manifest, join([header,
        row(0, ["time_series/historical"], Dict()),
        row(1, ["time_series/historical"], Dict("transmission_ratings" => "dynamic", "tie_limits" => "hourly")),
        row(2, ["time_series/historical", "time_series/ratings"], Dict()),
        row(3, ["time_series/historical"], Dict("tie_limit" => "hourly")),
        row(4, ["time_series/historical"], Dict("overlap_days" => 1))], "\n") * "\n")
    out = IOBuffer()
    @test CheckInputs.check_manifest(manifest, REPO; io=out) == 3
    text = String(take!(out))
    @test !occursin("job 0 ", text) && !occursin("job 4 ", text)
    @test occursin("job 1 (test_run, v1, historical, 1983):\n  2 of 30 input files missing (series folders: " *
                   "time_series/historical)\n  transmission_ratings \"dynamic\":\n    interface_ratings_1983.csv\n" *
                   "  tie_limits \"hourly\":\n    tie_limits_1983.csv\n", text)
    @test occursin("job 2 (test_run, v2, historical, 1983):\n  series folder time_series/ratings is not under", text)
    @test occursin("job 3 (test_run, v3, historical, 1983):\n  simulation.json: unknown key \"tie_limit\" " *
                   "(did you mean \"tie_limits\"?)", text)
    @test endswith(text, "Input check of 5 jobs: 3 fail\n")
    # a later series folder replaces an earlier one's file, and a missing fuel price file is reported relative to the
    # data root
    root = mktempdir()
    mkpath(joinpath(root, "runs"))
    cp(joinpath(REPO, "runs", "test_run"), joinpath(root, "runs", "test_run"))
    touch_all(joinpath(root, "a"), core(1983))
    touch_all(joinpath(root, "b"), ["tie_limits_1983.csv"])
    write(manifest, join([header, row(0, ["a", "b"], Dict("tie_limits" => "hourly"))], "\n") * "\n")
    out = IOBuffer()
    @test CheckInputs.check_manifest(manifest, root; io=out) == 1
    @test occursin("  fuel_price_file:\n    time_series/fuelPriceWeekly_2023.csv\n", String(take!(out)))
end
