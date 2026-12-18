# Neighboring systems as load and generators

Status: implemented on 2026-12-13 as the option `"neighbors": "nodes"`, off by default (`"sources"`). The implementation
was tested on synthetic neighbor fleets and on 2 days of the least-cost portfolio; it has not been validated against
historical flows or prices (decision 6). ACORN represents ISO-NE, PJM and IESO either as Sources on New York's buses
(the default) or by their own load and generators on their external buses. Decisions are dated; the open questions are
listed at the end.

## Neighbors as Sources (the default)

By default (`neighbors: "sources"`), the model does not represent the generation and load of the neighboring systems.
Each neighbor works like a generator with no ramp or Pmin constraints. Exports are a last resort to absorb excess supply
(overgeneration), not a way to earn revenue. The simulation needs the flexibility of exports: under the default
`thermal_formulation`, every ThermalStandard unit (the fossil-fuel, nuclear and hydrogen units) runs at or above its
Pmin, and when load is below their combined output at Pmin, the problem is infeasible without exports.

Each neighbor is one or more `PSY.Source` units (`config/grid/external_interconnects.csv`), each on a New York bus,
which import up to `if_max_mw` at the price `interconnect_prices[interface]` and export up to `-if_min_mw` at
`export_price` (`src/FULL_SIMULATION.jl`, the loop after "External interconnects"):

| Source | NY bus (zone) | Limits (MW) | Border branches listed |
|---|---|---|---|
| NEISO | 37 (F) | -1400 to 1400 | 29-37, 35-73 |
| IESO | 54 (A) | -1600 to 1950 | 48-100, 54-102, 54-103 |
| PJM | 66, 67 (C); 75 (G) | -315 to 315, -660 to 660, -2000 to 2000 | 66-134, 67-138, 75-124 |
| HQ_D, HQ_J | 48 (D), 81 (J) | -1250 to 1250 each | none |
| NEISO_HVDC, PJM_HVDC_Neptune, PJM_HTP_VFT | 80 (K), 79 (K), 81 (J) | -530 to 530, -660 to 660, -1320 to 1320 | none |

The external buses (ISO-NE 21, 29, 35; IESO 100, 102, 103; PJM_East 124, 125; PJM_Rest 132, 134, 138) and the branches
to them are not built by default. With `external_buses: true` they are, as in britols/sienna_ny. They then have no load
or generators, and the lines between them are unrated (`IF_14` limits the six between PJM_East and PJM_Rest together),
so they carry only flow that leaves New York at one border branch and returns at another. NYgrid rates the branches to
the external buses, and the three lowest ratings (29-37 at 200 MW, 66-134 at 315 MW and 48-100 at 450 MW) let that loop
flow limit transfers inside New York: of 1 MW moved from Niagara (bus 55) to New York City (bus 82), 0.16 MW crosses
66-134 into PJM and 0.04 MW crosses 29-37 into ISO-NE. In the GenX solution `max23` with 2014 weather, 29-37 was at its
rating in 96% of the year's hours and 66-134 in 77%. On 22 April, Niagara produced 10.5 GWh with the external buses,
14.6 GWh without them and 29.2 GWh with the three ratings removed; the last lets about 1 GW of loop flow (the mean on 22
April) through PJM and ISO-NE, outside New York's interfaces. The border branches of each `interface` form a corridor
interface (`IF_NEISO_corridor`, `IF_IESO_corridor`, `IF_PJM_corridor`), limited to the sum of the limits of that
interface's Sources that list border branches; it is built only with the external buses, where its flow, the net flow
into a region with no injections, is always zero. The links in `hvdc_config.csv` (NPX1385CSC 21-80, Neptune 124-79, HTP
and VFT 125-81; VFT is an AC variable frequency transformer) are not built; the three HVDC Sources stand in for them.
With `tie_limits: "hourly"`, each Source's limits follow `tie_limits_<year>.csv`, which ny-energy-transition (the
paper's meta-repository) writes from a GenX solution.

## The option `"neighbors": "nodes"`

With `"nodes"`, `src/FULL_SIMULATION.jl` and `src/neighbors.jl` build:
- Sources: only the rows of `external_interconnects.csv` whose `interface` is `HQ`. With `tie_limits: "hourly"`, the HQ
  Sources follow `tie_limits_<year>.csv` as in a `"sources"` run. With `source_schedules: "fixed"`, an HQ Source with a
  column in `tie_schedule_<year>.csv` follows that schedule instead, at no cost (`source_schedules` in
  `docs/options.md`).
