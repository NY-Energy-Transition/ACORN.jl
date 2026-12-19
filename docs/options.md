# Run options

A run's `simulation.json` sets the years to simulate and the model's options. `src/FULL_SIMULATION.jl` reads it;
`runs/test_run/simulation.json` is an example with the required keys.

`src/options.jl` lists every key with its default, the check its value must pass and the input files it makes a run
read. A key that is not an option stops the run, and the error suggests an option with a similar name, such as
`transmission_ratings` for a misspelled `transmision_ratings`. Keys that start with `_`, such as `_comment`, are
skipped. Before it builds anything, a run checks every value and every input file it will read. If a file is missing,
it stops and lists the missing files under the option and value that make the run read them, or under "every run";
`--check` runs only these checks (`docs/running.md`).

## Required keys

- `sim_years`: the years to simulate, as one year (`1983`), a list (`[1994, 2012, 2013]`) or a range
  (`{"start": 1982, "end": 2018}`).
- `horizon`: how many hours ahead each optimization looks (48 in `test_run`).
- `interval`: the hours from the start of one optimization to the start of the next (24 in `test_run`).
- `base_power`: Sienna's base power in MVA for the system and its generators (usually `100`).
- `load_scaling`: multipliers for the four load series in `time_series/<CLIMATE_SCENARIO>`: `base` for
  `load_baseline_<YEAR>.csv`, `res` for `load_resstock_<YEAR>.csv`, `com` for `load_comstock_<YEAR>.csv` and `ev` for
  `load_ev_<YEAR>.csv`.
- `interconnect_prices`: the cost of importing energy from the neighboring systems, in $/MWh, one price per system
  (the `interface` column of `config/grid/external_interconnects.csv`: PJM, NEISO, IESO, HQ), the same in every hour;
  a negative price is set to 0. Raise or lower them to test how much the results depend on imports. In `test_run`
  they are 50 $/MWh, below the hydrogen units' marginal cost (about 178 $/MWh), so the model uses imports, up to the
  tie limits and transmission limits, before the hydrogen units. The run prints the import prices and the hydrogen
  units' marginal costs at startup.
- `load_shed_penalty`: in $/MWh. With `zonal_shedding`, it is the cost of unserved load at the `Shed_<bus>` units;
  without `interface_penalty`, it also sets the cost of interface slack. Without `zonal_shedding`, unserved load falls
  to the PTDF reference bus (the network slack that PowerSimulations adds) at PowerSimulations' own fixed cost.
- `fuel_price_file`: the fuel price file, relative to the repository root: `time_series/fuelPriceWeekly_2023.csv` in
  `test_run`.

## Optional keys

Each optional key has the default given with it. `src/network_options.jl` describes the network options.

### Network and transmission

- `transmission_ratings`: `"static"` (default) or `"dynamic"`. `"dynamic"` scales the limits of the internal
  interfaces and the ratings of the lines that have their own rating (three border lines) by hourly ratios in
  `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv` (in `time_series/<CLIMATE_SCENARIO>`, from
  `preprocessing/make_ratings.py`).
- `branch_flow_limits`: `"auto"` (default) or `"always"`. A branch with no rating in the network data gets 99999 MW,
  which never binds. With `"auto"`, `transmission_ratings: "static"` and `price_duals: false`, the branches are
  built unrated and have no flow limits; each branch with a rating in the network data gets an interface of its own,
  `BR_<branch>`, that limits its flow to that rating without slack, like the branch's own limits
  (`branch_rating_interfaces` in `src/network_options.jl`). The branches' flows are still computed and stored, and
  the interface limits, which sum them, still apply. The branches' limit constraints hold most of the model's
  nonzeros, and dropping them made each linear step 3 to 5 times faster with HiGHS, with the same objective from the
  same starting state. `"always"`, `transmission_ratings: "dynamic"` and `price_duals: true` keep the branches' own
  limits: `"dynamic"` scales the rated lines' ratings by hour, and `price_duals` records the duals of the limit
  constraints.
