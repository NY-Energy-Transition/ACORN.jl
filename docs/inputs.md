# Run inputs

A run reads its tables from `runs/<RUN_NAME>/config/`, its options from `runs/<RUN_NAME>/simulation.json`
(`docs/options.md`) and its hourly series from `time_series/<CLIMATE_SCENARIO>/`.

## Run folders

The network tables in `config/grid` should rarely change, apart from expanding connections.

ACORN reads no GenX output. [ny-energy-transition](https://github.com/vsrikrish/ny-energy-transition) builds runs
from a GenX capacity-expansion solution, with GenX's new capacity sited at buses, GenX's gas fleet and hourly tie
limits. It writes the run folder and its series in the formats described here, and pins a commit of ACORN.jl.

## Network

The network is the reduced NYgrid network from nygrid2sienna, with a DC power flow (PTDF). Lines inside New York have no
rating of their own; flows inside the state are limited by 13 interfaces (`IF_1` to `IF_13`), described below. With
the neighbors as Sources (the default), the network ends at New York's border buses: the ISO-NE, PJM and IESO buses
and the branches to them are not built (`external_buses`). Where they are built, the border branches to each neighbor
except HQ also form an import corridor (`IF_<area>_corridor`), limited to the sum of that neighbor's tie limits, and
`IF_14` limits the flow between PJM's two regions, PJM_East and PJM_Rest.

The interfaces in `config/grid/interfaceflow_limits.csv` (limits in MW, with the zones each crosses) and
`interfaceflow_mapping.csv` (each interface's branches, with the sign that counts flow in the named direction) are
nygrid2sienna's for 2040 and later (`Data/clcpa2040/config`: the 2040 limits on the 2030 mapping), `IF_1` to `IF_12`:
the zonal interfaces from A-B to I-K and `IF_12`, E-F and E-G together. A limit of -9999 leaves that direction
unlimited. nygrid2sienna's interfaces 13 to 15, its ties to ISO-NE, IESO and PJM, are left out: the ties' limits are
the Sources' (`tie_limits`). `IF_13` is ACORN's own: the branch from Long Island to New York City (79-82), which
nygrid2sienna's network lacks, limited to 175 MW each way. `IF_14` (`PJM_East-PJM_Rest`) is outside New York: the six
branches between the external buses of PJM_East (124, 125) and PJM_Rest (132, 134, 138), limited to the capacity of
GenX's line between the two regions, 10,778 MW each way in `test_run` (9,980 MW existing plus the 798 MW that GenX's
least-cost solution builds). PJM_East and PJM_Rest are zones of `bus_config.csv`. `IF_14` is built only with the
external buses, and its limits stay static even with `transmission_ratings: "dynamic"`.

In `test_run`, the links in `config/grid/hvdc_config.csv`, built only with `neighbors: "nodes"`, have NYISO's
transfer capabilities. NYISO's Technical Bulletin 223 (recertified 2026-09-08,
https://www.nyiso.com/documents/20142/2931465/TB-223.pdf) gives Neptune 660 MW (page 1) and HTP 660 MW (page 2), each
for imports to New York only, and Linden VFT (`VFT`) 315 MW in both directions (page 1), so Neptune's and HTP's
`Pmin` is 0. `NPX1385CSC` (21-80) stands for two ties between Connecticut and Long Island, both at bus 80 (Northport)
in the network: the Cross-Sound Cable, 330 MW in both directions (TB-223, page 1), and the 1385 Northport-Norwalk
cable, 200 MW in both directions. TB-223 does not cover the 1385 cable; its transfer capability is from NYISO's
transfer limitations report of 2026-12-15 (`SCH - NPX_1385`, https://mis.nyiso.com/public/pdf/ttcf/20261215ttcf.pdf,
page 3). `NPX1385CSC`'s limits are ±530 MW, their sum.

## Supply and fuel prices

The run's `config/gen/` tables hold the fossil-fuel units (priced with weekly fuel prices), the nuclear and hydrogen
units (all three are ThermalStandard units in the model), hydro, wind, solar, storage and pumped storage. Wind and
solar cost 0 $/MWh, as in NYgrid.

The fuel prices in `time_series/fuelPriceWeekly_2023.csv` are weekly, in $/MMBtu, for natural gas (zones A to E, F
to I, J and K), fuel oils 2 and 6 (upstate and downstate) and coal, with 2019 dates. They are nygrid2sienna's
`Data/fuelPriceWeekly_2019.csv` with each natural gas column and the coal column set to one price for all 53 weeks
(3.5695 to 4.3897 $/MMBtu for natural gas, by zone group, and 2.2 for coal), whose source is not documented. ACORN
takes these prices, and the hydrogen units' fuel price, to be per MMBtu at the higher heating value, as U.S. fuel prices
are quoted (`heat_rate_basis` in `docs/options.md`).
`src/parsing_utils.jl` assigns the columns to zones and fuels as nygrid2sienna does. The hydrogen units' fuel price
and heat rate are columns of `config/gen/hydrogen_config.csv`. Each nuclear unit's marginal cost, in $/MWh, is the
`COST_1` column of `config/gen/nuclear_config.csv`, and a run stops if the column is missing or a unit has no value.
In `test_run` it is the cost of GenX's nuclear resources in the inputs_p3 Current Policy case: the uranium price
(0.82 $/MMBtu) times the heat rate (10.45 MMBtu/MWh), plus variable O&M (2.47 $/MWh for the existing units, 2.86 $/MWh
for new ones), about 11.04 $/MWh for the existing units and 11.43 $/MWh for the new ones.

## Time series

A run's series are in `time_series/<CLIMATE_SCENARIO>`, where the climate scenario is one of `historical`,
`rcp45cooler`, `rcp45hotter`, `rcp85cooler` and `rcp85hotter`; each scenario changes the weather, so each has its own
series. Each weather year has these files:

- `hydro_<YEAR>.csv`, `solar_<YEAR>.csv` and `wind_<YEAR>.csv`: renewable output, by generator. The large hydro
  series (the Niagara and St. Lawrence plants) come from collaborators' process-based model, which includes the
  treaty and operating limits on New York's withdrawals;
- `load_baseline_<YEAR>.csv`, `load_resstock_<YEAR>.csv`, `load_comstock_<YEAR>.csv` and `load_ev_<YEAR>.csv`: the
  four load components, by zone;
- for the options that use them, `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv`, written by
  `preprocessing/make_ratings.py` (`uv run python -m preprocessing.make_ratings --help`; its docstring has examples),
  `tie_limits_<YEAR>.csv`, `tie_schedule_<YEAR>.csv`, `hydro_periods_<YEAR>.csv` and `temperature_<YEAR>.csv`.

There is no leap day: every file has exactly 8760 rows. The renewable series are capacity factors: to recover a unit's
available generation, multiply its series by its Pmax in the run's `config/gen` tables. Because the series are
capacity factors, runs with different capacities can share them and differ only in Pmax; the hourly variability comes
from the weather, not the capacity.

> [!WARNING]
> The model labels every file in `time_series` with 2019 timestamps, whatever year it holds. For example, a run for
> the year 2000 reads the `_2000.csv` files and labels their hours with 2019 timestamps, so for the model it is always
> 2019. With `overlap_days`, the hours taken from the neighboring years are labeled with the hours just before and
> after 2019 (late December 2018 and early January 2020), and no output holds them.

The load model, the separate package [NYLoadModel.jl](https://github.com/NY-Energy-Transition/NYLoadModel.jl),
also writes the load configs (`config/load/`) of the baseline, residential and commercial components; it writes no EV
config, so a run keeps its own `load_ev_config.csv`. Its baseline series are at the load level of its last training
year (2019 with the commands in its README), so `load_scaling` 1.0 for `base` keeps that level. It writes the
residential and commercial series either with the electrification level built in, with `load_scaling` 1.0 for `res`
and `com`, or at full adoption (level 1), with the levels in `load_scaling` (see NYLoadModel.jl's README). Its EV
series is the charging load of a fleet of vehicles (3 million vehicles unless another fleet is given), and
`load_scaling`'s `ev` is a multiple of that fleet: 2 stands for twice as many vehicles.

## Data sources

The repository holds the inputs for one run and one weather year: the configuration in `runs/test_run/config/`, the
historical series for 1983 in `time_series/historical/`, the weekly fuel prices and the conductor table. Series for
other weather years and for the future climate scenarios, the TGW weather and the hourly tie limits come from outside
the repository.

- The network, generator and load configuration builds on nygrid2sienna, a translation into Sienna of the
  [NYgrid](https://github.com/AndersonEnergyLab-Cornell/NYgrid) model of the Anderson Energy Lab at Cornell.
  nygrid2sienna's README notes that the network does not represent the actual transmission network. For how its 2040
  renewable and load profiles were made, it points to Liu et al., "Heterogeneous Vulnerability of Zero-Carbon Power
  Grids under Climate-Technological Changes" ([arXiv:2307.15079](https://arxiv.org/abs/2307.15079)), and to the
  scripts in [ny-clcpa2050](https://github.com/AndersonEnergyLab-Cornell/ny-clcpa2050). `THIRD_PARTY_NOTICES.md`
  lists the code and data taken from nygrid2sienna and reproduces nygrid2sienna's and NYgrid's licenses.
- The renewable and load series in `time_series/historical/` come from britols/sienna_ny; the repository does not
  document how they were made. The load model, NYLoadModel.jl, writes the baseline, residential, commercial and EV
  load series from NYISO's historical zonal load, NREL's ResStock and ComStock load profiles, NREL's EVI-Pro Lite
  charging profiles, and zonal temperatures that [acorn-julia](https://github.com/srikrishnan-lab/acorn-julia)
  computes from the TGW simulations (below); its README gives the commands.
- Weather-dependent transmission ratings need hourly weather from the TGW simulations, which
  `preprocessing/make_ratings.py` reads from the directory given as `--source-arg root=<TGW directory>` (one folder
  per experiment, such as `historical_1980_2019`). The climate scenario names (`historical`, `rcp45cooler`, ...) are
  those of the TGW experiments.

  Jones, A. D., Rastogi, D., Vahmani, P., Stansfield, A., Reed, K., Thurber, T., Ullrich, P., and Rice, J. S. (2022).
  IM3/HyperFACETS Thermodynamic Global Warming (TGW) Simulation Datasets [Data set].
  https://doi.org/10.57931/1885756
- The conductor data in `preprocessing/data/conductor_types.csv` are `Data/Cablemodel.csv` from ny-clcpa2050.
- Hourly tie limits (`tie_limits_<YEAR>.csv`, for `"tie_limits": "hourly"`) and tie schedules
  (`tie_schedule_<YEAR>.csv`, for `"source_schedules": "fixed"`) are made outside this repository.
- Hourly temperatures (`temperature_<YEAR>.csv`, for `thermal_derating`) have a `datetime` column, then New York's
  zones A–K and the regions ISONE, IESO, PJM_East and PJM_Rest, in °C. ny-energy-transition's
  `workflow/load/temperature_series.jl` writes them from the TGW zone temperatures that the load model reads, a
  region's temperature being the population-weighted mean of its zones'.