- Corridors: as with `"sources"`, from every row of `external_interconnects.csv` that lists border branches, so
  `IF_NEISO_corridor` (-1400 to 1400 MW over 29-37 and 35-73), `IF_IESO_corridor` (-1600 to 1950 MW over 48-100,
  54-102 and 54-103) and `IF_PJM_corridor` (-2975 to 2975 MW over 66-134, 67-138 and 75-124). The links are not in
  them. A corridor counts each branch's flow into New York, whichever end of the branch is in New York, so its upper
  limit is on imports and its lower limit on exports, as for the Sources. `IF_NEISO_corridor` limits imports and
  exports to 1400 MW each. `IF_IESO_corridor` limits imports from IESO to 1950 MW, which is above the sum of its
  branches' ratings (1750 MW), and exports to IESO to 1600 MW. The PJM corridor's limits equal the sum of its
  branches' ratings (315 + 660 + 2000 MW), so it never binds.
- The interface between PJM_East and PJM_Rest: `IF_14` (`PJM_East-PJM_Rest` in `interfaceflow_limits.csv`) holds the
  flow from PJM_East to PJM_Rest on the six branches between their buses (124-132, 124-134, 124-138, 125-132, 125-134
  and 125-138) within ±10,778 MW in `test_run`: GenX's existing 9,980 MW from PJM_East to PJM_Rest plus the 798 MW
  its least-cost solution builds. genx-tools sets it from each GenX solution. It is built whenever the external buses
  are, and its limits stay static with `transmission_ratings: "dynamic"`. The lines inside each of the two regions
  stay unrated.
- Links: each row of `hvdc_config.csv` with a nonzero `status` becomes a lossless `TwoTerminalGenericHVDCLine` (device
  model `HVDCTwoTerminalLossless`) from `from_bus` (external) to `to_bus` (New York), with its flow between `Pmin` and
  `Pmax`. In `test_run`, these limits are NYISO's transfer capabilities (sources in `docs/inputs.md`): NPX1385CSC 21-80
  (the Cross-Sound Cable and the 1385 Northport-Norwalk cable) at ±530 MW, Neptune 124-79 and HTP 125-81 at 0 to 660
  MW (imports only) and VFT 125-81 at ±315 MW.
- Tie limits to ISO-NE, PJM and IESO: the ratings of the border branches (`rating_A` in `branch_config.csv`: 29-37
  200 MW, 35-73 1400 MW, 48-100 450 MW, 54-102 and 54-103 650 MW each, 66-134 315 MW, 67-138 660 MW, 75-124 2000
  MW), the links' limits and the corridors. With `tie_limits: "hourly"` and `neighbor_tie_caps: "hourly"` (its
  default), the caps that `tie_limits_<year>.csv` gives the Sources of ISO-NE, PJM and IESO also bind, as
  `TransmissionInterface`s named `Ties_*` with hourly limits (`add_tie_caps!` in `src/neighbors.jl`). Positive flow is
  into New York:
  - `Ties_ISONE_AC`, `Ties_PJM_AC` and `Ties_IESO_AC`: the flow into New York summed over the neighbor's border
    branches (for PJM, PJM_East's 75-124 and PJM_Rest's 66-134 and 67-138), at most the sum of the `_import` caps of
    the neighbor's Sources that list border branches
    (`Source_NEISO_37`; `Source_PJM_66`, `Source_PJM_67` and `Source_PJM_75`; `Source_IESO_54`) and at least minus the
    sum of their `_export` caps;
  - `Ties_NEISO_HVDC` (NPX1385CSC), `Ties_PJM_HVDC_Neptune` (Neptune) and `Ties_PJM_HTP_VFT` (HTP and VFT together):
    the flow into New York on the links between the HVDC Source's bus and the neighbor's regions, within that
    Source's caps.

  In an hour when a cap can't be met, the interface's slack takes the excess at `interface_penalty`, as for the
  corridors, so the step stays feasible. PowerSimulations 0.33.5 does not count links in an interface's flow under the
  PTDF network model, so `src/network_options.jl` adds them (see `add_tie_caps!`). In the 2-day test of decision 10,
  rerun with the caps, every flow stayed within its caps in every hour, and no slack was used.

  With `tie_limits: "static"` or `neighbor_tie_caps: "static"`, no `Ties_*` interface is built, so the model sets each
  flow within the border branches' ratings, the corridors and the links' limits. With `neighbor_tie_caps: "static"`,
  the HQ Sources still follow `tie_limits_<year>.csv`.
