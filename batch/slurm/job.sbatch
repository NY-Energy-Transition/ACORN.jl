#!/bin/bash
# One SLURM array task: run manifest row SLURM_ARRAY_TASK_ID + OFFSET with batch/job.py, inside the batch image
# (Singularity or Apptainer) or, with CONTAINER_RUNTIME=none, with a Julia 1.12 and uv installed outside the image.
# Submitted by batch/slurm/submit.sh, which passes BATCH_DIR, SITE_NAME, MANIFEST and OFFSET.
#
# The log shows which step a task has reached: its start line, printed before it reads the shared file server; a
# "waiting N s" line if it is staggered; "modules loaded in N s"; job.py's "job <i>:" line, once Python is running;
# then job.py's "done" or "FAILED" line. batch/slurm/status.sh counts the tasks at each step.
set -euo pipefail
stamp() { date '+%Y-%m-%dT%H:%M:%S'; }
echo "$(stamp) $SITE_NAME task $SLURM_ARRAY_TASK_ID (offset ${OFFSET:-0}) on $(hostname)"
# shellcheck source=/dev/null
source "$BATCH_DIR/sites/$SITE_NAME.env"

# Stagger the first wave: task i < THROTTLE waits i * STAGGER seconds before loading its modules, so the first
# THROTTLE tasks don't all read from the shared file server at once. Later tasks start as earlier ones finish. An array
# that submit.sh queues from a whole manifest numbers its tasks from 0; with --array the task numbers are manifest
# rows, and only rows below THROTTLE wait.
if [ "${STAGGER:-0}" -gt 0 ] && [ "$SLURM_ARRAY_TASK_ID" -lt "${THROTTLE:-0}" ]; then
    wait_s=$(( SLURM_ARRAY_TASK_ID * STAGGER ))
    echo "$(stamp) waiting $wait_s s (stagger)"
    sleep "$wait_s"
fi
start=$SECONDS
for m in ${MODULES:-}; do module load "$m"; done
echo "$(stamp) modules loaded in $(( SECONDS - start )) s"
export SITE DATA_ROOT RESULTS_ROOT SCRATCH SOLVER_DEFAULT SOLVER_THREADS
export PACK_FLOAT32="${PACK_FLOAT32:-0}"
export PYTHONUNBUFFERED=1   # Python block-buffers output to a file; unbuffered, job.py's lines reach the log at once
ARGS=(--manifest "$MANIFEST" --index "$SLURM_ARRAY_TASK_ID" --offset "${OFFSET:-0}")

case "$CONTAINER_RUNTIME" in
    none)
        export CODE_ROOT="${CODE_ROOT:-$DATA_ROOT}" JULIA_CMD="${JULIA_CMD:-julia}"
        exec uv run --script "$BATCH_DIR/job.py" "${ARGS[@]}"
        ;;
    singularity|apptainer)
        BINDS="$DATA_ROOT,$(dirname "$MANIFEST"),$SCRATCH"
        case "$RESULTS_ROOT" in
            s3://*) ;;
            *) mkdir -p "$RESULTS_ROOT"; BINDS="$BINDS,$RESULTS_ROOT" ;;
        esac
        # Gurobi's license (the gurobi module sets GRB_LICENSE_FILE); the container's Gurobi 13 binaries use it
        if [ -n "${GRB_LICENSE_FILE:-}" ]; then BINDS="$BINDS,$(dirname "$GRB_LICENSE_FILE")"; fi
        # --cleanenv keeps the host's modules (LD_LIBRARY_PATH and so on) out; pass only what job.py and Gurobi read
        for v in SITE DATA_ROOT RESULTS_ROOT SCRATCH SOLVER_DEFAULT SOLVER_THREADS PACK_FLOAT32 PYTHONUNBUFFERED \
                 GRB_LICENSE_FILE; do
            if [ -n "${!v:-}" ]; then export "SINGULARITYENV_$v=${!v}" "APPTAINERENV_$v=${!v}"; fi
        done
        exec "$CONTAINER_RUNTIME" exec --cleanenv --bind "$BINDS" "$SIF" \
            python3 /opt/sienna_ny/batch/job.py "${ARGS[@]}"
        ;;
    *)
        echo "unknown CONTAINER_RUNTIME $CONTAINER_RUNTIME"; exit 1
        ;;
esac
