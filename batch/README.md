# Batch runs on SLURM clusters and AWS

A batch is a set of ACORN jobs. Each job is one combination of run, variant, climate scenario and weather year,
and makes one call to `src/FULL_SIMULATION.jl`. The same container image and the same job script run on a cluster and on
AWS; only the launcher differs.

| step | file | what it does |
|---|---|---|
| spec | `examples/*.toml` | runs, variants (option or series changes, solver), climates, years |
| manifest | `manifest.py` | expands a spec into one CSV row per job, after checking each job's options and input files; the row number is the array index |
| job | `job.py` | stages one job's inputs to node-local scratch, runs the year, packs and stores the results |
| pack | `pack_results.py` | copies the results, gzips large CSVs, and can store `results.nc` as float32 |
| status | `collect.py` | done, failed and missing jobs, the indices to resubmit, a table of summaries |
| image | `Dockerfile`, `.github/workflows/batch-image.yml` | Julia 1.12.6 with the Manifest precompiled, plus Python |
| SLURM | `slurm/submit.sh`, `slurm/job.sbatch`, `sites/*.env` | array jobs on a SLURM cluster |
| progress | `slurm/status.sh` | the step each task of a SLURM array has reached, and which are stuck in their startup |
| AWS | `aws/stack.yaml`, `aws/submit.sh` | AWS Batch on Spot instances, S3 for inputs and results |

## Spec and manifest

```
python batch/manifest.py batch/examples/test_run.toml        # writes batch/examples/test_run.csv
```

`manifest.py` needs Python 3.11 or later; where the system's Python is older, run it with
`uv run --no-project --python 3.12 python batch/manifest.py ...`.

`manifest.py`'s docstring lists the spec keys. Each job reads `runs/<run>/config/`, `runs/<run>/simulation.json`, the
fuel-price file that simulation.json names, and the `*_<year>.csv` files of its series folders (later folders replace
earlier files of the same name), so a variant can swap one input, such as `tie_limits_<year>.csv`, by adding a folder. A
job whose `overlap_days` is above 0 (from its options, or else from simulation.json) also copies the `*_<year - 1>.csv`
and `*_<year + 1>.csv` files of the same folders, which the simulation reads for the overlap (`overlap_days` in
`docs/options.md`). Paths are relative to the data root: a checkout of this repository on a cluster, its copy on S3, or
another repository that holds its own `runs/` and series folders (set `DATA_ROOT` to that repository and, on a site that
runs jobs without the container, `CODE_ROOT` to a checkout of this one). Series folders that are not in git have to be
made on the cluster or copied there.

Before it writes the manifest, `manifest.py` checks every job with `scripts/check_inputs.jl`, in one Julia process.
For each job it checks the options, merged as `job.py` merges them, and looks for every input file the job would read
among the files that `job.py` would stage from the data root (`--data-root`, default the current folder). If any job
fails, `manifest.py` prints each failing job's error or missing files and writes no manifest. The check needs Julia
(`JULIA_CMD`, default `julia`) and a local data root; with an `s3://` data root, `manifest.py` skips it and says so.
`--no-check` skips it in any case, for example on a login node without Julia.

## Results

Each job writes to `<RESULTS_ROOT>/<batch>/<run>/<variant>/<climate>/<year>/`, where `<batch>` is the spec's `name`
(for example `current_policy`), with the files of `docs/outputs.md` and these:

- `zonal.nc`: the hourly results by zone (`docs/outputs.md`), in every job.
- `results.nc`, only for a job whose options set `results_detail` to `"full"`: PowerSimulations' tables (variables,
  auxiliary variables, parameters, duals and expressions) as ACORN writes them (`docs/outputs.md`), one
  zlib-compressed, lossless (time × component) array per table. Packed from 738 MB of CSV, a full year of a 2040
  portfolio (about 240 generating and storage units) took 37 MB, and 18 MB with `PACK_FLOAT32=1`, which keeps about 7
  significant digits. `batch/pack_results.py` also packs the CSV tables of results written before results schema
  version 2.
