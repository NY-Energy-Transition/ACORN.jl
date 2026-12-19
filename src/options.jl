# The run options: the keys of a run's simulation.json. OPTIONS lists each key once, in the order and under the
# headings of docs/options.md, with its default (REQUIRED for a key every run sets), the check that its value must pass,
# its description and the input files it makes a run read. read_options checks a simulation.json against the table and
# fills in the defaults; required_inputs (src/inputs.jl) lists the files that a run with those options reads.

"""The default of an option that every simulation.json must set."""
struct Required end
const REQUIRED = Required()

"""
An input file that an option makes a run read. `file` is a path relative to RUN_DIR when `where` is `:run`, a series
name read as `<file>_<year>.csv` from TIMESERIES_DIR when it is `:series`, and a path relative to PROJECT_DIR when it
is `:project`; `required` is false for a file that the run reads only if it exists.
"""
const Input = NamedTuple{(:where, :file, :required), Tuple{Symbol, String, Bool}}

series(name; optional=false) = Input((:series, name, !optional))
run_table(parts...; optional=false) = Input((:run, joinpath(parts...), !optional))

_no_inputs(value, options, run_dir) = Input[]
_as_is(value, settings) = value

"""
    option(name, default, section, doc; check, inputs)

One row of OPTIONS. `check(value, settings)` returns the value the run uses, or stops with an error if `value` is
invalid; `settings` holds every option's value as simulation.json gives it, or its default. `inputs(value, options,
run_dir)` returns the Inputs that the option's value (as `check` returned it) makes the run read; `options` holds every
option's checked value. `doc` is the option's description in docs/options.md, in Markdown.
"""
option(name, default, section, doc; check=_as_is, inputs=_no_inputs) = (; name, default, section, doc, check, inputs)

const THERMAL_FORMULATION_NAMES = ("basic_dispatch", "dispatch_no_min", "basic_uc", "full_load_dispatch")
# The fuel of the hydrogen units with each value of the option hydrogen_fuel
const HYDROGEN_FUELS = ("hydrogen", "rng")
# The fuel of New York's gas units with each value of the option ny_gas_fuel
const NY_GAS_FUELS = ("gas", "rng")
# The heating values at which the unit tables can give their heat rates (src/model/heat_rate_basis.jl)
const HEAT_RATE_BASES = ("hhv", "lhv")
const MAX_OVERLAP_DAYS = 31
# The hours of every simulated year (src/year_overlap.jl)
const YEAR_HOURS = 8760

"""
    check_overlap_days(days)

Stops unless `days`, simulation.json's `overlap_days`, is a whole number from 0 to MAX_OVERLAP_DAYS.
"""
function check_overlap_days(days)
    (days isa Integer && !(days isa Bool) && 0 <= days <= MAX_OVERLAP_DAYS) ||
        error("overlap_days must be a whole number of days from 0 to $(MAX_OVERLAP_DAYS), not $(repr(days))")
    return days
end

# The tables in config/neighbors/ and the neighbors' series (src/neighbors.jl). A capacity-factor series is read only
# for a kind with units: neighbor_wind and neighbor_solar for the kinds in renewable_config.csv, neighbor_hydro if
# hydro_config.csv has rows.
function _neighbor_inputs(run_dir)
    dir = joinpath("config", "neighbors")
    inputs = [run_table(dir, f) for f in ("loads.csv", "monthly_factors.csv", "thermal_config.csv",
                                          "renewable_config.csv", "hydro_config.csv")]
    push!(inputs, run_table(dir, "storage_config.csv"; optional=true), series("neighbor_load"))
    renewable = joinpath(run_dir, dir, "renewable_config.csv")
    if isfile(renewable)
        df = CSV.read(renewable, DataFrame)
        if "kind" in names(df)
            kinds = Set(string.(df.kind))
            append!(inputs, [series("neighbor_$(k)") for k in ("wind", "solar") if k in kinds])
        end
    end
    hydro = joinpath(run_dir, dir, "hydro_config.csv")
    isfile(hydro) && nrow(CSV.read(hydro, DataFrame)) > 0 && push!(inputs, series("neighbor_hydro"))
    return inputs
end

