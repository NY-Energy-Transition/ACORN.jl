#!/usr/bin/env bash
# Submit a batch manifest as SLURM array jobs on a site described by batch/sites/<site>.env.
#
# Usage: batch/slurm/submit.sh <site> <manifest.csv> [--array=RANGES] [other sbatch options]
#   batch/slurm/submit.sh slurm-singularity batch/examples/test_run.csv
#   batch/slurm/submit.sh slurm-singularity manifest.csv --array=3,7-9  # resubmit jobs (ranges from batch/collect.py)
#   batch/slurm/submit.sh slurm-singularity manifest.csv --dependency=afterany:1234567  # once job 1234567 has ended
#
# Every task runs batch/slurm/job.sbatch on one manifest row; at most THROTTLE run at once. Manifests longer than
# CHUNK rows (default 1000, under SLURM's default MaxArraySize of 1001) are submitted as several arrays with an
# offset, each starting when the one before it has finished, so THROTTLE holds for the whole manifest. --array takes
# manifest row numbers and ranges, such as 3,7-9,1500: the rows of each chunk go in one array with that chunk's offset,
# and these arrays run one after another too. --dependency must be written with = (for example
# --dependency=afterany:<job id>); submit.sh gives it to the first array only, and each later array waits for the one
# before it. Check a batch's first tasks with batch/slurm/status.sh; batch/README.md, "Starting a batch", says when.
set -euo pipefail
[ $# -ge 2 ] || { sed -n 2,15p "$0"; exit 1; }
BATCH_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SITE_NAME="$1"
MANIFEST="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
shift 2
# shellcheck source=/dev/null
source "$BATCH_DIR/sites/$SITE_NAME.env"

ARRAY=""
DEPEND=""
EXTRA=()
for arg in "$@"; do
    case "$arg" in
        --array=*) ARRAY="${arg#--array=}" ;;
        --dependency=*) DEPEND="${arg#--dependency=}" ;;
        *) EXTRA+=("$arg") ;;
    esac
done
N=$(( $(wc -l < "$MANIFEST") - 1 ))
CHUNK=${CHUNK:-1000}
mkdir -p "$LOG_DIR"
NAME="sienna-$(basename "$MANIFEST" .csv)"

submit() {   # $1 array ranges, $2 offset, $3 SLURM dependency (or empty); prints the new job id
    sbatch --parsable --job-name="$NAME" --partition="$PARTITION" ${ACCOUNT:+--account="$ACCOUNT"} \
        --nodes=1 --ntasks=1 --cpus-per-task="$CPUS_PER_TASK" --mem="$MEM" --time="$TIME" \
        --array="$1%$THROTTLE" --output="$LOG_DIR/%x_%A_%a.out" ${3:+--dependency=$3} \
        --export=ALL,BATCH_DIR="$BATCH_DIR",SITE_NAME="$SITE_NAME",MANIFEST="$MANIFEST",OFFSET="$2" \
        ${EXTRA[@]+"${EXTRA[@]}"} "$BATCH_DIR/slurm/job.sbatch"
}

if [ -n "$ARRAY" ]; then
    # Each chunk's rows, relative to the chunk's first row, which is the array's offset (an indexed array keyed by
    # chunk, so that bash 3 runs it)
    ranges=()
    IFS=, read -r -a parts <<< "$ARRAY"
    for part in "${parts[@]}"; do
        if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            lo=${BASH_REMATCH[1]} hi=${BASH_REMATCH[2]}
        elif [[ "$part" =~ ^[0-9]+$ ]]; then
            lo=$part hi=$part
        else
            echo "submit.sh: --array takes row numbers and ranges, such as 3,7-9, not $part" >&2; exit 1
        fi
        (( lo <= hi && hi < N )) || { echo "submit.sh: --array=$part is outside rows 0-$(( N - 1 ))" >&2; exit 1; }
        while (( lo <= hi )); do
            c=$(( lo / CHUNK ))
            last=$(( (c + 1) * CHUNK - 1 < hi ? (c + 1) * CHUNK - 1 : hi ))
            r=$(( lo - c * CHUNK ))
            (( last > lo )) && r="$r-$(( last - c * CHUNK ))"
            ranges[c]="${ranges[c]:+${ranges[c]},}$r"
            lo=$(( last + 1 ))
        done
    done
    dep="$DEPEND"
    for c in "${!ranges[@]}"; do
        prev=$(submit "${ranges[c]}" "$(( c * CHUNK ))" "$dep")
        dep="afterany:$prev"
        echo "job $prev: rows ${ranges[c]} counted from row $(( c * CHUNK ))"
    done
else
    dep="$DEPEND"
    for (( start = 0; start < N; start += CHUNK )); do
        end=$(( start + CHUNK < N ? start + CHUNK : N ))
        prev=$(submit "0-$(( end - start - 1 ))" "$start" "$dep")
        dep="afterany:$prev"
        echo "job $prev: rows $start-$(( end - 1 ))"
    done
fi
echo "submitted $NAME on $SITE_NAME: ${ARRAY:-$N jobs}, at most $THROTTLE at once; logs in $LOG_DIR"
