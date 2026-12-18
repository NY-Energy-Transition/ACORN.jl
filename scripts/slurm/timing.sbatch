#!/bin/bash
# Timing with Gurobi for one full year (1983, historical) of two cases:
#   base: upstream sienna_ny's model (none of this fork's options set);
#   new:  dynamic ratings, hourly tie limits, hard internal interfaces, zonal shedding, interface_penalty 5000 $/MWh.
#
# Inputs for the new case, in time_series/historical/:
#   interface_ratings_1983.csv, line_ratings_1983.csv   from scripts/slurm/ratings_tgw.sbatch
#                         (--array=83 historical <TGW directory>)
#   tie_limits_1983.csv   hourly import and export caps per Source (MW columns <Source>_import, <Source>_export),
#                         made outside this repository (the runs that use it set "tie_limits": "hourly")
#
# Submit from the repository root on a SLURM cluster (logs/ must exist):
#   mkdir -p logs
#   sbatch --array=0-1 scripts/slurm/timing.sbatch          # 0: base, 1: new
#
# Each task writes runs/timing_<case>/output/historical/1983/, including timing.json (build and execute wall time,
# total solve time) and optimizer_stats.csv (per-step solve time and MIP gap).
# Environment: SOURCE_RUN (run whose config/ and simulation.json to start from; default test_run), GUROBI_MODULE
# (default gurobi/13.0.0; the job loads it for GRB_LICENSE_FILE, which points to the Gurobi license file).
# Needs Julia 1.12 (the Manifest was resolved with 1.12.6) and Gurobi.
#SBATCH --job-name=sienna-timing
#SBATCH --partition=normal
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8
#SBATCH --mem=48G
#SBATCH --time=48:00:00
#SBATCH --output=logs/%x_%A_%a.out
set -euo pipefail
GUROBI_MODULE="${GUROBI_MODULE:-gurobi/13.0.0}"
set +u                     # off while module runs, in case its shell code reads unset variables
module load "$GUROBI_MODULE"
set -u
: "${GRB_LICENSE_FILE:?module load $GUROBI_MODULE did not set GRB_LICENSE_FILE}"
# A gcc 9.3 module, where one is loaded, puts an old libgfortran on LD_LIBRARY_PATH, which Julia's HDF5 library
# cannot use ("GFORTRAN_10 not found"). Julia brings its own compiler libraries and Gurobi.jl its own Gurobi library, so
# Julia needs nothing from it; GRB_LICENSE_FILE is all it takes from the Gurobi module.
unset LD_LIBRARY_PATH

CASES=(base new)
CASE="${CASES[${SLURM_ARRAY_TASK_ID:?submit as an array job: --array=0-1}]}"
SOURCE_RUN="${SOURCE_RUN:-test_run}"
THREADS=$(( ${SLURM_CPUS_PER_TASK:-2} / 2 ))   # one per physical core, where SLURM counts each core as two CPUs

export PROJECT_DIR="$PWD"
export RUN_NAME="timing_${CASE}"
export CLIMATE_SCENARIO=historical
export TIMESERIES_DIR="$PROJECT_DIR/time_series/$CLIMATE_SCENARIO"
export RUN_DIR="$PROJECT_DIR/runs/$RUN_NAME"
export OUTPUT_DIR="$RUN_DIR/output/$CLIMATE_SCENARIO"
export JULIA_PROJECT="$PROJECT_DIR"
export JULIA_NUM_THREADS=1

mkdir -p "$OUTPUT_DIR"
ln -sfn "$PROJECT_DIR/runs/$SOURCE_RUN/config" "$RUN_DIR/config"

case "$CASE" in
    base) OPTIONS='{}' ;;
    new)  OPTIONS='{"transmission_ratings": "dynamic", "tie_limits": "hourly", "internal_interface_slack": false,
                    "zonal_shedding": true, "interface_penalty": 5000}' ;;
esac
# The source run's simulation.json with the case's options, 1983, Gurobi and the thread count (later keys win).
# Julia writes it, since the compute nodes have no jq.
julia -e 'using JSON
          cfg = merge(JSON.parsefile(ARGS[1]), JSON.parse(ARGS[2]),
                      Dict("sim_years" => 1983, "solver" => "gurobi", "threads" => parse(Int, ARGS[3])))
          open(io -> JSON.print(io, cfg, 4), ARGS[4], "w")' \
    "$PROJECT_DIR/runs/$SOURCE_RUN/simulation.json" "$OPTIONS" "$THREADS" "$RUN_DIR/simulation.json"

echo "case $CASE, $THREADS solver threads, config:"
cat "$RUN_DIR/simulation.json"
julia "$PROJECT_DIR/src/FULL_SIMULATION.jl" "$RUN_DIR/simulation.json" 1983