const OPTIONS = [
    # --- Required keys ---
    # sim_years is read by the run scripts and batch/job.py; src/FULL_SIMULATION.jl takes the year as an argument
    option("sim_years", nothing, "Required keys", raw"""
        the years to simulate, as one year (`1983`), a list (`[1994, 2012, 2013]`) or a range
        (`{"start": 1982, "end": 2018}`)."""),
    option("horizon", REQUIRED, "Required keys", raw"""
        how many hours ahead each optimization looks (48 in `test_run`)."""),
    option("interval", REQUIRED, "Required keys", raw"""
        the hours from the start of one optimization to the start of the next (24 in `test_run`)."""),
    option("base_power", REQUIRED, "Required keys", raw"""
        Sienna's base power in MVA for the system and its generators (usually `100`).""";
        check=(v, s) -> Float64(v)),
    option("load_scaling", REQUIRED, "Required keys", raw"""
        multipliers for the four load series in `time_series/<CLIMATE_SCENARIO>`: `base` for
        `load_baseline_<YEAR>.csv`, `res` for `load_resstock_<YEAR>.csv`, `com` for `load_comstock_<YEAR>.csv` and `ev`
        for `load_ev_<YEAR>.csv`."""),
    option("interconnect_prices", REQUIRED, "Required keys", raw"""
        the cost of importing energy from the neighboring systems, in $/MWh, one price per system (the `interface`
        column of `config/grid/external_interconnects.csv`: PJM, NEISO, IESO, HQ), the same in every hour; a negative
        price is set to 0. Raise or lower them to test how much the results depend on imports. In `test_run` they are
        50 $/MWh, below the hydrogen units' marginal cost (about 178 $/MWh), so the model uses imports, up to the tie
        limits and transmission limits, before the hydrogen units. The run prints the import prices and the hydrogen
        units' marginal costs at startup."""),
    option("load_shed_penalty", REQUIRED, "Required keys", raw"""
        in $/MWh. With `zonal_shedding`, it is the cost of unserved load at the `Shed_<bus>` units; without
        `interface_penalty`, it also sets the cost of interface slack. Without `zonal_shedding`, unserved load falls to
        the PTDF reference bus (the network slack that PowerSimulations adds) at PowerSimulations' own fixed cost."""),
    option("fuel_price_file", REQUIRED, "Required keys", raw"""
        the fuel price file, relative to the repository root: `time_series/fuelPriceWeekly_2023.csv` in
        `test_run`.""";
        inputs=(v, o, run_dir) -> [Input((:project, v, true))]),

    # --- Network and transmission ---
    option("transmission_ratings", "static", "Network and transmission", raw"""
        `"static"` (default) or `"dynamic"`. `"dynamic"` scales the limits of the internal interfaces and the ratings
        of the lines that have their own rating (three border lines) by hourly ratios in
        `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv` (in `time_series/<CLIMATE_SCENARIO>`, from
        `preprocessing/make_ratings.py`).""";
        check=(v, s) -> (v in ("static", "dynamic") ||
                         error("transmission_ratings must be \"static\" or \"dynamic\""); v),
        # without line_ratings_<year>.csv, the lines' ratings stay static, with a warning
        inputs=(v, o, run_dir) -> v == "dynamic" ?
            [series("interface_ratings"), series("line_ratings"; optional=true)] : Input[]),
    option("branch_flow_limits", "auto", "Network and transmission", raw"""
        `"auto"` (default) or `"always"`. A branch with no rating in the network data gets 99999 MW, which never
        binds. With `"auto"`, `transmission_ratings: "static"` and `price_duals: false`, the branches are built unrated
        and have no flow limits; each branch with a rating in the network data gets an interface of its own,
        `BR_<branch>`, that limits its flow to that rating without slack, like the branch's own limits
        (`branch_rating_interfaces` in `src/network_options.jl`). The branches' flows are still computed and stored,
        and the interface limits, which sum them, still apply. The branches' limit constraints hold most of the
        model's nonzeros, and dropping them made each linear step 3 to 5 times faster with HiGHS, with the same
        objective from the same starting state. `"always"`, `transmission_ratings: "dynamic"` and `price_duals: true`
        keep the branches' own limits: `"dynamic"` scales the rated lines' ratings by hour, and `price_duals` records
        the duals of the limit constraints.""";
        check=(v, s) -> (v in ("auto", "always") || error("branch_flow_limits must be \"auto\" or \"always\""); v)),
    option("monitored_branches", "limited", "Network and transmission", raw"""
        `"limited"` (default) or `"all"`. With `"limited"`, PowerSimulations builds flows only for the monitored
        branches (`monitored_branch_set` in `src/network_options.jl`). These are the branches whose flows a constraint
        other than a 99999 MW limit uses, the branches that join two zones or regions, and the circuits in parallel
        with another. The first group is every branch with a rating in the network data, every branch of an interface
        (the `BR_` interfaces, `IF_1` to `IF_14`, the corridors and the `Ties_` interfaces) and every branch with an
        hourly rating. The other branches, unrated and within one zone or region, stay in the PTDF network and still
        carry flow; the option relies on the PTDF network model, the only one ACORN builds. `branch_flows.csv` still
        has every branch: the unmonitored branches' flows are computed from the PTDF and the buses' net injections,
        and the run applies the same computation to the monitored branches, compares it with their built flows and
        warns if the two differ by more than 0.000001 MW. `results.nc` (`results_detail: "full"`) has the monitored
        branches' flows only. If the built model lacks the flow of a branch that a constraint uses, the run stops after
        the build, before the first step. With no branch limits (the default, in which the `BR_` interfaces hold the
        ratings), the solver gets the same model either way, and `"limited"` saves only time outside the solver. In a
        21-day test of the GenX least-cost run with `neighbors: "nodes"` (Gurobi on one thread, every step solved from
        scratch), a step took 17.4 s instead of 21.9 s: 9.6 s instead of 13.9 s outside the solver, and 7.8 s instead
        of 8.0 s in it. With branch limits, `"limited"` also leaves out the 99999 MW limits of the unmonitored
        branches, which never bind, and with `price_duals` their duals, which would be 0. The model is then smaller, so
        the solver can stop at a different solution than with `"all"`, both within `mip_gap` of the optimum. `"all"`
        builds every branch's flow.""";
        check=(v, s) -> (v in ("limited", "all") || error("monitored_branches must be \"limited\" or \"all\""); v)),
    option("internal_interface_slack", true, "Network and transmission", raw"""
        `false` makes `IF_1` to `IF_14` hard limits; the import corridors keep their slack. Default `true`."""),
    option("interface_penalty", nothing, "Network and transmission", raw"""
        the cost of interface slack, in $/MWh. Without it, `load_shed_penalty` is applied to a per-unit slack, so an
        overload costs `load_shed_penalty / base_power` $/MWh (50 $/MWh in `test_run`)."""),
    option("external_buses", false, "Network and transmission", raw"""
        `false` (default) or `true`, for `neighbors: "sources"`; `"nodes"` always builds the external buses. `true`
        builds the ISO-NE, PJM and IESO buses, the branches to them and the corridors, as britols/sienna_ny does.
        Nothing is injected at those buses when the Sources sit on New York's, so their branches carry only loop flow
        from New York's own dispatch, and the lowest of NYgrid's ratings on the border branches (29-37 at 200 MW,
        66-134 at 315 MW and 48-100 at 450 MW) then limit transfers inside New York, such as from Niagara to New York
        City.""";
        check=(v, s) -> (v isa Bool || error("external_buses must be true or false"); v)),

    # --- Neighbors and ties ---
    option("neighbors", "sources", "Neighbors and ties", raw"""
        `"sources"` (default) or `"nodes"`. `"nodes"` builds ISO-NE, PJM (as PJM_East and PJM_Rest) and IESO as load
        and generators on their external buses, from the tables in `config/neighbors/` and the `neighbor_*_<YEAR>.csv`
        series, builds the links in `config/grid/hvdc_config.csv`, and keeps only the HQ rows of
        `external_interconnects.csv` as Sources. Only New York's load, wind and solar set the reserve requirements, and
        only New York's units provide reserves. It needs `zonal_shedding: true`, and shedding at the external buses is
        reported separately from New York's. `docs/neighbors.md` describes the inputs and outputs.""";
        check=(v, s) -> (v in ("sources", "nodes") || error("neighbors must be \"sources\" or \"nodes\""); v),
        inputs=(v, o, run_dir) -> v == "nodes" ? _neighbor_inputs(run_dir) : Input[]),
    option("neighbor_ev", false, "Neighbors and ties", raw"""
        `false` (default) or `true`, for `neighbors: "nodes"` (with `"sources"` it has no effect). `true` adds each
        region's EV load from `neighbor_ev_<YEAR>.csv` (in MW, with the columns of `neighbor_load_<YEAR>.csv`) to its
        buses, in the same shares, without the monthly load factors (`docs/neighbors.md`).""";
        check=(v, s) -> (v isa Bool || error("neighbor_ev must be true or false, not $(repr(v))"); v),
        inputs=(v, o, run_dir) -> v && o["neighbors"] == "nodes" ? [series("neighbor_ev")] : Input[]),
    option("neighbor_renewables", "units", "Neighbors and ties", raw"""
        `"units"` (default) or `"bus"`, for `neighbors: "nodes"`. `"bus"` builds each external bus's wind units as one
        wind unit, its solar units as one solar unit and its hydro units as one hydro unit, with the units' summed
        `Pmax` and their capacity factors averaged weighted by `Pmax` (`docs/neighbors.md`). `zonal.nc` and
        `unit_summary.csv` report the merged wind and solar units as the types `wind` and `solar`.""";
        check=(v, s) -> (v in ("units", "bus") ||
                         error("neighbor_renewables must be \"units\" or \"bus\", not $(repr(v))"); v)),
    option("tie_limits", "static", "Neighbors and ties", raw"""
        `"static"` (default) or `"hourly"`. `"hourly"` sets hourly tie limits (import and export caps per Source) from
        `tie_limits_<YEAR>.csv` (MW columns `<Source>_import` and `<Source>_export`). With `neighbors: "nodes"`, which
        builds no Sources for ISO-NE, PJM and IESO, the file's columns for those Sources cap the flows on the regions'
        border branches and links, with a slack at `interface_penalty` (the `Ties_*` interfaces in
        `docs/neighbors.md`).""";
        check=(v, s) -> (v in ("static", "hourly") || error("tie_limits must be \"static\" or \"hourly\""); v),
        inputs=(v, o, run_dir) -> v == "hourly" ? [series("tie_limits")] : Input[]),
    option("neighbor_tie_caps", "hourly", "Neighbors and ties", raw"""
        `"hourly"` (default) or `"static"`. With `neighbors: "nodes"` and `tie_limits: "hourly"`, `"static"` builds no
        `Ties_*` interfaces, so the flows to ISO-NE, PJM and IESO are limited by the border branches' ratings, the
        corridors and the links' limits (`hvdc_config.csv`); the HQ Sources keep their hourly caps.""";
        check=(v, s) -> (v in ("static", "hourly") || error("neighbor_tie_caps must be \"static\" or \"hourly\""); v)),
    option("tie_hurdle", 0.0, "Neighbors and ties", raw"""
        a cost in $/MWh (default 0) on the net flow between New York and each neighbor (ISO-NE, PJM and IESO),
        in either direction, for `neighbors: "nodes"`. The shedding penalty is the same in every region, so
        without the cost the optimizer is indifferent between shedding in New York and in a neighbor, and it
        can send power to a neighbor that is shedding while New York sheds too. With it, a region that is
        shedding keeps its own power, as an operator cuts exports before shedding its own load, and power
        still flows wherever the price difference exceeds the cost. The objective includes the cost
        (`docs/neighbors.md`).""";
        check=(v, s) -> (v isa Real && !(v isa Bool) && v >= 0 ||
                         error("tie_hurdle must be a non-negative number (\$/MWh)"); Float64(v))),
    option("source_schedules", "none", "Neighbors and ties", raw"""
        `"none"` (default) or `"fixed"`. `"fixed"` fixes the flow of each Source with a column in
        `tie_schedule_<YEAR>.csv` (`datetime` as in `tie_limits_<YEAR>.csv`, then MW per Source, such as
        `Source_HQ_D_48`; positive into New York, negative out of it) to that column in every hour. Its flow costs
        nothing, and its `tie_limits` caps no longer apply; a schedule above its static caps in
        `external_interconnects.csv` is followed, with a warning. Sources without a column are unchanged. With
        `neighbors: "nodes"`, only the HQ Sources remain.""";
        check=(v, s) -> (v in ("none", "fixed") || error("source_schedules must be \"none\" or \"fixed\""); v),
        inputs=(v, o, run_dir) -> v == "fixed" ? [series("tie_schedule")] : Input[]),
    option("export_price", 0.01, "Neighbors and ties", raw"""
        what an export earns, in $/MWh (default 0.01, so the model exports only output it cannot use in NY). The run
        warns if it is above the cheapest import price, because the model could then import power and export it again
        for a profit, to the same neighbor or another, up to the tie limits and transmission limits.""";
        check=(v, s) -> (v isa Real && v >= 0 || error("export_price must be a non-negative number (\$/MWh)"); v)),
    option("source_reservation", true, "Neighbors and ties", raw"""
        `false` drops the binary variable that prevents a Source from importing and exporting in the same hour.
        Default `true`."""),

    # --- Load and shedding ---
    option("ny_load_multiplier", 1.0, "Load and shedding", raw"""
        a number that multiplies New York's load after `load_scaling`, so that a sensitivity run can change the load
        by a share without restating a run's levels: 1.05 raises every hour's load at every New York bus by 5%.
        Distributed solar, small hydro and the neighbors' load are unchanged. Default 1.0.""";
        check=(v, s) -> begin
            v isa Real && !(v isa Bool) && isfinite(v) && v >= 0 ||
                error("ny_load_multiplier must be a number of at least 0, not $(repr(v))")
            Float64(v)
        end),
    option("flexible_demand", nothing, "Load and shedding", raw"""
        the part of the EV (`ev`) and residential (`res`) load that the model can serve earlier or later than its
        series gives, as in GenX's flexible demand. The `res` component is the load that residential heat pumps add
        (ResStock), so it takes NYSERDA's figures for residential heating. With the default values:

        ```json
        "flexible_demand": {
          "ev":  {"fraction": 0.20, "max_advance_hours": 6, "max_delay_hours": 6},
          "res": {"fraction": 0.10, "max_advance_hours": 4, "max_delay_hours": 4}
        }
        ```

        At each load bus, the flexible load of a component in each hour is `fraction` times the component's part of
        the bus's load (before distributed PV and small hydro are subtracted). The model can defer it by up to
        `max_delay_hours` hours or serve it up to `max_advance_hours` hours early, with no loss of energy. The load a
        component adds at a bus in any hour is at most its largest flexible load there over the run, and the
        components at a bus together take out at most the bus's load net of distributed PV and small hydro, so that no
        bus's load goes below 0. A `fraction` of 0 turns a component off; the windows are whole numbers of hours
        shorter than `horizon`. Without the `flexible_demand` key, and for any component or field it leaves out, the
        model uses the values above: NYSERDA's for 2040 in its Current Policy case, as the GenX team passed them on.
        NYSERDA gives the same values for 2050. Flexible demand is therefore on unless `simulation.json` sets both
        fractions to 0. For 2030 and 2035 NYSERDA gives EV charging 0.125 with 6-hour windows and residential heating
        "0.033%" with 4-hour windows. As written that is a fraction of 0.00033; if the percent sign is a slip, it is
        0.033. Within a step, the windows are cut at the end of the horizon, so no load is still owed, or served
        early, at the horizon's end. Load still owed at the end of a step's interval must be added within
        `max_delay_hours` hours of the next step's start, and load served early must be taken out within
        `max_advance_hours` hours. Load deferred late in an interval, whose window reaches past the interval's end, can
        therefore be added up to `max_delay_hours` - 1 hours later than its window allows; load served early can be
        taken out up to `max_advance_hours` - 1 hours later. Each MWh taken out of its hour, whether it is served later
        or was served earlier, costs 0.01 $/MWh (`FLEX_SHIFT_COST`), so that the model does not move load between
        hours of equal cost. `src/flexible_demand.jl` gives the formulation; `flexible_demand.csv` in the results lists
        the flexible devices, one per load bus and component, with the energy each shifted.""";
        check=(v, s) -> flexible_demand_settings(v, s["horizon"])),
    option("zonal_shedding", false, "Load and shedding", raw"""
        `true` adds a `Shed_<bus>` unit at every load bus at `load_shed_penalty` $/MWh, so load can go unserved inside
        a zone when a binding interface limits that zone's imports. The `Shed_` units appear among the ThermalStandard
        results. Default `false`."""),

    # --- Thermal units ---
    option("thermal_formulation", "basic_dispatch", "Thermal units", raw"""
        `"basic_dispatch"` (default; every ThermalStandard unit, which includes the nuclear and hydrogen units, runs at
        or above Pmin), `"dispatch_no_min"` (continuous, 0 to Pmax), `"basic_uc"` (on/off binaries) or
        `"full_load_dispatch"` (below). Use one of the last three when units should be able to produce nothing in some
        hours, such as a large gas fleet kept for reliability.
        - `"full_load_dispatch"` runs each thermal unit without a floor from 0 to Pmax, as `"dispatch_no_min"` does,
          but prices each MWh at the unit's heat rate at full output, `HeatRateLM_1 + HeatRateLM_0 / Pmax`, times its
          fuel price, and the outputs count fuel and CO2 at that rate; the run stops if a unit's rate is not
          positive. Under `"dispatch_no_min"`, the objective charges only `HeatRateLM_1`. Units that must keep running
          (nuclear, for now) can be held at a floor (`output_floor`, `ny_output_floor`) with ramp limits
          (`floor_ramp`). The formulation has no start costs and no minimum up or down times
          (`src/model/full_load_dispatch.jl`).""";
        check=(v, s) -> (v in THERMAL_FORMULATION_NAMES ||
                         error("thermal_formulation must be one of $(sort(collect(THERMAL_FORMULATION_NAMES)))"); v)),
    option("output_floor", "practice", "Thermal units", raw"""
        with `"full_load_dispatch"`: `"practice"` (default), `"engineering"` or `"none"`. A unit's floor, the smallest
        fraction of its Pmax that it produces in any hour, is its value in the column `floor_practice` or
        `floor_engineering` of `nuclear_config.csv` (unless `ny_output_floor` is set) or the neighbors'
        `thermal_config.csv`; a table without the column, or an empty cell, gives no floor. The practice floor is the
        output a plant runs at in operation: its available capacity (an availability factor below 1, for refueling
        outages) less any output it can shed while still running. The engineering floor, the lowest output a unit can
        hold, is for sensitivity runs. Which to use is a modeling choice: the PTDF and the interfaces model the
        network, so a floor binds only in hours when a surplus of other supply reaches the unit with no binding
        constraint between them. Each nonzero floor in a run's tables needs its source cited beside it, in a source
        column or the run's README.""";
        check=(v, s) -> (v in OUTPUT_FLOORS ||
                         error("output_floor must be one of $(join(repr.(OUTPUT_FLOORS), ", ")), not $(repr(v)); " *
                               "a fraction of Pmax for New York's nuclear units goes in ny_output_floor"); v)),
    option("ny_output_floor", nothing, "Thermal units", raw"""
        with `"full_load_dispatch"`: a number from 0 to 1, the floor of every New York nuclear unit (each row of
        `nuclear_config.csv`) as a fraction of its Pmax, in place of `output_floor`'s column; 0 gives them no floor.
        With `neighbors: "nodes"`, the units of ISO-NE, PJM and IESO keep their floors from `output_floor`'s column. A
        floor of 1.0 reproduces the fixed New York nuclear output of ny-clcpa2050's MATLAB model: a unit with a floor
        starts the simulation at its Pmax, so each New York nuclear unit then produces its Pmax in every hour and never
        ramps. `timing.json` records each unit's floor. Without the key, `output_floor` sets New York's floors too.""";
        check=(v, s) -> check_ny_output_floor(v)),
    option("floor_ramp", Dict{String, Any}(), "Thermal units", raw"""
        with `"full_load_dispatch"`: the most the output of a unit with a floor changes in an hour, by unit type, in
        fractions of Pmax. `{"nuclear": {"up": 0.25, "down": 0.25}}` gives the `Ramp_Up_Percentage` and
        `Ramp_Dn_Percentage` of nuclear in the GenX cases that ny-energy-transition builds runs from (`Thermal.csv`). A
        unit with a floor whose type has no entry keeps its table's ramp limit (`maxRamp10`). Default: no entries.""";
        check=(v, s) -> (v isa AbstractDict || error("floor_ramp must map unit types to {\"up\": u, \"down\": d}"); v)),
    option("thermal_derating", false, "Thermal units", raw"""
        with `"full_load_dispatch"`: `false` (default) or a quantile q between 0 and 1. In each hour a unit of
        `thermal_config.csv`, `nuclear_config.csv` and `hydrogen_config.csv` (and, with `neighbors: "nodes"`, each
        neighbor thermal unit) produces at most its available share of Pmax less its upward reserves, and a unit with a
        floor at least its floor times that share.
        - A unit's share out follows its type's forced outage rate at the hour's temperature in its zone or region.
          The rates are Table 5 of Murphy, Lavin and Apt (2020, Applied Energy 262, 114424,
          doi:10.1016/j.apenergy.2019.114424): capacity-weighted rates for PJM's generators in 1995–2018, from −15 to
          35 °C in 5 °C steps, with each forced derating counted by the capacity it takes. Rates are interpolated
          between steps and held at the end values outside them. ACORN's Pmax is nameplate capacity, and the rates are
          shares of it. They leave out the routine loss of capacity in hot air and warm cooling water, which the
          generators' outage reports do not count as deratings, so ACORN's thermal units still reach their nameplate
          capacity in the hottest hours unless a forced outage takes some of it.
        - Types: combined cycles (with or without carbon capture) and hydrogen units take the CC rates; combustion
          turbines and jet engines CT; internal combustion DS; steam turbines ST (PJM's are mostly coal); nuclear NU.
        - Each fleet (New York, ISO-NE, IESO, PJM) loses the q quantile of its capacity out, from a normal
          approximation in which generators fail independently given the temperatures, shared among its units in
          proportion to their rates. ACORN treats each row of a table as generators of the mean size of PJM's
          generators of its type (238 MW for CC, 68 for CT, 3.4 for DS, 270 for ST, 1,063 for NU), or as one generator
          if the row's capacity is smaller. At 0.5 each unit's share out is its rate. At 0.9, every hour has the
          capacity out that is exceeded one time in ten at its temperatures, so q above 0.5 is a stress case, not an
          expected year.
        - Needs the series `temperature_<year>.csv` (`docs/inputs.md`), and with `overlap_days` the previous and next
          years' files too. A file whose `datetime` column does not hold ACORN's 2019 timestamps, or with a value
          outside −60 to 60 °C, stops the run. The log prints each fleet's mean and lowest available share
          (`src/model/thermal_derating.jl`).""";
        check=(v, s) -> check_thermal_derating(v),
        inputs=(v, o, run_dir) -> v === nothing ? Input[] : [series("temperature")]),
    option("heat_rate_basis", "hhv", "Thermal units", raw"""
        `"hhv"` (default) or `"lhv"`, the heating value at which the unit tables give their heat rates, in MMBtu per MWh
        (`HeatRateLM_1` and `HeatRateLM_0` of `thermal_config.csv` and of the neighbors' `thermal_config.csv`, and
        `hydrogen_heat_rate` of `hydrogen_config.csv`). ACORN's CO2 factors are per MMBtu at the higher heating value
        (HHV), as the EPA GHG Emission Factors Hub gives them (`src/post_process.jl`). Its fuel prices, the hydrogen
        units' `hydrogen_fuel_price`, `rng_fuel_price` and the `COST_1` of the neighbors' hydrogen and renewable natural
        gas units are taken to be per HHV MMBtu too, as U.S. fuel prices are quoted. Their sources do not state a basis,
        and neither does GenX's fuel table, the source of the hydrogen prices in runs built from GenX's portfolios.
        GenX's gas and renewable natural gas prices are those of the 2025 New York State Energy Plan's pathways
        analysis, and NYSERDA's New York State Hydrogen Assessment (April 2025, appendix A.3.1) converts the hydrogen
        burned for power to mass at hydrogen's HHV, 134.4 kBtu/kg, which suggests, but does not state, an HHV basis for
        the plan's prices. `"lhv"` reads the heat rates as lower heating value (LHV) rates, for a sensitivity run on
        inputs whose basis is not stated. Each fuel-burning unit's heat rates are then multiplied by its fuel's ratio of
        higher to lower heating value before the model is built. Its fuel use, fuel cost and CO2 per MWh rise by that
        ratio, in the dispatch and in every output.
        - The ratios are 1.108 for natural gas and renewable natural gas, 1.070 for distillate fuel oil (Fuel Oil 2),
          kerosene and residual oil (Fuel Oil 6), 1.054 for coal and 1.183 for hydrogen. They come from GREET's heating
          values (Argonne National Laboratory), as the Hydrogen Analysis Resource Center publishes them
          (https://h2tools.org/hyarc/calculator-tools/lower-and-higher-heating-values-fuels, accessed 18 December 2026),
          with coal's for electric power production. The table does not list kerosene, which takes conventional diesel's
          ratio, and GREET derives residual oil's lower heating value with diesel's ratio. Hydrogen's ratio comes from
          the heating values that `hydrogen_balance` uses, from the Alternative Fuels Data Center, which GREET's table
          matches.
        - A neighbor unit without a `fuel_price_column` costs a constant `COST_1` $/MWh. If its fuel has a ratio and its
          `HeatRateLM_1` is positive, as for the hydrogen and renewable natural gas units that genx-tools writes (whose
          `COST_1` is the heat rate times the fuel price), its `COST_1` is multiplied by the ratio too. Uranium and
          biomass have no ratio, so nuclear and biomass units are unchanged.
        - With `"lhv"`, the run stops if one of New York's thermal units, or a neighbor unit with a `fuel_price_column`,
          burns a fuel with no ratio (`src/model/heat_rate_basis.jl`).""";
        check=(v, s) -> (v in HEAT_RATE_BASES || error("heat_rate_basis must be \"hhv\" or \"lhv\""); v)),
    option("ny_gas_fuel", "gas", "Thermal units", raw"""
        `"gas"` (default) or `"rng"`, the fuel of New York's gas units (`FuelType` Natural Gas or NG in
        `thermal_config.csv`). With `"rng"` they burn renewable natural gas at `rng_fuel_price` in every hour, in place
        of their zone's gas price in `fuel_price_file`, with the same heat rates. `zonal.nc`, `unit_summary.csv` and
        `co2_by_unit.csv` label their fuel `rng` and count their CO2 as biogenic, at EPA's 52.07 kg/MMBtu for biogas: in
        `co2_biogenic_t`, not in `co2_t`. New York's hydrogen units keep the fuel that `hydrogen_fuel` sets, and the
        neighbors' units keep theirs.""";
        check=(v, s) -> (v in NY_GAS_FUELS || error("ny_gas_fuel must be \"gas\" or \"rng\", not $(repr(v))"); v)),
    option("rng_fuel_price", nothing, "Thermal units", raw"""
        the price of renewable natural gas, in $/MMBtu, the same in every hour, for New York's gas units. `ny_gas_fuel:
        "rng"` needs it; a run with `ny_gas_fuel: "gas"` ignores it, with a warning.""";
        check=(v, s) -> (v === nothing || (v isa Real && !(v isa Bool) && v > 0) ||
                         error("rng_fuel_price must be a positive number (\$/MMBtu), not $(repr(v))"); v)),

    # --- Storage and hydro ---
    option("storage_discharge_cost", 1.0, "Storage and hydro", raw"""
        the cost of discharging storage, in $/MWh, standing for wear (default 1). Storage then cycles only when the
        price difference between hours covers it, and charging and discharging in the same hour, which wastes energy,
        always costs something.""";
        check=(v, s) -> (v isa Real && v >= 0 ||
                         error("storage_discharge_cost must be a non-negative number (\$/MWh)"); v)),
    option("storage_reservation", false, "Storage and hydro", raw"""
        `true` adds the binary variable that prevents a storage unit from charging and discharging in the same hour,
        which makes every step a mixed-integer problem. Default `false`: with a positive `storage_discharge_cost` the
        binaries are not needed, and every step is a linear problem unless `source_reservation` or
        `thermal_formulation` adds binaries of its own.""";
        check=(v, s) -> (v isa Bool || error("storage_reservation must be true or false"); v)),
    option("hydro_energy_periods", false, "Storage and hydro", raw"""
        `true` holds the large hydro units named in `hydro_periods_<YEAR>.csv` to an energy per period instead of an
        hourly limit. The file has a `datetime` column and, per unit, the period of each hour (for the Niagara and St.
        Lawrence plants, the 48 quarter-months of the year). A unit's energy in a period is its `hydro_<YEAR>.csv`
        series times Pmax, summed over the period's hours; Pmax is raised to the unit's largest period mean when that
        is higher. Before the simulation, each period's energy is split across its hours by peak shaving against New
        York's net load (load less available wind and utility-scale solar). Each such unit is a `HydroTurbine` fed by
        a `HydroReservoir` whose level is energy (HydroPowerSimulations' `HydroEnergyModelReservoir`). Each step's
        share of a period flows into the reservoir in the step's first hour of that period, so a step can use the
        energy that earlier steps of the period left unused but not the energy of later steps. In the last hour of each
        period the reservoir empties, and whatever is left is spilled; it spills at no other time.
        `hydro_energy_periods.csv` in the results lists each period's hours and energy; with
        `results_detail: "full"`, `results.nc` holds the reservoirs' levels (MWh) in
        `EnergyVariable__HydroReservoir_UC` and their spills (per unit of the 100 MW base) in
        `WaterSpillageVariable__HydroReservoir_UC`. Default `false`: every large hydro unit is limited hour by hour by
        its series.""";
        check=(v, s) -> (v isa Bool || error("hydro_energy_periods must be true or false"); v),
        inputs=(v, o, run_dir) -> v ? [series("hydro_periods")] : Input[]),

    # --- Solver and steps ---
    option("solver", "gurobi", "Solver and steps", raw"""
        `"gurobi"` (default) or `"highs"`, in upper or lower case.""";
        check=(v, s) -> begin
            v = lowercase(v)
            v in ("gurobi", "highs") || error("solver must be \"gurobi\" or \"highs\"")
            v
        end),
    option("mip_gap", 1e-2, "Solver and steps", raw"""
        the solver's relative MIP gap (default 0.01).""";
        check=(v, s) -> Float64(v)),
    option("time_limit", 10000.0, "Solver and steps", raw"""
        the solver's time limit for each step, in seconds (default 10000).""";
        check=(v, s) -> Float64(v)),
    option("threads", nothing, "Solver and steps", raw"""
        the number of threads the solver uses (default: the solver's own)."""),
    option("results_cache_mib", 128, "Solver and steps", raw"""
        the size, in MiB, of PowerSimulations' results cache, the memory that keeps results already written to the
        run's results file so they can be read back (default 128; PowerSimulations' own default is 1024). It sets how
        many written results stay in memory, not how often results are written.""";
        check=(v, s) -> begin
            v isa Integer && v >= 1 ||
                error("results_cache_mib must be a whole number of MiB, at least 1, not $(repr(v))")
            Int(v)
        end),
    option("start_step", 1, "Solver and steps", raw"""
        the first step to simulate, counting steps of `interval` hours from 1 January (default 1).""";
        check=(v, s) -> Int(v)),
    option("max_steps", nothing, "Solver and steps", raw"""
        the most steps to simulate from `start_step` (default: to the end of the year); with `start_step`, it
        selects a window of the year."""),
    option("overlap_days", 0, "Solver and steps", raw"""
        n, a whole number of days from 0 to 31 (default 0); 24n must be a multiple of `interval` and at least
        `horizon` - `interval` (otherwise the run stops and says how many days it needs). With n above 0, a year run on
        its own, as when the years of a climate experiment run in parallel, starts n days before 1 January, on the last
        n days of the previous year's series, and its last steps look ahead into the next year's series, both from the
        run's series folder (`<name>_<YEAR - 1>.csv` and `<name>_<YEAR + 1>.csv`). The year then starts from the state
        that these warm-up steps leave (storage levels, flexible demand's backlog and the other states that
        PowerSimulations carries from one step to the next) instead of the initial values, and 31 December gets a step
        of its own: with horizon 48 and interval 24 the year has 365 steps, where without the option it has 364 and
        the outputs end at 30 December 23:00, since 31 December falls only in the last step's horizon. No step starts
        after 31 December, since such a step cannot change the year's results; the next year's hours serve only as the
        horizon of the year's last steps. Every output covers the year's hours only, and `timing.json` records the
        overlap (`docs/outputs.md`).

        If the folder has none of a neighboring year's seven core series (`hydro`, `wind`, `solar` and the four `load_`
        series), as for the first or last year of a climate experiment, there is no overlap on that side: the run
        prints a note and `timing.json` records null for that year. The run stops if the folder has some but not all
        of them, or has all of them but lacks that year's file of another series the run reads (such as `tie_limits`
        or `hydro_periods`). With `start_step` above 1, the simulation starts n days before the window, taking any of
        those days that fall before 1 January from the previous year's series (or starting on 1 January if the folder
        has none). The fuel prices, which one file gives for every weather year, wrap around: the days before
        1 January take the file's December prices and the days after 31 December its January prices. With
        `hydro_energy_periods`, each neighboring year's periods are numbered apart from the year's, so the previous
        year's last quarter-month does not merge with the year's own, and the reservoirs still start the year empty.
        Only the year's periods can raise a unit's Pmax, and an overlap period whose mean is above Pmax has its energy
        cut to Pmax in each of its hours. Each flexible demand device's capacity and each `Shed_` unit's size are the
        largest values over the overlap's hours and the year's.""";
        check=(v, s) -> check_overlap_days(v)),
    option("warm_start", false, "Solver and steps", raw"""
        `true` gives the solver the previous step's solution as a starting point. With HiGHS, that start discards the
        basis HiGHS would otherwise reuse from the previous solve, which made each linear step 5 to 10 times slower.
        Gurobi uses the start values (its `Start` attribute) only in mixed-integer problems; with them it was not
        measured. Default `false`.""";
        check=(v, s) -> (v isa Bool || error("warm_start must be true or false"); v)),

    # --- Outputs ---
    option("price_duals", false, "Outputs", raw"""
        `true` records balance, branch and interface duals, adds each zone's hourly LMP to `zonal.nc`, and writes
        `ptdf.csv` and `interface_branches.csv`; with `results_detail: "full"`, `scripts/nodal_prices.py` turns them
        into hourly nodal and zonal prices. Default `false`."""),
    option("results_detail", "zonal", "Outputs", raw"""
        `"zonal"` (default) or `"full"`. Every run writes `zonal.nc` (hourly results by zone), `unit_summary.csv` and
        ACORN's CSV files. `"full"` also writes PowerSimulations' own tables to `results.nc`, which
        `scripts/nodal_prices.py` needs; for a year of a 2040 portfolio, `results.nc` takes about 37 MB.""";
        check=(v, s) -> (v in ("zonal", "full") || error("results_detail must be \"zonal\" or \"full\""); v)),
    option("hydrogen_fuel", "hydrogen", "Outputs", raw"""
        `"hydrogen"` (default) or `"rng"`, the fuel of the hydrogen units in the CO2 outputs: New York's and, with
        `neighbors: "nodes"`, the neighbors' units with `FuelType` Hydrogen. With `"rng"` they burn renewable natural
        gas: `zonal.nc` labels their fuel `rng`, as `co2_by_unit.csv` does for New York's units, and counts their CO2 as
        biogenic, at EPA's 52.07 kg/MMBtu for biogas: in `co2_biogenic_t`, not in `co2_t`. The dispatch is the same
        either way, except with `heat_rate_basis: "lhv"`, which converts the units' heat rates at the ratio of the fuel
        they burn: 1.183 for hydrogen and 1.108 for renewable natural gas.""";
        check=(v, s) -> (v in HYDROGEN_FUELS || error("hydrogen_fuel must be \"hydrogen\" or \"rng\""); v)),
]