- `monitored_branches`: `"limited"` (default) or `"all"`. With `"limited"`, PowerSimulations builds flows only for the
  monitored branches (`monitored_branch_set` in `src/network_options.jl`). These are the branches whose flows a
  constraint other than a 99999 MW limit uses, the branches that join two zones or regions, and the circuits in parallel
  with another. The first group is every branch with a rating in the network data, every branch of an interface (the
  `BR_` interfaces, `IF_1` to `IF_14`, the corridors and the `Ties_` interfaces) and every branch with an hourly rating.
  The other branches, unrated and within one zone or region, stay in the PTDF network and still carry flow; the option
  relies on the PTDF network model, the only one ACORN builds. `branch_flows.csv` still has every branch: the
  unmonitored branches' flows are computed from the PTDF and the buses' net injections, and the run applies the same
  computation to the monitored branches, compares it with their built flows and warns if the two differ by more than
  0.000001 MW. `results.nc` (`results_detail: "full"`) has the monitored branches' flows only. If the built model lacks
  the flow of a branch that a constraint uses, the run stops after the build, before the first step. With no branch
  limits (the default, in which the `BR_` interfaces hold the ratings), the solver gets the same model either way, and
  `"limited"` saves only time outside the solver. In a 21-day test of the GenX least-cost run with `neighbors: "nodes"`
  (Gurobi on one thread, every step solved from scratch), a step took 17.4 s instead of 21.9 s: 9.6 s instead of 13.9 s
  outside the solver, and 7.8 s instead of 8.0 s in it. With branch limits, `"limited"` also leaves out the 99999 MW
  limits of the unmonitored branches, which never bind, and with `price_duals` their duals, which would be 0. The model
  is then smaller, so the solver can stop at a different solution than with `"all"`, both within `mip_gap` of the
  optimum. `"all"` builds every branch's flow.
- `internal_interface_slack`: `false` makes `IF_1` to `IF_14` hard limits; the import corridors keep their slack.
  Default `true`.
- `interface_penalty`: the cost of interface slack, in $/MWh. Without it, `load_shed_penalty` is applied to a per-unit
  slack, so an overload costs `load_shed_penalty / base_power` $/MWh (50 $/MWh in `test_run`).
- `external_buses`: `false` (default) or `true`, for `neighbors: "sources"`; `"nodes"` always builds the external
  buses. `true` builds the ISO-NE, PJM and IESO buses, the branches to them and the corridors, as britols/sienna_ny
  does. Nothing is injected at those buses when the Sources sit on New York's, so their branches carry only loop flow
  from New York's own dispatch, and the lowest of NYgrid's ratings on the border branches (29-37 at 200 MW, 66-134 at
  315 MW and 48-100 at 450 MW) then limit transfers inside New York, such as from Niagara to New York City.

### Neighbors and ties

- `neighbors`: `"sources"` (default) or `"nodes"`. `"nodes"` builds ISO-NE, PJM (as PJM_East and PJM_Rest) and IESO as
  load and generators on their external buses, from the tables in `config/neighbors/` and the `neighbor_*_<YEAR>.csv`
  series, builds the links in `config/grid/hvdc_config.csv`, and keeps only the HQ rows of `external_interconnects.csv`
  as Sources. Only New York's load, wind and solar set the reserve requirements, and only New York's units provide
  reserves. It needs `zonal_shedding: true`, and shedding at the external buses is reported separately from New York's.
  `docs/neighbors.md` describes the inputs and outputs.
- `neighbor_ev`: `false` (default) or `true`, for `neighbors: "nodes"` (with `"sources"` it has no effect). `true`
  adds each region's EV load from `neighbor_ev_<YEAR>.csv` (in MW, with the columns of `neighbor_load_<YEAR>.csv`) to
  its buses, in the same shares, without the monthly load factors (`docs/neighbors.md`).
- `neighbor_renewables`: `"units"` (default) or `"bus"`, for `neighbors: "nodes"`. `"bus"` builds each external bus's
  wind units as one wind unit, its solar units as one solar unit and its hydro units as one hydro unit, with the
  units' summed `Pmax` and their capacity factors averaged weighted by `Pmax` (`docs/neighbors.md`). `zonal.nc` and
  `unit_summary.csv` report the merged wind and solar units as the types `wind` and `solar`.
- `tie_limits`: `"static"` (default) or `"hourly"`. `"hourly"` sets hourly tie limits (import and export caps per
  Source) from `tie_limits_<YEAR>.csv` (MW columns `<Source>_import` and `<Source>_export`). With
  `neighbors: "nodes"`, which builds no Sources for ISO-NE, PJM and IESO, the file's columns for those Sources cap the
  flows on the regions' border branches and links, with a slack at `interface_penalty` (the `Ties_*` interfaces in
  `docs/neighbors.md`).