- Load: a `StandardLoad` named `load_<bus>` at each bus of `loads.csv`. In each hour, its load is the region's column
  of `neighbor_load_<year>.csv` times the bus's share times the factor in `monthly_factors.csv` for the hour's month
  (2019 calendar). The factor is the region's own if the file has a `region` column, and otherwise the same for every
  region. If the file has an `add_mw` column, the bus's share of the month's `add_mw` is added in each hour. Growth
  added this way, as a constant MW within the month, leaves the load's hourly variation as large as in the network's
  series, whereas a factor scales that variation along with the load. With `neighbor_ev: true`, the bus's share of
  the region's column of `neighbor_ev_<year>.csv` is added in each hour, without the factor: the monthly factors stand
  for the growth of the buildings' load, and the EV series for the growth in EV charging.
- Thermal units (`ThermalStandard`, under the run's `thermal_formulation`): a unit whose row names a `fuel_price_column`
  burns fuel at its heat rate (`HeatRateLM_1`, `HeatRateLM_0`) and that column's weekly price; a unit whose
  `fuel_price_column` is empty (nuclear and hydrogen-fired units, which the fuel price file does not price) has a
  constant marginal cost of `COST_1` $/MWh. A missing `Pmin` is 0, and a missing `maxRamp10` sets the ramp limit to
  `Pmax` per minute, which does not bind in hourly steps.
- Wind and solar: `RenewableDispatch` units with their capacity factors times `Pmax`, at 0 $/MWh, as New York's.
- Hydro: every row of `hydro_config.csv`, whatever its `is_small`, is a dispatchable run-of-river `HydroDispatch` unit
  with its capacity factors times `Pmax`, at 3 $/MWh, as New York's large hydro. (New York's small hydro is subtracted
  from its zones' load instead.)
- Units per bus (`neighbor_renewables: "bus"`): each bus's wind units are built as one wind unit, its solar units as
  one solar unit and its hydro units as one hydro unit, named `<region>_<kind>_<bus>` (`ISONE_wind_21`), for a smaller
  model (`merge_by_bus`). Its `Pmax` is the sum of the units' and its capacity factor in each hour their mean weighted
  by `Pmax`, so the bus's available energy is unchanged. Merging happens in ACORN, not in the series, because the
  weights depend on each run's capacities while a climate's `neighbor_*_<year>.csv` series serve every run. A merged
  wind unit may mix onshore and offshore wind, and a merged solar unit utility and distributed solar, so `zonal.nc`
  and `unit_summary.csv` report them as the types `wind` and `solar` (`docs/outputs.md`); a merged hydro unit is
  `hydro`. With `"units"`, the default, each row is a unit, with the types it had before.
- Storage, if `storage_config.csv` exists: built by ACORN's storage builder unchanged, as New York's lithium-ion
  storage (`EnergyReservoirStorage`, `EndCap` MW, `EndEnergyCap` MWh, efficiency 0.92 each way, state of charge
  between 10% and 100%, starting at 50%, discharging at `storage_discharge_cost`).
- Reserves: the Reg_Up requirement is 5% of New York's load and the Flex_Up requirement 10% of New York's available
  wind and solar, and only units at New York's buses can provide them.
- Shedding: `"nodes"` needs `zonal_shedding: true`. A `Shed_<bus>` unit at each external load bus serves unserved
  neighbor load at `load_shed_penalty`, the same penalty as New York's.

A run with `"nodes"` needs these files besides those of a `"sources"` run.

| File | Contents |
|---|---|
| `config/neighbors/loads.csv` | region, bus_id, share; regions `ISONE`, `PJM_East`, `PJM_Rest`, `IESO`; each region's shares sum to 1 |
| `config/neighbors/monthly_factors.csv` | month, factor; 12 rows, for every region. Or region, month, factor; 12 rows for each region of `loads.csv`. Optionally `add_mw`, MW added to the region's load in every hour of the month |
| `config/neighbors/thermal_config.csv` | the columns of `config/gen/thermal_config.csv`, plus `region` and `fuel_price_column` (a column of the run's fuel price file, or empty for a constant marginal cost of `COST_1` $/MWh), and optionally `floor_practice` and `floor_engineering` (`full_load_dispatch`'s floors, fractions of Pmax; see `output_floor` in `docs/options.md`) |
| `config/neighbors/renewable_config.csv` | the columns of `config/gen/wind_config.csv`, plus `region` and `kind` (`wind` or `solar`); a wind row needs `technology` `onshore_wind` or `offshore_wind` (genx-tools writes it), or a name with one of the prefixes in `docs/outputs.md`, or the run stops |
| `config/neighbors/hydro_config.csv` | the columns of `config/gen/hydro_config.csv`, plus `region` |
| `config/neighbors/storage_config.csv` | optional; the columns of `config/gen/storage_config.csv`, plus `region` |
| `neighbor_load_<year>.csv` | in `TIMESERIES_DIR`: `datetime` (2019 calendar, UTC), then `ISONE`, `PJM_East`, `PJM_Rest`, `IESO` in MW at the 2019 level |
| `neighbor_ev_<year>.csv` | with `neighbor_ev: true`, in `TIMESERIES_DIR`: `datetime` (2019 calendar, UTC), then the regions' EV load in MW, with the columns of `neighbor_load_<year>.csv` |
| `neighbor_wind_<year>.csv`, `neighbor_solar_<year>.csv`, `neighbor_hydro_<year>.csv` | in `TIMESERIES_DIR`: `datetime`, then capacity factors, one column per `Name`; read only if the table has units of that kind |

The columns ACORN reads are `region`, `bus_id` and `share` (loads); `Name`, `bus_id`, `UnitType`, `FuelType`, `Pmax`,
`Pmin`, `maxRamp10`, `HeatRateLM_1`, `HeatRateLM_0`, `COST_1`, `region` and `fuel_price_column` (thermal); `Name`,
`bus_id`, `Pmax`, `region` and `kind` (renewables); `Name`, `bus_id`, `Pmax` and `region` (hydro); and `Name`,
`bus_id`, `EndCap`, `EndEnergyCap` and `region` (storage). ACORN stops with an error if:
- a file or column is missing;
- `bus_config.csv` still has the zone `PJM` (a run written before PJM was split), in any run, `"sources"` or `"nodes"`;
- a row's region is not `ISONE`, `PJM_East`, `PJM_Rest` or `IESO`, or its bus is not in `bus_config.csv` or not in the
  region's zone;
- `loads.csv` lists a bus twice, a share is negative, or a region's shares do not sum to 1;
- `monthly_factors.csv` lacks a month (of a region of `loads.csv`, if it has a `region` column), lists a region that is
  not a neighbor, has a factor that is not positive, or has an `add_mw` that is missing or not finite, or that makes a
  bus's load negative in some hour;
- `neighbor_load_<year>.csv` has a negative load, or, with `neighbor_ev: true`, `neighbor_ev_<year>.csv` lacks a
  region's column or has a missing, non-finite or negative value;
- a thermal row has neither a `fuel_price_column` nor a `COST_1`, or its `fuel_price_column` names no column of the fuel
  price file;
- a renewable row's `kind` is not `wind` or `solar`;
- a table has units in a region that has no rows in `loads.csv`;
- a capacity factor is missing, not finite or negative.

It warns if a capacity factor is above 1, or if a thermal unit's `FuelType` is not one ACORN knows (the unit is then
recorded as fuel OTHER). In `zonal.nc` and `unit_summary.csv`, a neighbor's thermal unit has a generation type from its
`UnitType` and `FuelType` (`docs/outputs.md`), and its fuel and CO2 are counted only if it has a fuel that ACORN knows
and either a `fuel_price_column` or a constant cost and a positive heat rate. ACORN reads `FuelType` Hydrogen as its
own `hydrogen`, which `hydrogen_fuel: "rng"` counts as renewable natural gas. For results written before schema
version 3, `scripts/compare_runs.py` takes New York's hydrogen peak from every thermal unit whose name starts with
`Hydrogen_`, so a neighbor hydrogen unit needs a name that starts otherwise.