# The fewest single-character edits (insertions, deletions, substitutions) that turn string a into string b (the
# Levenshtein distance)
function _edit_distance(a, b)
    a, b = collect(a), collect(b)
    d = collect(0:length(b))
    for i in eachindex(a)
        prev, d[1] = d[1], i
        for j in eachindex(b)
            prev, d[j + 1] = d[j + 1], min(d[j + 1] + 1, d[j] + 1, prev + (a[i] != b[j]))
        end
    end
    return d[end]
end

# The option to suggest for an unknown key: the shortest option name that starts with the key ("overlap" gives
# overlap_days), else the name the fewest edits away
function _closest_option(key)
    longer = [o.name for o in OPTIONS if startswith(o.name, key)]
    isempty(longer) || return longer[argmin(length.(longer))]
    return OPTIONS[argmin([_edit_distance(key, o.name) for o in OPTIONS])].name
end

"""
    read_options(config)

Every option of OPTIONS for the run whose simulation.json is `config` (a Dict, as JSON.parsefile reads it): its value
in `config`, or its default, as the option's check returns it. Stops on a key that is not an option (keys that start
with "_", such as "_comment", are skipped), on a missing required key, and on any value or combination of values that
fails its check; warns of combinations that the run ignores or that can waste storage energy or make steps infeasible
(_check_combinations). Returns a Dict from option name to value.
"""
function read_options(config::AbstractDict)
    unknown = sort([k for k in keys(config) if !startswith(k, "_") && !any(o -> o.name == k, OPTIONS)])
    isempty(unknown) ||
        error("simulation.json: unknown key$(length(unknown) > 1 ? "s" : "") " *
              join(["$(repr(k)) (did you mean $(repr(_closest_option(k)))?)" for k in unknown], ", ") *
              "; docs/options.md lists the keys")
    absent = [o.name for o in OPTIONS if o.default === REQUIRED && !haskey(config, o.name)]
    isempty(absent) ||
        error("simulation.json has no $(join(repr.(absent), ", ", " or ")), which every run needs (docs/options.md)")
    settings = Dict{String, Any}(o.name => haskey(config, o.name) ? config[o.name] : deepcopy(o.default)
                                 for o in OPTIONS)
    options = Dict{String, Any}()
    for o in OPTIONS
        options[o.name] = o.check(settings[o.name], settings)
    end
    _check_combinations(options, config)
    return options