- `neighbor_tie_caps`: `"hourly"` (default) or `"static"`. With `neighbors: "nodes"` and `tie_limits: "hourly"`,
  `"static"` builds no `Ties_*` interfaces, so the flows to ISO-NE, PJM and IESO are limited by the border branches'
  ratings, the corridors and the links' limits (`hvdc_config.csv`); the HQ Sources keep their hourly caps.
- `tie_hurdle`: a cost in $/MWh (default 0) on the net flow between New York and each neighbor (ISO-NE, PJM and
  IESO), in either direction, for `neighbors: "nodes"`. The shedding penalty is the same in every region, so without
  the cost the optimizer is indifferent between shedding in New York and in a neighbor, and it can send power to a
  neighbor that is shedding while New York sheds too. With it, a region that is shedding keeps its own power, as an
  operator cuts exports before shedding its own load, and power still flows wherever the price difference exceeds the
  cost. The objective includes the cost (`docs/neighbors.md`).
- `source_schedules`: `"none"` (default) or `"fixed"`. `"fixed"` fixes the flow of each Source with a column in
  `tie_schedule_<YEAR>.csv` (`datetime` as in `tie_limits_<YEAR>.csv`, then MW per Source, such as `Source_HQ_D_48`;
  positive into New York, negative out of it) to that column in every hour. Its flow costs nothing, and its
  `tie_limits` caps no longer apply; a schedule above its static caps in `external_interconnects.csv` is followed,
  with a warning. Sources without a column are unchanged. With `neighbors: "nodes"`, only the HQ Sources remain.
- `export_price`: what an export earns, in $/MWh (default 0.01, so the model exports only output it cannot use in NY).
  The run warns if it is above the cheapest import price, because the model could then import power and export it
  again for a profit, to the same neighbor or another, up to the tie limits and transmission limits.
- `source_reservation`: `false` drops the binary variable that prevents a Source from importing and exporting in the
  same hour. Default `true`.

### Load and shedding

- `ny_load_multiplier`: a number that multiplies New York's load after `load_scaling`, so that a sensitivity run can
  change the load by a share without restating a run's levels: 1.05 raises every hour's load at every New York bus by
  5%. Distributed solar, small hydro and the neighbors' load are unchanged. Default 1.0.
- `flexible_demand`: the part of the EV (`ev`) and residential (`res`) load that the model can serve earlier or later
  than its series gives, as in GenX's flexible demand. The `res` component is the load that residential heat pumps add
  (ResStock), so it takes NYSERDA's figures for residential heating. With the default values:

  ```json
  "flexible_demand": {
    "ev":  {"fraction": 0.20, "max_advance_hours": 6, "max_delay_hours": 6},
    "res": {"fraction": 0.10, "max_advance_hours": 4, "max_delay_hours": 4}
  }
  ```

  At each load bus, the flexible load of a component in each hour is `fraction` times the component's part of the bus's
  load (before distributed PV and small hydro are subtracted). The model can defer it by up to `max_delay_hours` hours
  or serve it up to `max_advance_hours` hours early, with no loss of energy. The load a component adds at a bus in any
  hour is at most its largest flexible load there over the run, and the components at a bus together take out at most
  the bus's load net of distributed PV and small hydro, so that no bus's load goes below 0. A `fraction` of 0 turns a
  component off; the windows are whole numbers of hours shorter than `horizon`. Without the `flexible_demand` key, and
  for any component or field it leaves out, the model uses the values above: NYSERDA's for 2040 in its Current Policy
  case, as the GenX team passed them on. NYSERDA gives the same values for 2050. Flexible demand is therefore on unless
  `simulation.json` sets both fractions to 0. For 2030 and 2035 NYSERDA gives EV charging 0.125 with 6-hour windows and
  residential heating "0.033%" with 4-hour windows. As written that is a fraction of 0.00033; if the percent sign is a
  slip, it is 0.033. Within a step, the windows are cut at the end of the horizon, so no load is still owed, or served
  early, at the horizon's end. Load still owed at the end of a step's interval must be added within `max_delay_hours`
  hours of the next step's start, and load served early must be taken out within `max_advance_hours` hours. Load
  deferred late in an interval, whose window reaches past the interval's end, can therefore be added up to
  `max_delay_hours` - 1 hours later than its window allows; load served early can be taken out up to
  `max_advance_hours` - 1 hours later. Each MWh taken out of its hour, whether it is served later or was served earlier,
  costs 0.01 $/MWh (`FLEX_SHIFT_COST`), so that the model does not move load between hours of equal cost.
  `src/flexible_demand.jl` gives the formulation; `flexible_demand.csv` in the results lists the flexible devices, one
  per load bus and component, with the energy each shifted.