Outputs, besides the usual files:
- `neighbors.csv`: per region and hour, load, generation by technology (thermal, wind, solar, hydro), storage discharge
  and charge, shedding, net export to New York (the sum of the flows into New York on the region's border branches
  and links) and net export to the other neighbor regions (`net_export_to_neighbors_mw`: PJM_East's flow to PJM_Rest
  on the six branches between them, and its negative for PJM_Rest). In each row, thermal + wind + solar + hydro +
  storage discharge - storage charge + shedding = load + net export to New York + net export to the other neighbor
  regions; the run prints the largest hourly residual.
- `neighbor_ties.csv`: the hourly flow into New York on each border branch and link, with its region, kind (`branch`
  or `link`), buses and rating.
- `unserved_by_zone.csv` gains the columns `ISONE`, `PJM_East`, `PJM_Rest` and `IESO`. `unserved_summary.csv` keeps New
  York's zones and the reference-bus slack only, and `unserved_summary_neighbors.csv` gives the same summary per region,
  so the totals in `batch/job.py`'s `DONE` and in `batch/collect.py` are New York's. `DONE` reports the neighbors'
  shedding separately, as `unserved_neighbors_mwh`.
- `zone_flows.csv` includes the links' flows. `ties.csv` lists the HQ Sources only.
- `interfaces.csv` includes `IF_14` between PJM_East and PJM_Rest and, when `tie_limits` and `neighbor_tie_caps` are
  both `"hourly"`, the `Ties_*` interfaces with their hourly limits (`lb_mw`, `ub_mw`) and slacks.