end

# The checks and warnings that involve more than one option
function _check_combinations(o, config)
    !o["storage_reservation"] && o["storage_discharge_cost"] == 0 &&
        @warn "storage_discharge_cost 0 without storage_reservation: a unit can charge and discharge in the same " *
              "hour at no cost, so the storage results may show cycling that wastes energy"
    nodes = o["neighbors"] == "nodes"
    nodes && haskey(config, "external_buses") && !o["external_buses"] &&
        error("neighbors \"nodes\" places ISO-NE, PJM and IESO on their external buses, so external_buses can't be " *
              "false")
    # Shedding at the external buses costs load_shed_penalty, as New York's does at its Shed_ units.
    nodes && !o["zonal_shedding"] &&
        error("neighbors \"nodes\" needs \"zonal_shedding\": true, so that the neighbors' load can go unserved at " *
              "their own buses, at load_shed_penalty")
    o["neighbor_ev"] && !nodes &&
        println("neighbor_ev: no neighbors' load with neighbors \"sources\", so their EV load is not read")
    o["tie_hurdle"] > 0 && !nodes &&
        error("tie_hurdle needs neighbors \"nodes\": with \"sources\", the Sources' prices set the cost of trade")
    o["thermal_derating"] !== nothing && o["thermal_formulation"] != "full_load_dispatch" &&
        error("thermal_derating needs thermal_formulation \"full_load_dispatch\": PowerSimulations' other dispatch " *
              "formulations ignore an availability series")
    o["ny_gas_fuel"] == "rng" && o["rng_fuel_price"] === nothing &&
        error("ny_gas_fuel \"rng\" needs rng_fuel_price, the price of renewable natural gas in \$/MMBtu")
    o["ny_gas_fuel"] == "gas" && o["rng_fuel_price"] !== nothing &&
        @warn "rng_fuel_price applies only with ny_gas_fuel \"rng\"; this run ignores it"
    o["thermal_formulation"] != "full_load_dispatch" &&
        any(k -> haskey(config, k), ("output_floor", "ny_output_floor", "floor_ramp")) &&
        @warn "output_floor, ny_output_floor and floor_ramp apply only to thermal_formulation " *
              "\"full_load_dispatch\"; this run ignores them"
    if !o["internal_interface_slack"] && !o["zonal_shedding"]
        @warn "Hard internal interfaces without zonal_shedding: load behind a binding interface can only go unserved " *
              "through the reference-bus slack, whose injection would have to cross the same interface, so steps " *
              "may be infeasible."
    end
    overlap_days, horizon, interval = o["overlap_days"], o["horizon"], o["interval"]
    (24 * overlap_days) % interval == 0 ||
        error("overlap_days ($(overlap_days)) must be a whole number of steps of interval ($(interval) h)")
    # The year's last step starts in its last `interval` hours and needs `horizon` hours of series, some of them after
    # 31 December
    hours_after_needed = (cld(YEAR_HOURS, interval) - 1) * interval + horizon - YEAR_HOURS
    overlap_days == 0 || 24 * overlap_days >= hours_after_needed ||
        error("overlap_days ($(overlap_days)) must give the year's last step its horizon: at least " *
              "$(cld(hours_after_needed, 24)) days with horizon $(horizon) h and interval $(interval) h")
    return