- `zonal_shedding`: `true` adds a `Shed_<bus>` unit at every load bus at `load_shed_penalty` $/MWh, so load can go
  unserved inside a zone when a binding interface limits that zone's imports. The `Shed_` units appear among the
  ThermalStandard results. Default `false`.

### Thermal units

- `thermal_formulation`: `"basic_dispatch"` (default; every ThermalStandard unit, which includes the nuclear and
  hydrogen units, runs at or above Pmin), `"dispatch_no_min"` (continuous, 0 to Pmax), `"basic_uc"` (on/off
  binaries) or `"full_load_dispatch"` (below). Use one of the last three when units should be able to produce nothing
  in some hours, such as a large gas fleet kept for reliability.
  - `"full_load_dispatch"` runs each thermal unit without a floor from 0 to Pmax, as `"dispatch_no_min"` does, but
    prices each MWh at the unit's heat rate at full output, `HeatRateLM_1 + HeatRateLM_0 / Pmax`, times its fuel
    price, and the outputs count fuel and CO2 at that rate; the run stops if a unit's rate is not positive. Under
    `"dispatch_no_min"`, the objective charges only `HeatRateLM_1`. Units that must keep running (nuclear, for now)
    can be held at a floor (`output_floor`, `ny_output_floor`) with ramp limits (`floor_ramp`). The formulation has no
    start costs and no minimum up or down times (`src/model/full_load_dispatch.jl`).
- `output_floor`, with `"full_load_dispatch"`: `"practice"` (default), `"engineering"` or `"none"`. A unit's floor, the
  smallest fraction of its Pmax that it produces in any hour, is its value in the column `floor_practice` or
  `floor_engineering` of `nuclear_config.csv` (unless `ny_output_floor` is set) or the neighbors' `thermal_config.csv`;
  a table without the column, or an empty cell, gives no floor. The practice floor is the output a plant runs at in
  operation: its available capacity (an availability factor below 1, for refueling outages) less any output it can
  shed while still running. The engineering floor, the lowest output a unit can hold, is for sensitivity runs. Which
  to use is a modeling choice: the PTDF and the interfaces model the network, so a floor binds only in hours when a
  surplus of other supply reaches the unit with no binding constraint between them. Each nonzero floor in a run's
  tables needs its source cited beside it, in a source column or the run's README.
- `ny_output_floor`, with `"full_load_dispatch"`: a number from 0 to 1, the floor of every New York nuclear unit (each
  row of `nuclear_config.csv`) as a fraction of its Pmax, in place of `output_floor`'s column; 0 gives them no floor.
  With `neighbors: "nodes"`, the units of ISO-NE, PJM and IESO keep their floors from `output_floor`'s column. A
  floor of 1.0 reproduces the fixed New York nuclear output of ny-clcpa2050's MATLAB model: a unit with a floor starts
  the simulation at its Pmax, so each New York nuclear unit then produces its Pmax in every hour and never ramps.
  `timing.json` records each unit's floor. Without the key, `output_floor` sets New York's floors too.
- `floor_ramp`, with `"full_load_dispatch"`: the most the output of a unit with a floor changes in an hour, by unit
  type, in fractions of Pmax. `{"nuclear": {"up": 0.25, "down": 0.25}}` gives the `Ramp_Up_Percentage` and
  `Ramp_Dn_Percentage` of nuclear in the GenX cases that ny-energy-transition builds runs from (`Thermal.csv`). A unit
  with a floor whose type has no entry keeps its table's ramp limit (`maxRamp10`). Default: no entries.