- The CO2 and curtailment CSV files cover New York's units only. `zonal.nc` and `unit_summary.csv` also cover the
  neighbor regions' units: their generation, available and curtailed power, and the fuel and CO2 of the units with a
  `fuel_price_column` (gas and coal, as genx-tools writes them). The units with a constant `COST_1` (nuclear, biomass
  and hydrogen) burn no fuel in the model, so their fuel and CO2 are not counted.
- The objective includes the neighbors' production cost, so it cannot be compared with a `"sources"` run's.
- `scripts/compare_runs.py` adds each region's hourly net flow into New York, from `neighbors.csv`, to the imports and
  exports.

## Placement of load and generators inside a region

The lines inside each neighbor are unrated (`IF_14` limits the six between PJM_East and PJM_Rest together), but paths
through New York run in parallel with them, so a transfer between two buses of one neighbor flows partly over New York's
border branches. From the network's power transfer distribution factors (PTDF, computed 2026-12-13): of 1 MW moved from
bus 124 (PJM_East) to bus 138 (PJM_Rest), 0.70 MW passes through New York, entering on 75-124 (0.34 MW) and 66-134 (0.36
MW) and leaving on 67-138 (rated 660 MW). Of 1 MW moved from bus 29 to bus 35 inside ISO-NE, 0.33 MW crosses 29-37
(rated 200 MW), and of 1 MW moved from bus 100 to bus 102 inside IESO, 0.40 MW crosses 48-100 (rated 450 MW). Where a
region's generators are at different buses from its load, the model has to dispatch them so that these flows stay within
the branch ratings, or shed load in the neighbor, in New York or both.

In a 3-day test before PJM was split (the GenX least-cost run, the first three days of weather year 1983 on the 2019
calendar) with a synthetic fleet that put 75 of PJM's 77 GW of thermal capacity at buses 132, 134 and 138 while 45% of
PJM's load was at bus 124, PJM shed 955 GWh and New York's zones C and A shed 129 GWh; how that shedding splits between
PJM and New York may depend on the solver (see the open questions). With the same fleet split over each region's buses
by the load shares, no load was shed.

Before the simulation is built, each `"nodes"` run prints the flow into New York on each border branch if the region's
thermal units together met its mean load, each in proportion to its capacity (its wind, solar, hydro and storage are
left out), and warns when a flow exceeds half the branch's rating. For the first test fleet it gave -6593 MW on 75-124
(6593 MW from New York into PJM; rated 2000 MW); for the split fleet, 0 MW on every branch.

