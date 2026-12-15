# Deferred work

The work below is planned but deferred, as of 2026-12-15, until two steps are done:
- ny-energy-transition, the workflow repository that runs ACORN on GenX's solutions, has built the production series:
  the hourly load, wind, solar, hydro, tie-limit and neighbor series for the GenX solutions it studies, from TGW weather
  and calibrated capacity factors;
- the timing and memory experiments (that repository's `workflow/batch/experiments.toml`) have run ACORN on them.

## 1. Hydro-Québec

With either value of `neighbors`, ACORN represents Hydro-Québec as two Sources, `HQ_D` at bus 48 (zone D) and `HQ_J` at
bus 81 (zone J). Each is limited to 1,250 MW in each direction, or to the hourly caps in `tie_limits_<year>.csv` when
`tie_limits` is `"hourly"` (`docs/neighbors.md`). A Source has no load and no reservoirs, so what Hydro-Québec sends to
or takes from New York depends only on prices and tie limits, not on Québec's winter demand or on how much water a dry
year leaves. Hydro-Québec has become a net importer over time, which makes its load and its water worth modeling.

The GenX case (Current_Policy_p3) had no public generation data from Hydro-Québec to draw on. Its Hydro-Québec zone
has no load and one resource, `HQ_hydro_quebec_1`, that produces 1,250 MW in every hour, with lines to ISO-NE, to New
York's zones D and J (J is the Champlain Hudson Power Express, which GenX builds) and from IESO. Neither model
represents Québec's load or its hydro plants.

The first step is to find which public data exist for:
- its load: hourly or daily demand in Québec;
- its hydro resource: generation (in total or by plant), reservoir storage and inflows to its main river systems;
- the historical flows on its ties to New York, ISO-NE and IESO, from the ISOs' published interface or interchange data
  (NYgrid's `main.m` downloads NYISO's hourly interface flows).

Depending on what exists, Hydro-Québec could become:
- load and generators on buses of its own, as ISO-NE, PJM and IESO are with `"neighbors": "nodes"`. This needs
  external buses and branches for Hydro-Québec, which NYgrid's network does not have. Its load would come from a neural
  network trained on Québec's demand, as ny-load-model's do for the other neighbors, and its hydro fleet would be held
  to an energy per period, as the option `hydro_energy_periods` holds Niagara and St. Lawrence;
- or a Source whose limits or prices change with a water-availability index built from the same data.

The data and series would be built in ny-energy-transition and ny-load-model, and the model change made in ACORN.jl and
described in `docs/neighbors.md`.

## 2. ACORN.jl as a package that extends Sienna

`docs/package.md` gives the design and the order of work, which starts once the experiments have run. Step 1 of that
order still makes the short reference windows that each later PR must reproduce. The experiments' full-year runs could
take the place of its second reference, a full 1983 run on Hopper, and the commit it names for the reference outputs,
0d555a9, is to become the release the work starts from.

## 3. Docstrings and a documentation site with Documenter.jl

ACORN.jl has no API documentation site; the README's "API Reference" section lists where the code is documented. Once
ACORN.jl is a package (section 2), it and the other Julia packages in the NY-Energy-Transition GitHub organization
(GenXTools, NYLoadModel and RenewableCF) would each get:
- a docstring for every exported function and type;
- a site built with [Documenter.jl](https://documenter.juliadocs.org) and published to GitHub Pages by a GitHub Actions
  workflow at each release;
- the short examples as doctests, so that an example that no longer runs fails the documentation build;
- for ACORN.jl, the design documents in `docs/` (`neighbors.md`, `outputs.md`, `package.md` and this file) as pages of
  the site.

## 4. Tutorials

Each tutorial would cover one step of the workflow and run on small test data:
- turning a GenX solution into the inputs of an ACORN run (GenXTools);
- load series from temperatures (NYLoadModel);
- wind and solar capacity factors and their calibration (RenewableCF);
- hourly tie limits from a GenX solution (GenXTools);
- running ACORN for a few days and reading `zonal.nc`;
- reducing a network (section 5), on a realistic but synthetic network.

Two choices are open:
- the format: Pluto or Jupyter notebooks, or Literate.jl scripts, from which Literate writes both pages for the
  Documenter site and Jupyter notebooks;
- where each tutorial lives: in its package's repository, or in ny-energy-transition for the whole workflow.

The test data must be data that can be redistributed. They cannot include anything derived from PJM's Data Miner, whose
terms forbid redistributing data derived from it without a PJM membership. The tutorials should run in continuous
integration so that they keep working.

## 5. Network reduction for other power systems

ACORN's network is NYgrid's reduced network of New York, translated into Sienna by nygrid2sienna. NYgrid is written in
MATLAB with MATPOWER, and its README credits the E4ST Network Reduction Toolbox, which reduces a MATPOWER case. The plan
is to reproduce the reduction in Julia, so that ACORN can be built for other power systems whose full network data are
available (step 5).

The toolbox's page (https://e4st.com/network-reduction-toolbox/, read on 2026-12-15) says that:
- the toolbox is MATLAB code that "performs modified Ward reduction";
- its inputs are a full power-flow case in MATPOWER format and the list of buses to eliminate, and its outputs are the
  reduced case, the bus that each generator of an eliminated bus moves to, and which branches are equivalent lines;
- the Ward reduction "is still used when generating E4ST.jl inputs", though the toolbox does not work with E4ST.jl
  directly;
- users are asked to cite the paper that describes the method: D. Shi, D. L. Shawhan, N. Li, D. J. Tylavsky,
  J. T. Taber, R. D. Zimmerman and W. D. Schulze, "Optimal generation investment planning: Pt. 1: network
  equivalents," 2012 North American Power Symposium, https://doi.org/10.1109/NAPS.2012.6336375 (the page lists the
  first six authors).

The page states no license; its only copyright text is the site's footer. The toolbox's own files have not been checked
for one.

PowerNetworkMatrices.jl 0.19.0, the version in `Manifest.toml`, already has a Ward reduction, `WardReduction`. It maps
each eliminated bus to a boundary bus by impedance and adds equivalent branches and admittances.

The work has five steps:
1. Find out from NYgrid's authors which full network NYgrid reduced, which buses it kept and with which settings.
2. Compare `WardReduction` with the modified Ward reduction of Shi et al. (2012), and ask the E4ST team how they reduce
   networks for E4ST.jl.
3. Add to `WardReduction` what the comparison finds missing, working on PowerSystems data and keeping the generators'
   new buses and the equivalent lines.
4. Test the reduction first by reproducing NYgrid's reduced network from the same full network, then on a realistic but
   synthetic network, such as one from Texas A&M University's Electric Grid Test Case Repository. Such a network,
   which can be published, is also the test data for the package and the tutorial (section 4).
5. Document the data needed to build ACORN for another system: a full bus-branch network with the generators'
   locations. FERC Form 715 power-flow cases, the full models that US transmitting utilities file each year, are
   Critical Energy/Electric Infrastructure Information (CEII), so FERC's CEII rules decide whether a reduction of one
   can be published.