- `thermal_derating`, with `"full_load_dispatch"`: `false` (default) or a quantile q between 0 and 1. In each hour a
  unit of `thermal_config.csv`, `nuclear_config.csv` and `hydrogen_config.csv` (and, with `neighbors: "nodes"`, each
  neighbor thermal unit) produces at most its available share of Pmax less its upward reserves, and a unit with a
  floor at least its floor times that share.
  - A unit's share out follows its type's forced outage rate at the hour's temperature in its zone or region. The rates
    are Table 5 of Murphy, Lavin and Apt (2020, Applied Energy 262, 114424, doi:10.1016/j.apenergy.2019.114424):
    capacity-weighted rates for PJM's generators in 1995–2018, from −15 to 35 °C in 5 °C steps, with each forced
    derating counted by the capacity it takes. Rates are interpolated between steps and held at the end values
    outside them. ACORN's Pmax is nameplate capacity, and the rates are shares of it. They leave out the routine loss
    of capacity in hot air and warm cooling water, which the generators' outage reports do not count as deratings, so
    ACORN's thermal units still reach their nameplate capacity in the hottest hours unless a forced outage takes some
    of it.
  - Types: combined cycles (with or without carbon capture) and hydrogen units take the CC rates; combustion turbines
    and jet engines CT; internal combustion DS; steam turbines ST (PJM's are mostly coal); nuclear NU.
  - Each fleet (New York, ISO-NE, IESO, PJM) loses the q quantile of its capacity out, from a normal approximation
    in which generators fail independently given the temperatures, shared among its units in proportion to their
    rates. ACORN treats each row of a table as generators of the mean size of PJM's generators of its type (238 MW for
    CC, 68 for CT, 3.4 for DS, 270 for ST, 1,063 for NU), or as one generator if the row's capacity is smaller. At 0.5
    each unit's share out is its rate. At 0.9, every hour has the capacity out that is exceeded one time in ten at its
    temperatures, so q above 0.5 is a stress case, not an expected year.
  - Needs the series `temperature_<year>.csv` (`docs/inputs.md`), and with `overlap_days` the previous and next
    years' files too. A file whose `datetime` column does not hold ACORN's 2019 timestamps, or with a value outside
    −60 to 60 °C, stops the run. The log prints each fleet's mean and lowest available share
    (`src/model/thermal_derating.jl`).
- `heat_rate_basis`: `"hhv"` (default) or `"lhv"`, the heating value at which the unit tables give their heat rates, in
  MMBtu per MWh (`HeatRateLM_1` and `HeatRateLM_0` of `thermal_config.csv` and of the neighbors' `thermal_config.csv`,
  and `hydrogen_heat_rate` of `hydrogen_config.csv`). ACORN's CO2 factors are per MMBtu at the higher heating value
  (HHV), as the EPA GHG Emission Factors Hub gives them (`src/post_process.jl`). Its fuel prices, the hydrogen units'
  `hydrogen_fuel_price`, `rng_fuel_price` and the `COST_1` of the neighbors' hydrogen and renewable natural gas units
  are taken to be per HHV MMBtu too, as U.S. fuel prices are quoted. Their sources do not state a basis, and neither
  does GenX's fuel table, the source of the hydrogen prices in runs built from GenX's portfolios. GenX's gas and
  renewable natural gas prices are those of the 2025 New York State Energy Plan's pathways analysis, and NYSERDA's New
  York State Hydrogen Assessment (April 2025, appendix A.3.1) converts the hydrogen burned for power to mass at
  hydrogen's HHV, 134.4 kBtu/kg, which suggests, but does not state, an HHV basis for the plan's prices. `"lhv"` reads
  the heat rates as lower heating value (LHV) rates, for a sensitivity run on inputs whose basis is not stated. Each
  fuel-burning unit's heat rates are then multiplied by its fuel's ratio of higher to lower heating value before the
  model is built. Its fuel use, fuel cost and CO2 per MWh rise by that ratio, in the dispatch and in every output.
  - The ratios are 1.108 for natural gas and renewable natural gas, 1.070 for distillate fuel oil (Fuel Oil 2), kerosene
    and residual oil (Fuel Oil 6), 1.054 for coal and 1.183 for hydrogen. They come from GREET's heating values (Argonne
    National Laboratory), as the Hydrogen Analysis Resource Center publishes them
    (https://h2tools.org/hyarc/calculator-tools/lower-and-higher-heating-values-fuels, accessed 18 December 2026), with
    coal's for electric power production. The table does not list kerosene, which takes conventional diesel's ratio, and
    GREET derives residual oil's lower heating value with diesel's ratio. Hydrogen's ratio comes from the heating values
    that `hydrogen_balance` uses, from the Alternative Fuels Data Center, which GREET's table matches.
  - A neighbor unit without a `fuel_price_column` costs a constant `COST_1` $/MWh. If its fuel has a ratio and its
    `HeatRateLM_1` is positive, as for the hydrogen and renewable natural gas units that genx-tools writes (whose
    `COST_1` is the heat rate times the fuel price), its `COST_1` is multiplied by the ratio too. Uranium and biomass
    have no ratio, so nuclear and biomass units are unchanged.
  - With `"lhv"`, the run stops if one of New York's thermal units, or a neighbor unit with a `fuel_price_column`, burns
    a fuel with no ratio (`src/model/heat_rate_basis.jl`).
- `ny_gas_fuel`: `"gas"` (default) or `"rng"`, the fuel of New York's gas units (`FuelType` Natural Gas or NG in
  `thermal_config.csv`). With `"rng"` they burn renewable natural gas at `rng_fuel_price` in every hour, in place of
  their zone's gas price in `fuel_price_file`, with the same heat rates. `zonal.nc`, `unit_summary.csv` and
  `co2_by_unit.csv` label their fuel `rng` and count their CO2 as biogenic, at EPA's 52.07 kg/MMBtu for biogas: in
  `co2_biogenic_t`, not in `co2_t`. New York's hydrogen units keep the fuel that `hydrogen_fuel` sets, and the
  neighbors' units keep theirs.