The reverse also holds: a transfer inside New York flows partly through the neighbors, so the border branches'
ratings apply to that loop flow together with the interchange. With `"nodes"` the neighbors' generators can be
redispatched to offset it, at the difference in their costs, but the ratings still bind. On 22 April with 2014 weather
(the GenX least-cost run, the hydro and cost options of 2026-12-14), 66-134 was at its rating in all 24 hours, both
with `"nodes"` and with `"sources"` and the external buses; its dual averaged 1.7 $/MWh with `"nodes"` and 95 $/MWh
with `"sources"`. With `"nodes"`, 29-37 was at its rating in 21 hours and 48-100 in 13. NYgrid prices each
region's generators at that region's LBMP, so the offset costs it nothing.

## Decisions

By Vivek:
- each neighbor's load follows the same TGW weather as New York's (2026-12-07);
- load and fleet go on the existing external buses, placed so that flows split across each neighbor's ties as they did
  historically (2026-12-11);
- the links in `hvdc_config.csv` are built between their external buses and New York's (2026-12-11);
- neighbor load is scaled by New York's monthly load growth (2026-12-11);
- on 2026-12-13, the choices below:
  1. PJM is one region (buses 124, 125, 132, 134, 138), and the lines inside it stay unrated. ISO-NE is buses 21, 29 and
     35; IESO is buses 100, 102 and 103. Hydro-Québec stays a Source. Replaced on 2026-12-14: PJM is split into GenX's
     two regions, PJM_East (buses 124 and 125) and PJM_Rest (132, 134 and 138). Juniata (132) has no tie to New York, so
     its share of load and capacity is 0. One interface on the six branches between the two regions' buses limits the
     flow from PJM_East to PJM_Rest to the capacity of GenX's line between them: 9,980 MW existing plus what the GenX
     solution builds (798 MW in the least-cost solution and in every MGA solution of inputs_p3). The lines inside each
     region stay unrated. NYLoadModel.jl's release data-2026-12-14 gives the two regions' load (PJM's total split by
     PJM_East's share, with no PJM column).
  2. Load can go unserved at the external buses, at the same penalty as New York's, and that shedding is reported
     separately from New York's.
  3. Neighbor storage is included, because ACORN's storage builder works at the external buses unchanged.
  4. EV load does not enter the monthly factors.
  5. A region's load is split across its buses by the shares in `loads.csv`, which ny-energy-transition sets in
     proportion to the buses' tie ratings. Whether flows then split as they did historically (2026-12-11) has not been
     checked.
  6. The validation below is not run yet.
  7. The links' limits are those of `hvdc_config.csv`. Changed on 2026-12-16 to NYISO's transfer capabilities
     (`docs/inputs.md`): Neptune and HTP 660 MW for imports only, VFT ±315 MW; NPX1385CSC keeps ±530 MW.
  8. The corridors leave out the links, and the HQ Sources keep `tie_limits: "hourly"`.
  9. The tie limits to ISO-NE, PJM and IESO are the ratings of the border branches and the links, not GenX's hourly
     caps.
  10. Later the same day, replacing 9: with `tie_limits: "hourly"`, GenX's hourly caps also bind the flows to ISO-NE,
      PJM and IESO, per region over the border branches and per HVDC Source over the links, with a slack at
      `interface_penalty`. In a 2-day test (4-5 June of weather year 1983) without them, New York exported 4955 MW to
      PJM at 2 a.m. on 4 June: the 2975 MW corridor plus Neptune, HTP and VFT at 660 MW each. Over those two days, the
      import caps of PJM's Sources in GenX's file summed to a mean of 549 MW, and their export caps to 1055 MW.
- on 2026-12-16, replacing decision 10 in runs that set `neighbor_tie_caps: "static"`: the ties to ISO-NE, PJM and
  IESO are limited by the border branches' ratings, the corridors and the links' limits, and the model chooses the
  direction of each flow, rather than taking GenX's hourly caps. GenX's least-cost solution sends power from New York
  to IESO in nearly every hour: in the least-cost run's `tie_limits_2012.csv`, the IESO Source's import cap is 0 in
  8570 of 8760 hours, so with the caps New York can import from IESO, without slack, in only 190 hours. Hydro-Québec
  stays a Source whose imports follow its contracts, so the HQ Sources keep their hourly caps. The option's default,
  `"hourly"`, keeps decision 10's caps.
- on 2026-12-16, later: Hydro-Québec's ties follow fixed hourly schedules, rather than priced imports under hourly
  caps (`source_schedules: "fixed"`).

## Where the inputs come from

ACORN reads no GenX output. For the paper's runs, ny-energy-transition writes the files above:
- Load: NYLoadModel.jl's neural networks for the neighbors (one each for NENG_Rest, IESO and PJM; decided 2026-12-10),
  run on TGW's population-weighted temperatures, at the level of the last training year (2019). PJM's total is split
  between PJM_East and PJM_Rest by PJM_East's share of PJM's load, fitted on EIA-930's load by PJM transmission zone
  (decided 2026-12-14; NY-Energy-Transition/NYLoadModel.jl#31).
- EV load (`neighbor_ev: true`): NYLoadModel.jl's `neighbor_ev` gives each region's increase in EFS's light-duty-vehicle
  load from 2018 to the model year, summed over its states, the same in every weather year; IESO takes New York's
  increase per unit of load (decision of 2026-12-15).
- Monthly factors: f_m = L̄_run,m / L̄_base,m (Vivek, 2026-12-11), where L̄_run,m is New York's mean load in month *m*
  as the run scales it (the baseline times `load_scaling.base`, plus the ResStock and ComStock components times
  `load_scaling.res` and `load_scaling.com`; not EV, decision 4) and L̄_base,m is New York's mean baseline load in
  month *m*, both over the years of the run's TGW experiment. ny-energy-transition computes the factors and writes
  `monthly_factors.csv`; ACORN applies the factor of each hour's month, without interpolating between months. With a
  `region` column, the file can give each region its own factors: genx-tools' `--growth efs` scales New York's growth
  by each region's growth in an EFS scenario relative to New York's, and IESO keeps New York's (decision of
  2026-12-15).
- Generators: GenX's neighbor zones, aggregated by region, technology and external bus (one row each, `Pmin` 0);
  GenX's PJM_East and PJM_Rest zones are the regions of the same names.
- Fuel prices: each thermal row names a column of the run's fuel price file (`fuel_price_column`). The columns of
  `time_series/fuelPriceWeekly_2023.csv` are New York's prices (`NG_A2E` to `coal_NY`), so neighbor units pay New
  York's fuel prices.
- Wind and solar: a new Julia package for capacity factors (not yet published), at EIA-860 plant sites in ISO-NE and
  PJM and at Ontario's plant sites, scaled to GenX's capacity by technology and zone.

## Validation (not done)

In the historical climate (TGW's historical run, 2002-2019, the years NYLoadModel.jl trains on):
- each neighbor's price against NYISO's proxy-bus LBMPs for that neighbor;
- flows on each interface against NYISO's published interface flows, by hour and as monthly means;
- flows and prices against GenX's for the same portfolio.

The first two compare with the system as it was, so they need fleets and fuel prices for those years, while a run
uses one `fuel_price_file` for every weather year.

## Open questions

- Prices: `neighbors.csv` has no price column. A region's price would be the load-weighted mean of its buses' nodal
  prices, from the duals that `price_duals` records; `scripts/nodal_prices.py` has not been checked with load at the
  external buses.
- Link Sources in a `"sources"` run: `external_interconnects.csv` gives `PJM_HVDC_Neptune` -660 to 660 MW and
  `PJM_HTP_VFT` -1320 to 1320 MW, while Neptune imports only and HTP and VFT together import up to 975 MW and export
  up to 315 MW. With `tie_limits: "hourly"`, the least-cost run's caps for 2012 let the Neptune Source export in 591
  hours (up to 660 MW) and the HTP and VFT Source import 1230 MW in every hour. Whether these Sources should take the
  links' limits is not decided.
- Corridor limits: the corridors keep the limits of the `"sources"` model. A limit below the sum of a corridor's
  branch ratings would need a new column in `external_interconnects.csv`.
- Neighbor pumped storage has no table of its own: genx-tools writes it into `storage_config.csv` with the batteries,
  so ACORN builds it like a battery and `zonal.nc` types it `battery`. The neighbors' CO2 and curtailment are in
  `zonal.nc` and `unit_summary.csv` only, and their CO2 leaves out biomass.
- Which side sheds: New York's and the neighbors' shedding have the same penalty (`load_shed_penalty`). In an hour when
  both shed and the network can carry 1 MW more from one to the other within its limits, moving 1 MW of shedding from
  one side to the other leaves the objective unchanged, so the split between New York's and a neighbor's unserved
  energy is arbitrary and can differ between solvers. A penalty a few $/MWh higher on one side would settle it; which
  side should shed first is not decided.
