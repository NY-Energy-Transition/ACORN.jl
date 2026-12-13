# Neighboring systems as load and generators (design)

Status: proposed, not implemented. This document describes how sienna_ny would represent ISO-NE, PJM and IESO by
their own load and generators, as an option that is off by default. Decisions already made are dated; the rest are
open.

## Neighbors as Sources (the default)

Each neighbor is one or more `PSY.Source` units (`config/grid/external_interconnects.csv`), each on a New York bus,
which import up to `if_max_mw` at the price `interconnect_prices[interface]` and export up to `-if_min_mw` at
`export_price` (`src/FULL_SIMULATION.jl`, the loop after "External interconnects"):

| Source | NY bus (zone) | Limits (MW) | Border branches listed |
|---|---|---|---|
| NEISO | 37 (F) | -1400 to 1400 | 29-37, 35-73 |
| IESO | 54 (A) | -1950 to 1600 | 48-100, 54-102, 54-103 |
| PJM | 66, 67 (C); 75 (G) | -315 to 315, -660 to 660, -2000 to 2000 | 66-134, 67-138, 75-124 |
| HQ_D, HQ_J | 48 (D), 81 (J) | -1250 to 1250 each | none |
| NEISO_HVDC, PJM_HVDC_Neptune, PJM_HTP_VFT | 80 (K), 79 (K), 81 (J) | -530 to 530, -660 to 660, -1320 to 1320 | none |

The external buses (ISO-NE 21, 29, 35; IESO 100, 102, 103; PJM 124, 125, 132, 134, 138) have no load or generators,
and the lines between them are unrated. They carry only flow that leaves New York at one border branch and returns at
another. The border branches of each `interface` form a corridor interface (`IF_NEISO_corridor`, `IF_IESO_corridor`,
`IF_PJM_corridor`), limited to the sum of the limits of that interface's Sources that list border branches. The HVDC
Sources list none, so `IF_PJM_corridor` is limited to -2975 to 2975 MW. The links in `hvdc_config.csv`
(NPX1385CSC 21-80, Neptune 124-79, HTP and VFT 125-81; VFT is an AC variable frequency transformer) are not built; the
three HVDC Sources stand in for them. With `tie_limits: "hourly"`, each Source's limits follow
`tie_limits_<year>.csv`, which ny-energy-transition (the paper's meta-repository) writes from a GenX solution.

## Proposed option

A new key in `simulation.json`, `neighbors`:
- `"sources"` (default): the model described above.
- `"nodes"`: ISO-NE, PJM and IESO become load and generators on their existing external buses. Hydro-Québec stays a
  Source; it has no buses in the network.

Decided by Vivek:
- each neighbor's load follows the same TGW weather as New York's (2026-12-07);
- load and fleet go on the existing external buses, placed so that flows split across each neighbor's ties as they did
  historically (2026-12-11);
- the links in `hvdc_config.csv` are built between their external buses and New York's (2026-12-11);
- neighbor load is scaled by New York's monthly load growth (2026-12-11; see Inputs).

Proposed here, not yet decided:
- the lines inside each neighbor stay unrated;
- tie limits are the ratings of the border branches and the links, so the ties to ISO-NE, PJM and IESO do not use
  GenX's hourly caps (for HQ, see decision 8);
- each neighbor keeps a corridor interface over its AC border branches, with a limit below the sum of their ratings;
  whether the links join it is open.

## Files sienna_ny would read

sienna_ny defines these formats; it never reads GenX output. For the paper's runs, ny-energy-transition writes them.

| File | Contents |
|---|---|
| `config/neighbors/loads.csv` | region, bus_id, share (each region's shares sum to 1) |
| `config/neighbors/generators.csv` | Name, region, bus_id, technology, Pmax, Pmin, heat rate, fuel, ramp limits, variable O&M |
| `config/neighbors/storage.csv` | as `storage_config.csv`, at external buses (optional) |
| `time_series/<climate>/neighbor_load_<year>.csv` | one column per region, MW, at the 2019 level |
| `time_series/<climate>/neighbor_wind_<year>.csv`, `neighbor_solar_<year>.csv` | capacity factors, one column per generator Name |
| `time_series/neighborFuelPriceWeekly_<year>.csv` | weekly prices by region and fuel, in the format of `time_series/fuelPriceWeekly_2023.csv`, named by a new key `neighbor_fuel_price_file` |

The monthly factors (below) need New York's monthly mean load by component over the run's TGW experiment, which
ny-load-model would write in the same folder as the series.

## Changes to the code

In `src/FULL_SIMULATION.jl` unless noted:
- Sources: with `"nodes"`, build only the HQ rows of `external_interconnects.csv`. Corridors: build each neighbor's
  corridor over the same border branches, with limits from a new column. A limit equal to the sum of the branch
  ratings would never bind, because each branch is held to its own rating.
- Links: build the links in `hvdc_config.csv` (the commented loop after `# HVDC`, `_build_hvdc` in
  `src/parsing_utils.jl`, and the commented HVDC device model near the end). `_build_hvdc` takes one symmetric
  rating, so asymmetric limits, such as import-only links (decision 7), need a change to it.
- Neighbor load: a `StandardLoad` per row of `loads.csv`, with the region's series times its share times the monthly
  factors.
- Neighbor generators: thermal units as `ThermalStandard` under the run's `thermal_formulation`; wind and solar as
  `RenewableDispatch` with their capacity factor series; hydro and storage as for New York's.
- Reserves: `add_reserves` sizes Reg_Up from every `StandardLoad` and Flex_Up from every `RenewableGen`. Every unit
  other than loads and Sources can supply them (renewables excepted for Flex_Up), wherever it is. The requirements and
  the units that supply them must be limited to New York's zones, or the neighbors' load, wind and solar raise New
  York's requirements and their units meet them.
- Fuel prices: `_fuel_price_column` (`src/parsing_utils.jl`) prices natural gas in any zone it does not list at NG_A2E,
  oil at the upstate columns and coal at coal_NY. Neighbor units need their regions' prices from the neighbor price
  file.
- Shedding: with `zonal_shedding`, a shedding unit at every load bus, external ones included. Their output is
  reported separately from New York's (`unserved_by_zone.csv` gains ISONE, PJM and IESO columns, and the summary
  separates them), and their penalty may differ (decision 2).
- Outputs (`src/post_process.jl`): `ties.csv` reports flows on the border branches and links per neighbor; a new
  `neighbors.csv` gives each region's hourly load, generation by technology, net export to New York, and price (the
  load-weighted mean of its buses' prices, computed as `scripts/nodal_prices.py` does from the duals that
  `price_duals` records).