- `rng_fuel_price`: the price of renewable natural gas, in $/MMBtu, the same in every hour, for New York's gas units.
  `ny_gas_fuel: "rng"` needs it; a run with `ny_gas_fuel: "gas"` ignores it, with a warning.

### Storage and hydro

- `storage_discharge_cost`: the cost of discharging storage, in $/MWh, standing for wear (default 1). Storage then
  cycles only when the price difference between hours covers it, and charging and discharging in the same hour,
  which wastes energy, always costs something.
- `storage_reservation`: `true` adds the binary variable that prevents a storage unit from charging and discharging
  in the same hour, which makes every step a mixed-integer problem. Default `false`: with a positive
  `storage_discharge_cost` the binaries are not needed, and every step is a linear problem unless
  `source_reservation` or `thermal_formulation` adds binaries of its own.
- `hydro_energy_periods`: `true` holds the large hydro units named in `hydro_periods_<YEAR>.csv` to an energy per
  period instead of an hourly limit. The file has a `datetime` column and, per unit, the period of each hour (for the
  Niagara and St. Lawrence plants, the 48 quarter-months of the year). A unit's energy in a period is its
  `hydro_<YEAR>.csv` series times Pmax, summed over the period's hours; Pmax is raised to the unit's largest period mean
  when that is higher. Before the simulation, each period's energy is split across its hours by peak shaving against
  New York's net load (load less available wind and utility-scale solar). Each such unit is a `HydroTurbine` fed by a
  `HydroReservoir` whose level is energy (HydroPowerSimulations' `HydroEnergyModelReservoir`). Each step's share of a
  period flows into the reservoir in the step's first hour of that period, so a step can use the energy that earlier
  steps of the period left unused but not the energy of later steps. In the last hour of each period the reservoir
  empties, and whatever is left is spilled; it spills at no other time. `hydro_energy_periods.csv` in the results lists
  each period's hours and energy; with `results_detail: "full"`, `results.nc` holds the reservoirs' levels (MWh) in
  `EnergyVariable__HydroReservoir_UC` and their spills (per unit of the 100 MW base) in
  `WaterSpillageVariable__HydroReservoir_UC`. Default `false`: every large hydro unit is limited hour by hour by its
  series.

### Solver and steps

- `solver`: `"gurobi"` (default) or `"highs"`, in upper or lower case.
- `mip_gap`: the solver's relative MIP gap (default 0.01).
- `time_limit`: the solver's time limit for each step, in seconds (default 10000).
- `threads`: the number of threads the solver uses (default: the solver's own).
- `results_cache_mib`: the size, in MiB, of PowerSimulations' results cache, the memory that keeps results already
  written to the run's results file so they can be read back (default 128; PowerSimulations' own default is 1024). It
  sets how many written results stay in memory, not how often results are written.
- `start_step`: the first step to simulate, counting steps of `interval` hours from 1 January (default 1).
- `max_steps`: the most steps to simulate from `start_step` (default: to the end of the year); with `start_step`, it
  selects a window of the year.
- `overlap_days`: n, a whole number of days from 0 to 31 (default 0); 24n must be a multiple of `interval` and at least
  `horizon` - `interval` (otherwise the run stops and says how many days it needs). With n above 0, a year run on its
  own, as when the years of a climate experiment run in parallel, starts n days before 1 January, on the last n days of
  the previous year's series, and its last steps look ahead into the next year's series, both from the run's series
  folder (`<name>_<YEAR - 1>.csv` and `<name>_<YEAR + 1>.csv`). The year then starts from the state that these warm-up
  steps leave (storage levels, flexible demand's backlog and the other states that PowerSimulations carries from one
  step to the next) instead of the initial values, and 31 December gets a step of its own: with horizon 48 and interval
  24 the year has 365 steps, where without the option it has 364 and the outputs end at 30 December 23:00, since 31
  December falls only in the last step's horizon. No step starts after 31 December, since such a step cannot change the
  year's results; the next year's hours serve only as the horizon of the year's last steps. Every output covers the
  year's hours only, and `timing.json` records the overlap (`docs/outputs.md`).

  If the folder has none of a neighboring year's seven core series (`hydro`, `wind`, `solar` and the four `load_`
  series), as for the first or last year of a climate experiment, there is no overlap on that side: the run prints a
  note and `timing.json` records null for that year. The run stops if the folder has some but not all of them, or has
  all of them but lacks that year's file of another series the run reads (such as `tie_limits` or `hydro_periods`). With
  `start_step` above 1, the simulation starts n days before the window, taking any of those days that fall before 1
  January from the previous year's series (or starting on 1 January if the folder has none). The fuel prices, which one
  file gives for every weather year, wrap around: the days before 1 January take the file's December prices and the days
  after 31 December its January prices. With `hydro_energy_periods`, each neighboring year's periods are numbered apart
  from the year's, so the previous year's last quarter-month does not merge with the year's own, and the reservoirs
  still start the year empty. Only the year's periods can raise a unit's Pmax, and an overlap period whose mean is above
  Pmax has its energy cut to Pmax in each of its hours. Each flexible demand device's capacity and each `Shed_` unit's
  size are the largest values over the overlap's hours and the year's.
