# ACORN's outputs

This document is the results schema, version 5. Each year's `timing.json` records the version in `schema_version`.
A change to the layout, a file's name or a column's name or meaning raises the version, and this document says what
changed.

## Layout

A run writes each simulated year to one folder:

```
<OUTPUT_DIR>/<year>/
```

`config.env` sets `OUTPUT_DIR` to `runs/<run>/output/<climate>`, so a run's results are in
`runs/<run>/output/<climate>/<year>/`. A batch job (`batch/`) writes to

```
<RESULTS_ROOT>/<batch>/<run>/<variant>/<climate>/<year>/
```

where `<batch>` is the batch spec's `name`: `test_run_options` for `batch/examples/test_run.toml`, or a name such as
`current_policy` for a batch of GenX's Current Policy portfolios.

PowerSimulations works in a staging folder beside the year's folder, `<OUTPUT_DIR>/.<year>.partial/`. When the run has
written every output, it moves them into `<OUTPUT_DIR>/<year>/`, replacing an earlier run of that year, and deletes the
staging folder with PowerSimulations' results file. A run that fails leaves the earlier results in place and the staging
folder for inspection. A run stops with an error before building the system if `<OUTPUT_DIR>/<year>/` exists, isn't
empty and has no `timing.json`, so that it never deletes a folder it didn't write.

## Files

Times are 2019 timestamps whatever the simulated year (`DateTime`, one row per simulated hour of the year), since ACORN
labels every input series with 2019 timestamps. With `overlap_days`, the run also simulates days of the previous and
next years (`overlap_days` in `docs/options.md`). The hourly files cover only the year's hours (or those of the window
that `start_step` and `max_steps` select), and `optimizer_stats.csv` only the year's steps; `timing.json` records the
warm-up steps (below). Power is in MW and energy in MWh unless a column's name says otherwise. NY zones are A to K; with
`neighbors: "nodes"`, the neighbor regions are ISONE, PJM_East, PJM_Rest and IESO.