- Scripts: `scripts/nodal_prices.py` and `preprocessing/grid.py`, which read `external_interconnects.csv`, must handle
  a file with only the HQ rows. `scripts/pockets.py` counts an hour as a shedding hour when any column of
  `unserved_by_zone.csv` is positive, so it must leave out the neighbors' new columns.

## Inputs and where they come from

- Load: ny-load-model's planned neural networks for the neighbors (one each for NENG_Rest, IESO and PJM; Vivek,
  2026-12-10), run on TGW's population-weighted temperatures, at the level of the last training year (2019). Each
  month *m* is then scaled by f_m = L̄_run,m / L̄_base,m (Vivek, 2026-12-11). Here L̄_run,m is New York's mean load in
  month *m* as the run scales it (the baseline times `load_scaling.base`, plus the ResStock and ComStock components
  times `load_scaling.res` and `load_scaling.com`, and EV if decision 4 includes it), L̄_base,m is New York's mean
  baseline load in month *m*, and both means are over the years of the run's TGW experiment. Factors are interpolated
  linearly between mid-months. sienna_ny computes them at setup, because the electrification levels change from run
  to run: they are varied until a portfolio just meets the reliability standard (Vivek, 2026-12-09).
- Generators: for the paper's runs, GenX's neighbor zones (NENG_Rest, PJM_East, PJM_Rest, IESO), aggregated by
  technology, written by a new genx-downscale module. It needs GenX's `Generators_data` and `Fuels_data` for those
  zones, which ny-energy-transition's `workflow/get_genx.sh` does not copy (it copies `results/`, `settings/`,
  `system/Demand_data.csv` and `system/Network.csv`). A standalone fleet (for example from EIA-860) is not planned.
- Wind and solar: a new Julia package for capacity factors (not yet published), at EIA-860 plant sites in ISO-NE and
  PJM and at Ontario's plant sites, scaled to GenX's capacity by technology and zone.

## Validation

In the historical climate (TGW's historical run, 2002-2019, the years ny-load-model trains on):
- each neighbor's price against NYISO's proxy-bus LBMPs for that neighbor;
- flows on each interface against NYISO's published interface flows, by hour and as monthly means;
- flows and prices against GenX's for the same portfolio.

The first two compare with the system as it was, so they need fleets and fuel prices for those years, while a run
uses one `fuel_price_file` for every weather year (`fuelPriceWeekly_2023.csv` in `test_run` and in
ny-energy-transition's runs). Which fleets and prices each comparison uses is open (decision 6).

## Open decisions

1. PJM as one region or two (GenX's PJM_East and PJM_Rest). PJM's buses meet different ties (124 and 125 in New
   Jersey: the Ramapo tie to zone G and the links to J and K; 132, 134 and 138 in Pennsylvania: the two ties to C).
   With unrated lines between them, two regions behave as one unless GenX's PJM_East to PJM_Rest transfer limit is
   added between them. The load model has one PJM network (Vivek, 2026-12-10), so two regions would also need a
   split of PJM's load between them.
2. The shedding penalty at external buses, and whether neighbor shedding is allowed at all.
3. Whether to include neighbor storage and pumped storage (GenX has both).
4. Whether EV load enters the monthly factors. ny-load-model has no EV component (a run keeps its own `load_ev`
   files), so EV's monthly means would come from those files.
5. How to place load and generators so that flows split as they did historically: fit the shares to historical tie
   flows, or set them from population and plant locations near each bus and check the split.
6. The fleets and fuel prices for each validation comparison.
7. The links' ratings. `hvdc_config.csv` rates VFT at ±660 MW and NPX1385CSC at ±530 MW. NYISO's Technical Bulletin
   223 (https://www.nyiso.com/documents/20142/2931465/TB-223.pdf) gives VFT's transfer capability as 315 MW and the
   Cross-Sound Cable's as 330 MW (NPX1385CSC's name suggests it also includes the 1385 Northport–Norwalk cable), and
   says Neptune and HTP presently carry only imports to New York.
8. Whether the corridor interfaces include the links, and whether the HQ Sources still follow `tie_limits: "hourly"`
   under `"nodes"`.

## Order of work

1. The `neighbors` key with `"sources"` only, and the outputs reorganized so ties are reported per border branch (the
   results must not change).
2. Neighbor load and generators with a fixed test fleet, and the links built between their external buses and New
   York's, checked for each region's balance and for reserves.
3. The inputs from ny-load-model, the capacity-factor package and genx-downscale, built by ny-energy-transition.
4. Validation in the historical climate.