- `warm_start`: `true` gives the solver the previous step's solution as a starting point. With HiGHS, that start
  discards the basis HiGHS would otherwise reuse from the previous solve, which made each linear step 5 to 10 times
  slower. Gurobi uses the start values (its `Start` attribute) only in mixed-integer problems; with them it was not
  measured. Default `false`.

### Outputs

- `price_duals`: `true` records balance, branch and interface duals, adds each zone's hourly LMP to `zonal.nc`, and
  writes `ptdf.csv` and `interface_branches.csv`; with `results_detail: "full"`, `scripts/nodal_prices.py` turns them
  into hourly nodal and zonal prices. Default `false`.
- `results_detail`: `"zonal"` (default) or `"full"`. Every run writes `zonal.nc` (hourly results by zone),
  `unit_summary.csv` and ACORN's CSV files. `"full"` also writes PowerSimulations' own tables to `results.nc`, which
  `scripts/nodal_prices.py` needs; for a year of a 2040 portfolio, `results.nc` takes about 37 MB.
- `hydrogen_fuel`: `"hydrogen"` (default) or `"rng"`, the fuel of the hydrogen units in the CO2 outputs: New York's and,
  with `neighbors: "nodes"`, the neighbors' units with `FuelType` Hydrogen. With `"rng"` they burn renewable natural
  gas: `zonal.nc` labels their fuel `rng`, as `co2_by_unit.csv` does for New York's units, and counts their CO2 as
  biogenic, at EPA's 52.07 kg/MMBtu for biogas: in `co2_biogenic_t`, not in `co2_t`. The dispatch is the same either
  way, except with `heat_rate_basis: "lhv"`, which converts the units' heat rates at the ratio of the fuel they burn:
  1.183 for hydrogen and 1.108 for renewable natural gas.