end

###############################################################################
# flexible_demand (the formulation is in src/flexible_demand.jl)
###############################################################################

# NYSERDA's values for 2040 (Current Policy case), as the GenX team passed them on, used for a component or field that
# simulation.json leaves out. NYSERDA gives the same values for 2050. For 2030 and 2035 it gives an EV fraction of
# 0.125 with 6-hour windows, and a residential heating fraction written as "0.033%" with 4-hour windows: as written, a
# fraction of 0.00033, or 0.033 if the percent sign is a slip.
const FLEX_COMPONENTS = ("ev", "res")
const FLEX_DEFAULTS = Dict(
    "ev" => (fraction=0.20, max_advance_hours=6, max_delay_hours=6),
    "res" => (fraction=0.10, max_advance_hours=4, max_delay_hours=4),
)
const FLEX_FIELDS = ("fraction", "max_advance_hours", "max_delay_hours")

"""
    flexible_demand_settings(spec, horizon)

Read the settings of each flexible component (`ev`, `res`) from `spec`, simulation.json's `flexible_demand` object
(`nothing` when the key is absent). A component or field that `spec` leaves out takes its value from FLEX_DEFAULTS.
Stops with an error on an unknown component or field, a `fraction` outside [0, 1], or a window
(`max_advance_hours`, `max_delay_hours`) that is not a whole number of hours from 0 to `horizon` - 1. Returns a Dict
from component to (fraction, max_advance_hours, max_delay_hours).
"""
function flexible_demand_settings(spec, horizon)
    spec === nothing && (spec = Dict{String, Any}())
    spec isa AbstractDict || error("flexible_demand must be an object whose keys are \"ev\", \"res\" or both")
    unknown = setdiff(collect(keys(spec)), collect(FLEX_COMPONENTS))
    isempty(unknown) ||
        error("flexible_demand: unknown component(s) $(join(unknown, ", ")); the flexible components are ev and res")
    settings = Dict{String, NamedTuple{(:fraction, :max_advance_hours, :max_delay_hours), Tuple{Float64, Int, Int}}}()
    for c in FLEX_COMPONENTS
        s = get(spec, c, Dict{String, Any}())
        s isa AbstractDict ||
            error("flexible_demand.$(c) must be an object with any of the keys $(join(FLEX_FIELDS, ", "))")
        bad = setdiff(collect(keys(s)), collect(FLEX_FIELDS))
        isempty(bad) ||
            error("flexible_demand.$(c): unknown key(s) $(join(bad, ", ")); the keys are $(join(FLEX_FIELDS, ", "))")
        default = FLEX_DEFAULTS[c]
        fraction = get(s, "fraction", default.fraction)
        (fraction isa Real && !(fraction isa Bool) && 0 <= fraction <= 1) ||
            error("flexible_demand.$(c).fraction must be a number from 0 to 1, not $(repr(fraction))")
        hours = Int[]
        for k in ("max_advance_hours", "max_delay_hours")
            h = get(s, k, getproperty(default, Symbol(k)))
            (h isa Integer && !(h isa Bool) && 0 <= h < horizon) ||
                error("flexible_demand.$(c).$(k) must be a whole number of hours from 0 to $(horizon - 1), shorter " *
                      "than the horizon ($(horizon) h), not $(repr(h))")
            push!(hours, h)
        end
        settings[c] = (fraction=Float64(fraction), max_advance_hours=hours[1], max_delay_hours=hours[2])
    end
    return settings
end