- ACORN's own outputs as CSV (`unserved_*`, `ties`, `interfaces`, `curtailment_*`, `co2_*`, `zone_flows`, ...),
  gzipped above 5 MB, with `optimizer_stats.csv`, `timing.json` and `status.json`: 16 MB for the same year.
- `job.json` (the manifest row, site, host, solver, image, where each series file came from, timings, Julia's peak
  memory as `julia_peak_memory_gb`, the scratch folder as `scratch` with its file system's free space at the start as
  `scratch_free_gb`, and the size of the inputs staged there as `inputs_gb`; with `overlap_days`,
  `overlap_years_found` lists the neighboring years that had series files) and `log.txt.gz`.
- either `DONE` (written last, with the objective, unserved energy, Julia's peak memory and the simulation's staging
  folder at its largest) or `FAILED`: Julia's exit code, run status and peak memory, then the last 40 log lines, when
  the simulation fails; the Python error when staging or packing fails; or `Terminated` when the scheduler stops the
  job (time limit, `scancel`, Spot reclaim). A job killed outright for exceeding its memory leaves neither, and
  `collect.py` counts it as not finished. Its scratch folder also stays behind, in `SCRATCH` (`/dev/shm` with
  `sites/slurm-singularity.env`, otherwise `$TMPDIR` or the node's `/tmp`); in memory, the folder holds that memory
  until it is deleted.

```python
import xarray as xr
ds = xr.open_dataset("zonal.nc")
ds["generation_mw"].sel(zone="J").to_pandas()                    # time x type
ds = xr.open_dataset("results.nc")                               # results_detail "full"
ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()        # time x component
```

A job whose `DONE` exists is skipped, so after failures you can resubmit the whole manifest, or, once the batch has
finished, only the indices `collect.py` prints:

```
python batch/collect.py --manifest <manifest.csv> --results <RESULTS_ROOT> --table summary.csv
```

## Solver

`solver = "site"` uses the site's `SOLVER_DEFAULT`: Gurobi in `sites/slurm-singularity.env`, HiGHS in the other sites
and in the AWS job definition. A spec, run or variant can set `"highs"` or `"gurobi"` instead.

- `sites/slurm-singularity.env` loads Gurobi as a module (`gurobi/13.0.0`), whose license has to allow as many
  sessions at once as the batch runs jobs. The image's Gurobi is 13.0.2, the same major version.
- `sites/slurm-apptainer.env`: no Gurobi license is assumed.
- AWS: Gurobi's free academic WLS license allows two sessions at once, which rules it out for large arrays.

HiGHS needs no license, so a HiGHS batch can run as many jobs at once as THROTTLE and the fair-use limit allow.
`examples/solver_timing.toml` runs one year with each solver to compare their run times.

## The image

`.github/workflows/batch-image.yml` builds the image when a `batch-image-*` tag is pushed or when run by hand from the
Actions tab, and pushes `ghcr.io/ny-energy-transition/sienna_ny-batch:<commit>` and `:latest` (NY-Energy-Transition
in lower case, because image names can't contain capitals). Make the package public in its GitHub settings so
clusters and AWS can pull it without credentials. On a cluster, convert it once, to the file that `SIF` names in the
site file:

```
module load singularity/3.7.1        # or the Apptainer module, with apptainer in place of singularity below
singularity build <SIF> docker://ghcr.io/ny-energy-transition/sienna_ny-batch:<commit>
```

## SLURM clusters

A site file in `sites/` holds the modules to load, the container runtime, the partition, CPUs and memory per job, the
throttle, the image and the data, results and log folders. The environment can override any of its values.
`sites/slurm-singularity.env` runs the image with Singularity and Gurobi; `sites/slurm-apptainer.env` runs it
with Apptainer and HiGHS, and has no default partition. From the data root:

```
batch/slurm/submit.sh slurm-singularity batch/examples/test_run.csv
batch/slurm/submit.sh slurm-singularity batch/examples/test_run.csv --array=1      # one job again
PARTITION=<partition> batch/slurm/submit.sh slurm-apptainer batch/examples/test_run.csv
```

A job asks for 8 GB and 8 hours. With full-load dispatch, price duals and the 7-day overlap, a full year peaked at 3.9
to 4.5 GB with the neighbors as Sources and 4.3 to 5.2 GB with them as nodes (December 2026). With `SCRATCH` in
memory, add the job's scratch folder at its largest, `inputs_gb` in `job.json` plus `staging_gb` in `timing.json`.
`sites/slurm-singularity.env` puts `SCRATCH` in memory, in `/dev/shm`: in a test of 72 full years on one node with
Gurobi (December 2026), writing the results there rather than to the node's disk cut a year from 50-68 minutes to
18-35, with the same objectives, and the jobs peaked at up to 5.8 GB with their scratch folders.
`sites/slurm-singularity.env` asks for 2 CPUs, one physical core where SLURM counts each core as two CPUs; set
`CPUS_PER_TASK=1` where it counts cores. THROTTLE (30 by default) caps the jobs that run at once; check the cluster's
fair-use rules before raising it.

Jobs work in node-local scratch (`SCRATCH`), using about 0.8 GB each, and copy about 53 MB to `RESULTS_ROOT` at the
end. On a laptop, without the image, a one-day job took 6.6 minutes, 1.2 of them in the simulation step; the rest
(loading packages, compiling, building the model, packing) is overhead that every job repeats.

To run without the image, set `CONTAINER_RUNTIME=none` in the environment or in the site file; jobs then use your own
Julia 1.12 (from juliaup) and uv on the cluster.

### Starting a batch

Where the data, the Julia packages and the runs' inputs are on one shared file server, hundreds of jobs that start at
once can saturate it and stall the jobs while they load their modules. To keep a batch from stalling the file
server:

1. Don't start a batch while other jobs are reading heavily from the file server. Pass `submit.sh` a dependency
   instead, so that the batch's first array waits until those jobs have ended:

   ```
   batch/slurm/submit.sh slurm-singularity manifest.csv --dependency=afterany:<job id>
   ```

2. Leave the stagger on. Each of an array's first THROTTLE tasks waits *i* × STAGGER seconds before loading its
   modules, where *i* is its task number; STAGGER is 2 by default. With THROTTLE = 380 the first wave starts over
   about 13 minutes, and with THROTTLE = 30 over about a minute. Later tasks start as earlier ones finish. `STAGGER=0`
   turns the stagger off.

3. Check the first tasks a few minutes after they start:

   ```
   batch/slurm/status.sh slurm-singularity <array job id>
   ```

   It counts the tasks at each step `job.sbatch` logs (its start line, the stagger wait, `modules loaded in N s`,
   `job.py`'s `job <i>:` line, then `done` or `FAILED`) and lists those that have spent more than STALL minutes
   (default 5) in their startup. If the first tasks are stuck, cancel the array with `scancel <array job id>`. With
   THROTTLE = 380, the first tasks can be found stuck while most of the wave is still waiting, so cancelling then
   spares the file server the rest of the wave's startup.

## AWS

`aws/stack.yaml` (not yet deployed) creates a Spot compute environment that scales to zero (AMD m7a and r7a
instances, where a vCPU is a physical core), a queue and a job definition (1 vCPU and 6 GB per job, retried when Spot
reclaims an instance). A retried job starts its year again from the beginning. A full year took 74 minutes on a
laptop, and AWS advises against Spot for jobs of an hour or more; if reclaims are frequent, deploy with
`Pricing=EC2` (on-demand). Copy the inputs to the bucket, then submit:

```
aws s3 sync runs/ s3://<bucket>/data/runs/ --exclude "*/output/*"
aws s3 sync time_series/ s3://<bucket>/data/time_series/
batch/aws/submit.sh batch/examples/test_run.csv s3://<bucket>
python batch/collect.py --manifest batch/examples/test_run.csv --results s3://<bucket>/results
```

## On a laptop

To run one job on a laptop without a container (needs uv and juliaup's Julia 1.12), use `sites/local.env`:

```
SITE_NAME=local BATCH_DIR=$PWD/batch MANIFEST=<manifest.csv> SLURM_ARRAY_TASK_ID=0 bash batch/slurm/job.sbatch
```