| File | Written | One row per | Columns |
|---|---|---|---|
| `zonal.nc` | always | | the hourly results by zone, below |
| `unit_summary.csv` | always | unit | below |
| `results.nc` | `results_detail: "full"` | | PowerSimulations' tables, below |
| `timing.json` | always | | `schema_version`, `run_name`, `climate_scenario`, `year`, steps, horizon and interval, solver and MIP gap, build, execute and solve seconds, `objective_total`, `flexible_demand_shifted_mwh` (by component, the energy flexible demand moved out of its hour, earlier or later), `overlap` (below), `floors` (by region, `NY` for New York, the floor of each unit that has one as a fraction of its Pmax, from `output_floor` and `ny_output_floor`; null without `full_load_dispatch`), `peak_memory_gb` (the Julia process's peak resident memory, `Sys.maxrss()`, in GB of 2^30 bytes; results written before it was added lack it), `staging_gb` (the staging folder's size at its largest, just before `timing.json` is written, in GB of 2^30 bytes: PowerSimulations' results file, its serialized problems and the run's other outputs; with the folder in memory, it adds to `peak_memory_gb`), `stage_seconds` and `stage_peak_memory_gb` (for `packages`, `system`, `build`, `execute` and `post_process`: each stage's own seconds, the first starting at the script's first line, and the process's peak memory up to the stage's end), `julia_threads`, `solver_package_version` (HiGHS.jl's or Gurobi.jl's), and the run's options, including `output_floor`, `ny_output_floor`, `ny_load_multiplier`, `results_detail`, `warm_start`, `branch_flow_limits`, `branch_formulation` (`StaticBranch` or `StaticBranchUnbounded`), `branch_rating_interfaces` (the number of `BR_` interfaces in `interfaces.csv`), `monitored_branches` and `monitored_branch_count` (the number of monitored branches, counting each circuit of a parallel pair; every branch with `"all"`), `threads`, `results_cache_mib`, `time_limit`, `overlap_days`, `hydrogen_fuel`, `ny_gas_fuel` and `rng_fuel_price`; results written before these fields and options were added lack them |
| `status.json` | always | | `run_status`, PowerSimulations' final status |
| `simulation.log` | always | | PowerSimulations' log |
| `optimizer_stats.csv` | always | step | PowerSimulations' optimizer statistics: objective, termination status, solve time, MIP gap |
| `branches.csv` | always | branch | `branch`, `kind`, `from_bus`, `to_bus`, `from_zone`, `to_zone`, `rating_mw` (the rating in the network data, also for a branch whose flow a `BR_` interface limits), `hourly_rating`, `hours_at_limit` |
| `branch_flows.csv` | always | hour | `DateTime`, then one column per branch: flow from its from-bus to its to-bus. With `monitored_branches: "limited"` (the default), the unmonitored branches' flows are computed from the PTDF and the buses' net injections; the run applies the same computation to the monitored branches and compares it with their built flows (`monitored_branches` in `docs/options.md`) |
| `zone_flows.csv` | always | hour | `DateTime`, then one column per pair of zones or regions that a branch or link connects, `<from>-><to>`: net flow from the first to the second |
| `ties.csv` | always | hour and `Source` | `DateTime`, `source`, `bus`, `zone`, `import_mw`, `export_mw`, `import_cap_mw`, `export_cap_mw` (for a Source with a schedule, the schedule's import and export) |
| `interfaces.csv` | always | hour and interface | `DateTime`, `interface`, `flow_mw` (the directed sum of the interface's branch flows), `lb_mw`, `ub_mw`, `slack_up_mw` (flow below `lb_mw`), `slack_down_mw` (flow above `ub_mw`), `kind` (`branch` for a `BR_<branch>` interface, which limits one branch's flow to its rating in the network data, as `branch_flow_limits` in `docs/options.md` describes; `interface` for the others) |
| `unserved_by_zone.csv` | always | hour | `DateTime`, one column per NY zone (then per neighbor region), `reference_bus_unserved_mw`, `reference_bus_excess_mw` |
| `unserved_by_bus.csv` | always | hour and shed unit, hours with shedding only | `DateTime`, `unit`, `bus`, `zone`, `shed_mw` |
| `unserved_summary.csv` | always | NY zone, plus one row for the reference-bus slack | `zone`, `unserved_mwh`, `hours`, `peak_mw`, `longest_run_h` |
| `unserved_summary_neighbors.csv` | `neighbors: "nodes"` | neighbor region | as `unserved_summary.csv` |
| `shed_units.csv` | `zonal_shedding` | shed unit | `unit`, `bus`, `zone`, `peak_load_mw` |
| `co2_by_unit.csv` | always | New York's thermal or hydrogen unit | `unit`, `zone`, `fuel`, `generation_mwh`, `fuel_mmbtu`, `co2_t` (fossil CO2), `co2_biogenic_t` (biogenic CO2, from renewable natural gas: `hydrogen_fuel: "rng"` or `ny_gas_fuel: "rng"`) |
| `co2_hourly_by_zone.csv` | always | hour | `DateTime`, then one column per zone: fossil CO2 in tonnes |
| `curtailment_by_unit.csv` | always | unit | `unit`, `type`, `zone`, `bus`, `pmax_mw`, `available_mwh`, `dispatched_mwh`, `curtailed_mwh`, `hours_curtailed`, `curtailed_share` |
| `curtailment_hourly.csv` | always | hour, zone and type | `DateTime`, `zone`, `type`, `available_mw`, `dispatched_mw`, `curtailed_mw` |
| `curtailment_summary.csv` | always | zone and type | `zone`, `type`, `available_mwh`, `dispatched_mwh`, `curtailed_mwh`, `hours_curtailed`, `curtailed_share` |
| `hydro_energy_periods.csv` | `hydro_energy_periods` | large hydro unit and period of the year | `unit`, `period`, `hours`, `energy_mwh`, `pmax_mw` |
| `flexible_demand.csv` | `flexible_demand` with a fraction above 0 (the default) | flexible demand device (load bus and component) | `device`, `component`, `bus`, `zone`, `capacity_mw`, `fraction`, `max_advance_hours`, `max_delay_hours`, `deferred_mwh`, `added_mwh`, `backlog_end_mwh` |
| `neighbors.csv` | `neighbors: "nodes"` | hour and region | `DateTime`, `region`, `load_mw`, `thermal_mw`, `wind_mw`, `solar_mw`, `hydro_mw`, `storage_discharge_mw`, `storage_charge_mw`, `shed_mw`, `net_export_to_ny_mw`, `net_export_to_neighbors_mw` (PJM_East's flow to PJM_Rest, and its negative for PJM_Rest) |
| `neighbor_ties.csv` | `neighbors: "nodes"` | hour and border branch or link | `DateTime`, `region`, `tie`, `kind`, `ext_bus`, `ny_bus`, `rating_mw`, `flow_to_ny_mw` |
| `ptdf.csv` | `price_duals` | branch | `branch`, then one column per bus number: the branch's PTDF |
| `interface_branches.csv` | `price_duals` | interface and branch | `interface`, `branch`, `direction` |
| `tie_branches.csv` | `price_duals` with `tie_hurdle` | neighbor and border branch | `neighbor`, `branch`, `direction` (1 when the branch's flow from its from-bus counts as flow into New York) |

After a run, `scripts/co2_attribution.jl` adds `co2_summary.csv`, `co2_hourly.csv` and `co2_accounting.csv` to the
year's folder, and `scripts/hydrogen_balance.jl` adds `hydrogen_balance.csv` (below).

In `timing.json`, `steps` is the number of the year's steps (the window's), and `objective_total` and
`flexible_demand_shifted_mwh` cover only those steps; `execute_seconds` and `solve_seconds_total` include the warm-up
steps. Its `overlap` holds `days` (`overlap_days`), `previous_year` and `next_year` (the neighboring years whose series
the run used, or null when it used none), `hours_before` and `hours_after` (the hours taken from them), `warmup_steps`
and `warmup_solve_seconds` (the warm-up steps, simulated before the year or window, and their solve time),
`output_start` and `output_hours` (the first hour of the outputs and their number of hours). With `overlap_days`, the
year starts with the backlog that the warm-up steps leave, so in `flexible_demand.csv`, `deferred_mwh` - `added_mwh`
equals `backlog_end_mwh` less that starting backlog (`export_flexible_demand`).

The docstrings of `export_network_flows` and `export_curtailment` (`src/post_process.jl`), `export_neighbors`
(`src/neighbors.jl`), `write_price_inputs` (`src/network_options.jl`) and `export_flexible_demand`
(`src/flexible_demand.jl`) define each column; `zonal.nc` and `unit_summary.csv` are described below.

Curtailment is available energy that the model did not use. For wind, utility-scale solar and large hydro, available
energy is the hourly capacity factor times Pmax, and curtailment is that minus dispatch. Distributed solar and small
hydro are not dispatched: `FULL_SIMULATION.jl` subtracts them from the bus loads before the optimization. In hours
when they exceed a zone's gross load, the zone's bus loads are set to 0 and the excess is lost. That loss appears
with type `behind_meter` in `curtailment_hourly.csv` and `curtailment_summary.csv`.

## zonal.nc

`zonal.nc` holds hourly results by zone in one NetCDF file. `src/zonal_results.jl` sums PowerSimulations' results in
64-bit floats and stores each array as 32-bit floats (about seven significant digits), compressed with zlib and the
shuffle filter. It writes the file in every run. It has these dimensions:

- `time`: the simulated hours (2019 timestamps, as in the CSV files).
- `zone`: New York's zones with load (A to K), then the other areas of the network's buses, each group sorted. With
  `neighbors: "nodes"` the others are the neighbor regions (ISONE, PJM_East, PJM_Rest and IESO, or whatever regions
  `config/neighbors/loads.csv` and `bus_config.csv` name); with `external_buses: true` they are the external areas,
  which have no load or units. The coordinate `zone_in_new_york` is 1 for a New York zone and 0 for the others; an
  area of New York with no load bus would count among the others. A unit belongs to the zone of its bus.
- `type`: the generation types, below. `wind` and `solar` come last, and only in a run with
  `neighbor_renewables: "bus"`.
- `storage_type`: `battery` (`storage_config.csv` and the neighbors' storage) and `pumped_hydro`
  (`pumped_config.csv`).
- `fuel`: the `FuelType` labels of the units whose fuel is counted (see `unit_summary.csv`, below), as written in
  `thermal_config.csv` (with NG counted as Natural Gas, and both counted as `rng` with `ny_gas_fuel: "rng"`), and the
  hydrogen units' fuel: `hydrogen`, or `rng` with `hydrogen_fuel: "rng"`.
- `reserve`: the reserve products (`Reg_Up`, `Flex_Up`).
- `interface`: the transmission interfaces.
- `zone_pair`: each pair of zones joined by a branch or link, named `<from>-><to>` as the columns of `zone_flows.csv`,
  with the coordinates `zone_pair_from` and `zone_pair_to`.

Each unit's generation type comes from the table that builds it. For a thermal unit (in New York's or a neighbor's
`thermal_config.csv`), the first of the rules from `nuclear` to `other_thermal` that fits its `UnitType` and
`FuelType` sets the type:

- `nuclear`: `nuclear_config.csv`, and a neighbor's thermal unit with `FuelType` Nuclear or Uranium (as genx-tools
  writes them) or `UnitType` Nuclear;
- `hydrogen`: `hydrogen_config.csv`, and a neighbor's thermal unit with `FuelType` Hydrogen;
- `coal`: `FuelType` Coal;
- `gas_oil_steam`: `UnitType` Steam Turbine burning natural gas (`FuelType` Natural Gas or NG), renewable natural gas
  (rng) or oil (Fuel Oil 2, Fuel Oil 6 or Kerosene);
- `oil`: any other unit burning oil;
- `gas_cc`: natural gas or renewable natural gas (`FuelType` rng), `UnitType` Combined Cycle;
- `gas_ct`: natural gas or renewable natural gas, `UnitType` Combustion Turbine, Jet Engine or Internal Combustion;
- `other_thermal`: any other thermal unit;
- `hydro`: large hydro (the rows of `hydro_config.csv` that are not `is_small`), and the neighbors' hydro;
- `wind_onshore` and `wind_offshore`: New York's wind (`wind_config.csv`) and the neighbors' (the `wind` rows of
  `config/neighbors/renewable_config.csv`), by technology. A unit's `technology` sets its type: `onshore_wind` or
  `offshore_wind`, as in `test_run`'s table and genx-tools' neighbor tables. A unit without a `technology` value gets
  its type from the start of its name, as genx-tools names New York's wind after GenX's technologies: `offshorewind_`
  for offshore wind, `landbasedwind_` or `onshore_wind_turbine_` for onshore wind. The run stops with an error, before
  the simulation, if a unit's `technology` is any other value, or if it has none and its name starts with none of
  these prefixes;
- `solar_upv`: `solar_upv_config.csv`, and the neighbors' solar;
- `wind` and `solar`: with `neighbor_renewables: "bus"`, the neighbors' merged wind and solar units, one of each at a
  bus, which may mix onshore and offshore wind or utility and distributed solar (`docs/neighbors.md`). New York's
  units keep the types above.

Distributed solar and small hydro are not generation types: ACORN subtracts them from the load, and `zonal.nc` gives
them as `dpv_mw` and `small_hydro_mw`.

Each array holds one value per hour. The arrays, with their dimensions and units, are:

- `generation_mw` (time, zone, type; MW): output of the zone's units of each type.
- `available_mw` and `curtailed_mw` (time, zone, type; MW): power available to the curtailable types (`hydro`,
  `wind_onshore`, `wind_offshore`, `solar_upv`, `wind` and `solar`) and the part not used, as in
  `curtailment_hourly.csv`; NaN for the other types.
- `storage_charge_mw` and `storage_discharge_mw` (time, zone, storage_type; MW): storage charging and discharging.
- `storage_energy_mwh` (time, zone, storage_type; MWh): energy stored at the end of the hour.
- `load_gross_mw` (time, zone; MW): the sum of the four load series (`base`, `res`, `com` and `ev`), each scaled by
  `load_scaling`; for a neighbor region, its load.
- `dpv_mw` and `small_hydro_mw` (time, zone; MW): distributed solar and small hydro, subtracted from the zone's load.
- `behind_meter_curtailed_mw` (time, zone; MW): distributed solar and small hydro lost in hours when together they
  exceed the zone's gross load and its bus loads are set to 0 (`behind_meter` in `curtailment_hourly.csv`).
- `load_mw` (time, zone; MW): the load on the zone's buses, before flexible demand moves any: `load_gross_mw` -
  `dpv_mw` - `small_hydro_mw` + `behind_meter_curtailed_mw`.
- `flex_deferred_mw` (time, zone; MW): load that flexible demand takes out of the hour, to serve later or because it
  was served earlier.
- `flex_added_mw` (time, zone; MW): load that flexible demand adds in the hour.
- `flex_backlog_mwh` (time, zone; MWh): flexible demand's backlog at the end of the hour; positive is load owed,
  negative is load served early.
- `load_after_flex_mw` (time, zone; MW): `load_mw` - `flex_deferred_mw` + `flex_added_mw`.
- `unserved_mw` (time, zone; MW): load shed by the zone's `Shed_` units, as in `unserved_by_zone.csv`.
- `reference_bus_unserved_mw` and `reference_bus_excess_mw` (time; MW): the system balance slack, unserved load and
  excess generation, at the PTDF reference bus (the file's attribute `reference_buses`, in the zone `reference_zones`;
  with several subnetworks, the sum over their reference buses).
- `flow_mw` (time, zone_pair; MW): net flow over the branches and links between two zones, positive from
  `zone_pair_from` to `zone_pair_to`, as in `zone_flows.csv`.
- `import_mw` and `export_mw` (time, zone; MW): flow into and out of the zone. The net flow between the zone and each
  zone or region it is joined to counts as an import or an export by its direction; the Sources' imports and exports
  at the zone's buses are added.
- `source_import_mw` and `source_export_mw` (time, zone; MW): imports from and exports to the Sources at the zone's
  buses, as in `ties.csv`.
- `co2_t` (time, zone; t): fossil CO2 emitted by the units whose fuel is counted (below); for New York's zones, as in
  `co2_hourly_by_zone.csv`, which leaves out the neighbor regions. The neighbor regions' CO2 is available only with
  `neighbors: "nodes"`. With `neighbors: "sources"`, ACORN counts no CO2 for the Sources' imports. Biomass CO2 is not
  counted: New York's tables hold no biomass units, and `CO2_KG_PER_MMBTU` has no factor for the neighbors' biomass
  units.
- `co2_biogenic_t` (time, zone; t): the CO2 from renewable natural gas, which is biogenic and not in `co2_t`; 0 in zones
  without such units. Renewable natural gas is the fuel of the neighbors' units with `FuelType` rng; with
  `hydrogen_fuel: "rng"`, of the hydrogen units, New York's and the neighbors'; and with `ny_gas_fuel: "rng"`, of New
  York's gas units. Its factor is 52.07 kg/MMBtu, the row "Biogas (captured methane)" of 40 CFR 98 subpart C, table C-1:
  upgraded RNG is near-pure methane, which we assume this row fits better than pipeline natural gas's 53.06.
- `fuel_mmbtu` (time, zone, fuel; MMBtu at the higher heating value, if `heat_rate_basis` gives the basis of the input
  heat rates): fuel burned, the heat rate times output plus the no-load fuel in hours with output above 0.000001 MW.
  Under `thermal_formulation: "full_load_dispatch"`, this variable, `co2_t`, `co2_biogenic_t`, `co2_by_unit.csv`,
  `co2_hourly_by_zone.csv` and `unit_summary.csv` count fuel as the objective does: the heat rate at full output times
  output, with no no-load fuel (`src/model/full_load_dispatch.jl`).
- `production_cost_usd` (time, zone, type; $): PowerSimulations' production cost of the zone's units of each type
  (`ProductionCostExpression`): the fuel cost of fuel-burning units and the variable cost of the others.
- `storage_cost_usd` (time, zone, storage_type; $): storage's discharge times `storage_discharge_cost`. This is
  storage's term in the objective, which StorageSystemsSimulations 0.15.1 does not record as a production cost.
- `source_cost_usd` (time, zone; $): the import cost of the Sources at the zone's buses less their export revenue.
- `unserved_cost_usd` (time, zone; $): the cost of the load shed by the zone's `Shed_` units, at `load_shed_penalty`.
- `reserve_provision_mw` (time, zone, reserve; MW): reserve provided by the zone's units.
- `reserve_requirement_mw` and `reserve_shortfall_mw` (time, reserve; MW): each reserve's requirement and the part
  not met (PowerSimulations' requirement slack).
- `interface_slack_up_mw` and `interface_slack_down_mw` (time, interface; MW): PowerSimulations' interface slacks, as
  in `interfaces.csv`. `interface_slack_down_mw` is flow above the interface's upper limit and `interface_slack_up_mw`
  flow below its lower limit (PowerSimulations 0.33.5 adds the up slack to the interface's flow and subtracts the down
  slack before applying the limits).
- `interface_kind` (interface): `branch` for a `BR_<branch>` interface (`interfaces.csv`'s `kind`), and `interface`
  for the others.
- `lmp_usd_per_mwh` (time, zone; $/MWh), with `price_duals` only: the mean of the LMPs of the zone's buses, weighted
  by their load before flexible demand moves any (unweighted in an hour when the zone has no load).
- `system_lambda_usd_per_mwh` (time; $/MWh), with `price_duals` only: the dual of the system balance.

The file's attributes give `schema_version`, `run_name`, `year`, `reference_buses` and `reference_zones`.

In each hour, each zone's energy balance is:

```
sum over types of generation_mw + sum over storage types of storage_discharge_mw + import_mw + unserved_mw
    + flex_deferred_mw
= load_mw + sum over storage types of storage_charge_mw + export_mw + flex_added_mw
```

with `reference_bus_unserved_mw` added on the left and `reference_bus_excess_mw` on the right for the zone of the
reference bus. The run prints the largest hourly residual of any zone, from its 64-bit sums, and warns if it is above
0.1 MW. Summed from the file's 32-bit values, the balance holds to about seven significant digits of its largest
term.

The LMP of bus b in hour t is the change in cost from serving one more MW at the bus. `bus_lmps` in
`src/zonal_results.jl` and `scripts/nodal_prices.py` compute it the same way:

```
LMP_b = (lambda + sum_l PTDF_lb (mu_ub_l + mu_lb_l)
         + sum_i (sum_(l in i) d_il PTDF_lb) (nu_ub_i + nu_lb_i)
         - sum_g (sum_(l in g) d_gl PTDF_lb) eta_g) / base_power
```

lambda is the dual of the system balance (`CopperPlateBalanceConstraint`), mu the duals of the branch limits
(`FlowRateConstraint`, upper and lower; with `monitored_branches: "limited"`, the monitored branches' only, since an
unmonitored branch gets no 99999 MW limit, whose dual would be 0), nu the duals of the interface limits
(`InterfaceFlowLimit`), d_il the direction of branch l in interface i, and, with `tie_hurdle`, eta_g the dual of the
cost's constraint for neighbor g (`TieNetFlowConstraint`) and d_gl the direction of g's border branch l into New York.
PowerSimulations 0.33.5 minimizes cost, writes the balance as the sum of the injections equal to 0, and limits the flow
of each branch it builds (its PTDF times the injections) and each interface's directed sum of flows, all in per unit of
the system base. JuMP's dual of a constraint in a minimization is the derivative of the objective with respect to the
constraint's right-hand side (JuMP 1.30.0, the docstring of `shadow_price`: for `MIN_SENSE`, the shadow price is `dual`
for `<=` and `-dual` for `>=`), and PowerSimulations stores `JuMP.dual` unchanged. A MW of load at bus b lowers its
injection, so it raises the cost by the expression in parentheses, in $ per unit of the system base for the hour;
dividing by `base_power` gives $/MWh. The duals come from the linear problem with the binary variables that
`storage_reservation`, `source_reservation` and `thermal_formulation: "basic_uc"` add fixed at their solution values.
An interface's links have no PTDF and add nothing to a bus's price. The hurdle's constraint sets each neighbor's net
flow into New York equal to m - x, so the flows enter it with the opposite sign of an interface limit's; while that net
flow is not 0, |eta_g| / `base_power` is the hurdle, and the prices on either side of the border differ by it.

Penalties enter the prices. While an interface's slack is in use, its dual divided by `base_power` is the slack's
penalty (`interface_penalty`, or `load_shed_penalty` / `base_power` $/MWh when `interface_penalty` is unset), so the
interface's term in the price of bus b is that penalty times the bus's sum_(l in i) d_il PTDF_lb, with the sign of
the limit that binds. While a `Shed_` unit sheds part of its bus's load, the price at that bus is
`load_shed_penalty`, and while the reference bus's slack is in use, lambda is PowerSimulations' cost of that slack.
Negative prices occur when more load would lower the cost, for instance when a binding limit forces output that has
nowhere else to go.

In Python:

```python
import xarray as xr
ds = xr.open_dataset("zonal.nc")
ds["generation_mw"].sel(zone="J").to_pandas()                # time x type
ds["generation_mw"].sum("time").to_pandas() / 1e3            # GWh, zone x type
ds["lmp_usd_per_mwh"].to_pandas()                            # time x zone
```

## unit_summary.csv

`unit_summary.csv` has one row per unit that the model dispatches (not the `Shed_` units, the Sources or the flexible
demand devices), with its totals over the simulated hours:

- `unit`, `type` (a generation or storage type), `zone` (its bus's), `bus`;
- `capacity_mw`: Pmax, or a storage unit's power;
- `generation_mwh`: output; for storage, its discharge;
- `charge_mwh`: a storage unit's charging; 0 for the others;
- `hours_running`: hours with output (for storage, discharge) above 0.001 MW;
- `fuel_mmbtu`, `co2_t` and `co2_biogenic_t` (fossil and biogenic CO2): 0 for a unit whose fuel is not counted;
- `available_mwh` and `curtailed_mwh`: empty except for the curtailable types;
- `cost_usd`: PowerSimulations' production cost; for storage, its discharge times `storage_discharge_cost`.

Fuel is counted for New York's thermal and hydrogen units, as in `co2_by_unit.csv`, and for the neighbors' thermal
units with a fuel that `CO2_KG_PER_MMBTU` (`src/post_process.jl`) lists and either a `fuel_price_column` or, with a
constant marginal cost (`COST_1`), a positive `HeatRateLM_1`; the run warns about priced units with other fuels.
genx-tools gives the neighbors' gas and coal units a fuel price column. It gives its hydrogen units (`FuelType`
Hydrogen, counted as `hydrogen`) and the turbines it adds to burn renewable natural gas (`FuelType` rng) a constant
cost and a heat rate, so their fuel is counted. `hydrogen_fuel` sets the hydrogen units' fuel, New York's and the
neighbors' alike, and `ny_gas_fuel` that of New York's gas units. The neighbors' other units with a constant cost,
nuclear and biomass, also have a heat rate, but `CO2_KG_PER_MMBTU` lists neither Uranium nor Biomass, so neither
`zonal.nc` nor `unit_summary.csv` counts fuel or CO2 for them.

## results.nc

With `results_detail: "full"`, PowerSimulations' own tables (its variables, auxiliary variables, parameters, duals and
expressions) are in one NetCDF file, `results.nc`. Each table is one (time × component) array named `<key>_UC`, where
`<key>` is PowerSimulations' name for the table, such as `ActivePowerVariable__ThermalStandard`. Characters in the name
other than letters, digits and underscores become `_`. The array's components (units, branches or buses) are its
coordinate `<name>_component`, and the array's attributes `key` and `kind` give PowerSimulations' key and the kind of
table (`variable`, `aux_variable`, `parameter`, `dual` or `expression`). A component without a value in an hour is NaN.
A table with no rows, or with columns other than `DateTime`, `name` and `value`, is written as `<key>_UC.csv` instead.
With `monitored_branches: "limited"` (the default), `PTDFBranchFlow__Line_UC` and `PTDFBranchFlow__Transformer2W_UC`
hold the flows of the monitored branches only, and with `price_duals` the `FlowRateConstraint` arrays hold their duals
only; `branch_flows.csv` has every branch's flow. The file's attributes give `schema_version`, `run_name` and `year`.
In Python, xarray reads each array as a (time × component) table:

```python
import xarray as xr
ds = xr.open_dataset("results.nc")
ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()        # time x component
```

With flexible demand on, `results.nc` also holds five arrays whose components are the flexible demand devices,
`flex_<component>_<bus>` (`src/flexible_demand.jl` gives the formulation):

| Array | Unit | Value in each hour |
|---|---|---|
| `FlexLoadDeferred__ShiftablePowerLoad_UC` | MW | load taken out of the hour (served later, or already served earlier), d_t |
| `FlexLoadAdded__ShiftablePowerLoad_UC` | MW | load added in the hour, r_t |
| `FlexLoadBacklog__ShiftablePowerLoad_UC` | MWh | backlog at the end of the hour, s_t: positive is load owed, negative is load served early |
| `ActivePowerTimeSeriesParameter__ShiftablePowerLoad_UC` | MW | the device's flexible profile, f_t, the most it can take out of the hour |
| `FlexBusLoadParameter__ShiftablePowerLoad_UC` | MW | the bus's load before shifting (net of distributed PV and small hydro, at least 0), L_t |

A bus's load after shifting is L_t minus the sum of its devices' d_t plus the sum of their r_t.

`scripts/psi_tables.py` reads a table in the long form PowerSimulations exports (`DateTime`, `name`, `value`), from
`results.nc`, from a `<key>_UC.csv` beside it, or from the CSV files of version 1. In Julia,
`ds = NCDataset("results.nc")` opens the file and `ds["ActivePowerVariable__ThermalStandard_UC"][:, :]` reads one
array as (component × time), since NCDatasets reverses the file's dimension order.

A batch job also writes `job.json`, `log.txt.gz`, and `DONE` or `FAILED` to its folder (`batch/README.md`), gzips the
CSV files larger than 5 MB, and with `PACK_FLOAT32=1` stores `results.nc`'s tables as float32.

## co2_summary.csv, co2_hourly.csv and co2_accounting.csv

The run does not write these three files, so they do not change the results schema.
`julia --project=. scripts/co2_attribution.jl <year folder> ...` reads a year's `zonal.nc` and writes them beside it.
They split the emissions embodied in New York's consumption between those of New York's own units and those of its
imports, follow what New York's exports carry away, and give New York's emissions under several accounting
conventions. With `--upstream <csv>` the script takes upstream emission factors by fuel (below).

### The attribution

The attribution treats New York as one pool in each hour: every MWh that leaves the pool carries the pool's
intensity, x(t), whatever unit, import or storage discharge supplied it. This is the proportional sharing of flow
tracing (Bialek 1996) applied to New York as a whole rather than to each bus. The pool trades with partners: the zones
and regions joined to it, and the Sources (below). Imports from a partner carry the partner's own production
intensity in the hour; power that the partner itself imported is not followed further.

The pool is New York's zones and the transit areas: the zones outside New York with no generation and no load in any
hour, such as the external areas of a run with `external_buses`, which only pass power on. In each hour,

```
supply = generation + storage discharge + imports
demand = served load + storage charging + exports + excess
```

where generation is `generation_mw` summed over types and served load is `load_after_flex_mw` - `unserved_mw`. When
the reference zone is in New York, the reference bus's unserved slack comes off the served load and its excess slack
leaves the pool as excess.

Every other zone or region joined to the pool by a branch or link is a partner. A partner's net flow into the pool is
`flow_mw` summed over the zone pairs that join it to the pool; the positive part is an import and the negative part an
export. A partner's intensity in an hour is its units' emissions over their generation, without its storage.

The Sources are one more partner, from `source_import_mw` and `source_export_mw` summed over the pool, at an
intensity of 0. With `neighbors: "nodes"` (read from `timing.json`) this partner is Hydro-Québec, `HQ`. With
`"sources"` it is `Sources`; the model has no units behind them, so their emissions are not modeled, and
`co2_summary.csv` gives their MWh with `sources_emissions` "not modeled".

The pool's intensity is

```
x(t) = (emissions of New York's units + emissions of storage discharge
        + sum over partners of imports × partner intensity) / supply
```

and served load, exports, excess and storage charging each carry x(t). In an hour with no supply, the hour's emissions
are counted as unattributed.

New York's storage is one stock per storage type, holding energy and the emissions embodied in it. Charging adds its
MWh times x(t). Discharge takes from the stock the same share of its emissions as of its energy:

```
share taken = (discharge / η) / energy stored at the start of the hour
```

with η 0.92 for batteries and 0.866 for pumped hydro, the efficiencies the model builds. The emissions of the energy
lost in charging stay in the stock, and those of the energy lost in discharging enter the pool with the discharge, so
emissions leave the stock only by discharge. The energy stored at the start of the first hour is assigned that hour's
intensity of New York's units and imports:

```
(emissions of New York's units + sum over partners of imports × partner intensity) / (generation + imports)
```

The script stops with an error if a stock's energy differs from its charging and discharging at these efficiencies by
more than 1 MWh in an hour, which most likely means the efficiencies are not the model's.

The emissions are tagged by origin: New York's units (`NY`), each partner (by its name), and the storage stock at the
start (`initial_storage`).

The attribution is an average, not a marginal, measure: it says whose emissions New York's consumption embodies, not
how a change in New York changes the neighbors' emissions. Comparing `production_<component>_<region>_t` between two
runs with `neighbors: "nodes"` that differ only in New York gives that change. `ACORN.regional_co2`
(`src/regional_co2.jl`) takes plain hourly arrays for one region and its partners, so it can be applied to other
simulations' results that give these series; `ACORN.regional_co2_results` (`src/regional_co2_results.jl`) builds the
arrays from `zonal.nc`.

Bialek, J. (1996). Tracing the flow of electricity. *IEE Proceedings: Generation, Transmission and Distribution*
143(4), 313-320.

### Components and conventions

The attribution carries six physical components, each in tonnes of its gas:

| Component | Emissions |
|---|---|
| `fossil_co2` | stack CO2, `co2_t` |
| `biogenic_co2` | biogenic stack CO2, `co2_biogenic_t` (0 in results without it) |
| `ch4`, `n2o` | stack CH4 and N2O: `fuel_mmbtu` times the factors of 40 CFR 98 subpart C, table C-2 |
| `upstream_co2`, `upstream_ch4` | CO2 and CH4 emitted before the stack: `fuel_mmbtu` times the `--upstream` factors (0 without them) |

Coal's stack CH4 is 1.0e-3 kg/MMBtu, the value that table C-2's note allows for coal burned in the IPCC "Energy
Industry" category, to which power plants belong. Renewable natural gas (`rng`) takes the table's row for gaseous
biomass fuels, 3.2e-3 kg CH4 and 6.3e-4 kg N2O per MMBtu: upgraded RNG is near-pure methane, which we assume EPA's
biomass-gas rows fit better than those of pipeline natural gas. Hydrogen's CH4 and N2O are 0 for want of a factor; we
assume none.

An `--upstream` file has the columns `fuel`, `co2_kg_per_mmbtu` and `ch4_kg_per_mmbtu`, one row per fuel, with the
factors per MMBtu at the higher heating value, as `fuel_mmbtu` is. Each fuel must be one that ACORN names (`Natural
Gas`, `Fuel Oil 2`, `Fuel Oil 6`, `Kerosene`, `Coal`, `hydrogen`, `rng`), and each factor a number of at least 0; a fuel
that the run does not burn gets a warning.

The neighbors' fuel goes through the same factors, so each partner's imports carry its own CH4, N2O and upstream
emissions. The components stay separate because every accounting convention is a weighted sum of them, so one pass of
the attribution gives every convention's emissions, by origin.

A convention gives a `scope`, `production` (New York's units only: source-based, as RGGI counts emissions) or
`consumption` (New York's served load, imports included); a `gwp_horizon` of 20 or 100 years; and whether biogenic CO2
(`biogenic_co2`), upstream emissions (`upstream`) and CH4 and N2O (`ch4_n2o`) count, as `true` or `false`. Its CO2e
weights fossil CO2 by 1, biogenic and upstream CO2 by 1 or 0, and CH4 and N2O by their global warming potentials or 0.
Upstream CH4 counts only when both `upstream` and `ch4_n2o` are true. The potentials are IPCC AR5's (table 8.7): CH4
84 and N2O 264 over 20 years, and CH4 28 and N2O 265 over 100 years. 6 NYCRR Part 496 uses the 20-year values.

The default conventions are:

| Convention | Scope | GWP horizon | Biogenic CO2 | Upstream | CH4 and N2O |
|---|---|---|---|---|---|
| `study` | consumption | 100 | yes | no | yes |
| `clcpa_2026` | consumption | 100 | no | no | yes |
| `clcpa_2019` | consumption | 20 | yes | yes | yes |
| `clcpa_2019_net` | consumption | 20 | no | yes | yes |
| `co2_stack` | consumption | 100 | no | no | no |
| `source_based` | production | 100 | no | no | no |

Under the CLCPA of 2019, 6 NYCRR Part 496 and DEC's inventory count biogenic CO2 in the gross total, to which the
2030 and 2050 limits apply, and leave it out of the net total: `clcpa_2019` is the gross total and `clcpa_2019_net`
the net one, both with the 20-year GWP and with upstream emissions, which count only when `--upstream` gives factors.
The 2026 amendments (signed 26 May 2026) moved New York to a 100-year GWP, left out the out-of-state upstream emissions
of imported fossil fuels, and have biogenic CO2 reported separately (ECL 75-0105(2)(f)), so `clcpa_2026` leaves
biogenic CO2 out. The model cannot split upstream emissions between New York and other states, so `clcpa_2026` counts
none. Whether DEC counts the fuel cycle of imported electricity under ECL 75-0101(13) as amended is not settled here.
`study` counts biogenic CO2 at the 100-year GWP.

A new convention is one more line in `DEFAULT_CONVENTIONS` (`src/regional_co2_results.jl`), or a vector of
`ACORN.Convention`s passed to `ACORN.co2_accounting` as `conventions`.

### The files

`co2_accounting.csv` has one row per convention, in the order of the conventions; the script prints the first,
`study`:

| Columns | Meaning |
|---|---|
| `convention`, `scope`, `gwp_horizon`, `biogenic_co2`, `upstream`, `ch4_n2o` | the convention |
| `upstream_factors` | the upstream factors used, `<fuel>=<kg CO2>,<kg CH4>` per MMBtu, or "none", so that a convention with `upstream` true and no factors shows it |
| `co2e_t` | its total over the hours, in t CO2e: New York's production with scope `production`, its consumption with `consumption` |
| `external_co2e_t`, `external_share` | the partners' part of `co2e_t`, in tonnes and as a fraction of it (0 with scope `production`) |
| `ny_production_co2e_t`, `ny_consumption_co2e_t`, `ny_consumption_co2e_from_<origin>_t` | New York's production, and its consumption in all and by origin, with the convention's weights whatever its scope |

`co2_summary.csv` has one row, with totals over the hours in `zonal.nc`. Each `<c>` below is one of the six
components, in tonnes of its gas:

| Columns | Meaning |
|---|---|
| `hours` | the hours in `zonal.nc` |
| `ny_generation_mwh`, `ny_served_load_mwh` | New York's generation (without storage) and served load |
| `import_<partner>_mwh`, `export_<partner>_mwh` | each partner's imports and exports |
| `sources_emissions` | "not modeled" with `neighbors: "sources"`; "0 (HQ)" with `"nodes"` |
| `upstream` | the upstream factors, `<fuel>=<kg CO2>,<kg CH4>` per MMBtu, or "none" |
| `ny_production_<c>_t`, `production_<c>_<region>_t` | emissions of New York's units and of each other zone's or region's units |
| `imported_<c>_<partner>_t` | the emissions each partner's imports carry |
| `ny_consumption_<c>_t`, `ny_consumption_<c>_from_<origin>_t` | emissions embodied in New York's served load, in all and by origin |
| `ny_consumption_<c>_external_t`, `ny_consumption_<c>_external_share` | the partners' part of them, in tonnes and as a fraction of the total |
| `ny_<c>_exported_t` | New York's own emissions in its exports to all partners |
| `exported_<c>_to_<partner>_t` | emissions of every origin in the exports to each partner |
| `storage_<c>_start_t`, `storage_<c>_end_t`, `storage_<c>_change_from_<origin>_t` | the storage stock's emissions at the start and end, and their change by origin |
| `excess_<c>_t`, `unattributed_<c>_t` | emissions in the reference bus's excess slack (when the reference zone is in New York), and in hours with no supply |
| `conservation_residual_<c>_t` | New York's emissions plus the imported emissions, less consumption, exports, excess, unattributed emissions and the change in the stock; close to 0 |
| `max_balance_residual_mw`, `max_storage_energy_residual_mwh` | the largest hourly imbalance of New York's pool, and of a stock's energy against its charging and discharging |

`co2_hourly.csv` has one row per hour. Its `<c>` columns cover `fossil_co2`, `ch4` and `n2o`, with `biogenic_co2`
when `zonal.nc` has `co2_biogenic_t` and the upstream gases when `--upstream` gives them factors:

| Columns | Meaning |
|---|---|
| `DateTime` | the hour |
| `ny_served_load_mw` | New York's served load |
| `ny_import_<partner>_mw`, `ny_export_<partner>_mw` | New York's imports from and exports to each partner |
| `ny_intensity_<c>_t_per_mwh` | the pool's intensity, x(t) |
| `ny_consumption_<c>_t`, `ny_consumption_<c>_from_<origin>_t` | emissions embodied in the hour's served load, in all and by origin |
| `intensity_<c>_<partner>_t_per_mwh` | each partner's intensity |
| `ny_storage_<c>_<type>_t` | each stock's emissions at the end of the hour |

## hydrogen_balance.csv

The run does not write this file, so it does not change the results schema either.
`julia --project=. scripts/hydrogen_balance.jl <year folder> ...` reads a year's `zonal.nc` and writes
`hydrogen_balance.csv` beside it, using `ACORN.hydrogen_balance` (`src/queries/hydrogen_balance.jl`). It compares the
hydrogen that electrolysis of New York's curtailed wind and solar energy could make with the hydrogen New York's units
burned: the shortfall is the hydrogen New York would buy, and the surplus is what it could spare for other uses, such
as heating or transport. The query does not rerun the model. It assumes that electrolyzers taking only energy the run
curtailed would leave the run's dispatch and prices as they are, and that they could take curtailed energy anywhere in
their zone.

Each New York zone is a pool, and so is New York as a whole ("NY"), as if hydrogen made in one zone could be used in
any other without cost or loss. In each hour and zone, electrolysis takes the zone's curtailed energy of the chosen
types, up to the zone's electrolyzer capacity when `--electrolyzers` gives a table of them. The script takes these
options:

| Option | Default | Meaning |
|---|---|---|
| `--kwh-per-kg` | 55 | electricity per kg of hydrogen, in kWh: the 2022 status of a PEM (proton exchange membrane) electrolysis system's energy use in the U.S. Department of Energy's technical targets for PEM electrolysis; the 2026 target is 51 kWh/kg and the ultimate target 46 |
| `--lhv` | off | count hydrogen at its lower heating value, 51,585 Btu/lb, instead of its higher heating value, 61,013 Btu/lb (both from the Department of Energy's Alternative Fuels Data Center) |
| `--types` | `wind_onshore,wind_offshore,solar_upv` | the types whose curtailment counts: any of New York's curtailable types (`curtailed_mw` in `zonal.nc`, above) |
| `--electrolyzers` | none | a CSV with columns `zone` and `mw`, each New York zone's electrolyzer capacity; a zone it leaves out has none, and without the file every curtailed MWh counts |

`fuel_mmbtu` in `zonal.nc` comes from the units' heat rates (above). It is at the higher heating value if
`heat_rate_basis` gives the basis of those heat rates (`docs/options.md`): `"hhv"` takes them as higher heating value
rates, and `"lhv"` converts them from the lower heating value. The default counts hydrogen at its higher heating value
to match. With `--lhv`, the same kilograms count as 15% fewer MMBtu, which suits a run made with `"hhv"` whose heat
rates are in fact lower heating value rates. With the defaults, each MWh that electrolysis uses makes 18.2 kg of
hydrogen, or 2.45 MMBtu at the higher heating value. To convert the MMBtu columns to kg, divide them by 0.1345 MMBtu/kg
at the higher heating value or 0.1137 MMBtu/kg at the lower.

The file has one row per pool (the zones in `zonal.nc`'s order, then "NY") and period (each month, by the timestamps
in `zonal.nc`, then the year). Months the run did not simulate have rows of 0.

| Columns | Meaning |
|---|---|
| `pool`, `period` | the zone or "NY"; the month ("Jan" to "Dec") or "year" |
| `curtailed_mwh` | the curtailed energy of the chosen types |
| `electrolysis_mwh`, `electrolysis_peak_mw` | the part of it electrolysis uses, which is the electrolyzers' electricity demand, and its largest hourly value. Without `--electrolyzers`, a zone's peak is the capacity that would use every curtailed MWh of the period; New York's is the largest hourly sum over its zones, which is less than the zones' peaks added together when they fall in different hours |
| `production_mmbtu` | the hydrogen made |
| `use_mmbtu` | the hydrogen the pool's units burned: `fuel_mmbtu` of the fuel "hydrogen", and 0 with `hydrogen_fuel: "rng"` |
| `shortfall_no_storage_mmbtu`, `surplus_no_storage_mmbtu` | use beyond production and production beyond use, summed hour by hour, as if no hydrogen could be stored |
| `shortfall_with_storage_mmbtu`, `surplus_with_storage_mmbtu` | the same over the period's totals, as if hydrogen made in any hour of the period could be stored without loss for any other hour of it |

With any storage that holds hydrogen only within the period, the shortfall and surplus would fall between the two
pairs. The script prints New York's row for the year.

## Changes

Version 5 adds the option `hydrogen_fuel`. `zonal.nc` gains `co2_biogenic_t`, and `co2_by_unit.csv` and
`unit_summary.csv` gain a `co2_biogenic_t` column; `co2_t` and `co2_hourly_by_zone.csv` hold fossil CO2 only. With
`hydrogen_fuel: "rng"`, New York's hydrogen units' fuel is `rng` and their CO2 is biogenic. With the default,
`"hydrogen"`, the new variable and columns are 0 and the other outputs are as in version 4. `scripts/compare_runs.py`
counts the units with fuel `rng` as hydrogen units, labels its CO2 row fossil CO2, and adds a biogenic CO2 row for
results that have it.

Version 4 moves the ratings in the network data from the branches to interfaces of their own when
`transmission_ratings` is `"static"`, `branch_flow_limits` is `"auto"` and `price_duals` is false. `BR_<branch>`
limits a rated branch's flow to plus or minus its rating, without slack, as the branch's own limits did. Parallel
circuits rated in the network data (none in `test_run`) get one interface, named after the first circuit, that
limits their summed flow to the lowest of their ratings, as PowerSimulations 0.33.5 limits their merged flow. The
branches are built unrated, so none has flow limits (`StaticBranchUnbounded`). The `BR_` interfaces appear in
`interfaces.csv` and in `zonal.nc`'s `interface` dimension like the others, and `interfaces.csv`'s new `kind` column
and `zonal.nc`'s `interface_kind` mark them: a count or sum over all of `interfaces.csv`'s rows now includes them
unless it selects the rows whose `kind` is `interface`. `branches.csv` keeps the ratings and their hours at the
limit. `timing.json`'s options gain `branch_rating_interfaces`. A run with `transmission_ratings: "dynamic"`,
`price_duals` or `branch_flow_limits: "always"` builds the branches' limits as before. Version 4 also adds
`monitored_branches`: with `"limited"`, the default, `results.nc`'s branch flows cover the monitored branches only,
`branch_flows.csv` still has every branch, and `timing.json`'s options gain `monitored_branches` and
`monitored_branch_count`. The other files are unchanged.

Version 3 adds `zonal.nc` and `unit_summary.csv` to every run and writes `results.nc` only with `results_detail:
"full"`; version 2 wrote `results.nc` in every run. `timing.json`'s options gain `results_detail`. `interfaces.csv`'s
`slack_up_mw` and `slack_down_mw`, which earlier versions wrote as 0 in every hour, now hold the slacks, and its
`flow_mw` is the directed sum of the interface's branch flows: earlier versions wrote PowerSimulations'
`InterfaceTotalFlow`, which adds the up slack and subtracts the down slack (the values version 3 writes in `slack_up_mw`
and `slack_down_mw`), so it stayed within the limits even when the branch flows passed them. `zone_flows.csv` now counts
merged parallel circuits between zones, which changes its values only for a network where such a circuit joins two zones
(none in `test_run`). The other files are unchanged. `scripts/compare_runs.py` reads New York's hydrogen generation from
`co2_by_unit.csv` and its peak from `zonal.nc`, and `scripts/plot_zone_flows.py` reads New York's load from `zonal.nc`;
both still read the results of earlier versions. `scripts/nodal_prices.py` reads the duals from `results.nc`, so it
needs a run with `results_detail: "full"`.

Version 2 writes PowerSimulations' tables to `results.nc`. Version 1 wrote them as CSV files, `<key>_UC.csv`, in long
form (`DateTime`, `name`, `value`), and a batch job packed them into `results.nc`.

Version 1 replaced `runs/<run>/output/<year>/<run>_<year>/results/`, to which PowerSimulations added `-2`, `-3`, ...
when a year was run again.
