#!/usr/bin/env bash
# Which step the tasks of one or more batch arrays have reached, from squeue and the logs submit.sh writes.
#
# Usage: batch/slurm/status.sh <site> <array job id> [<array job id> ...]
#   batch/slurm/status.sh slurm-singularity 1518904
#
# For each array it prints how many of its tasks are in the queue in each state, and how many of its logs end at each
# of the steps job.sbatch lists, or show a time or memory limit, a cancellation or no start line. It then lists the
# tasks that have spent more than STALL minutes (default 5) in their startup: past their stagger wait without
# "modules loaded", or past "modules loaded" without job.py's "job" line. batch/README.md, "Starting a batch", says
# when to run it.
set -euo pipefail
[ $# -ge 2 ] || { sed -n 2,11p "$0"; exit 1; }
BATCH_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=/dev/null
source "$BATCH_DIR/sites/$1.env"
shift
STALL=${STALL:-5}

for id in "$@"; do
    echo "== array $id"
    queue=$(squeue -h -r -j "$id" -o "%T" 2>/dev/null | sort | uniq -c |
            awk '{printf "%s%s %s", sep, $1, tolower($2); sep = ", "}' || true)
    echo "queue: ${queue:-empty (finished or cancelled)}"
    shopt -s nullglob
    logs=("$LOG_DIR"/*_"$id"_*.out)
    shopt -u nullglob
    if [ ${#logs[@]} -eq 0 ]; then
        echo "logs: none yet in $LOG_DIR"
        continue
    fi
    awk -v now="$(date '+%Y-%m-%dT%H:%M:%S')" -v stall=$(( STALL * 60 )) -v files=${#logs[@]} '
        # Seconds since 1970-01-01 00:00 for a local time stamp YYYY-MM-DDTHH:MM:SS, by Howard Hinnant'"'"'s
        # days_from_civil (howardhinnant.github.io/date_algorithms.html). The jobs'"'"' stamps and the current time are
        # both local, so their difference is right except across a daylight-saving change.
        function secs(s,    y, m, d, era, yoe, doy, days) {
            y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
            y -= (m <= 2); era = int(y / 400); yoe = y - era * 400
            doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
            days = era * 146097 + yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy - 719468
            return days * 86400 + substr(s, 12, 2) * 3600 + substr(s, 15, 2) * 60 + substr(s, 18, 2)
        }
        BEGIN { now = secs(now) }
        FNR == 1 {
            f = FILENAME; t = f; sub(/^.*_/, "", t); sub(/\.out$/, "", t)
            task[f] = t + 0
        }
        / task [0-9]+ \(offset [0-9]+\) on / { t0[f] = secs($1); host[f] = $NF; step[f] = "started" }
        / waiting [0-9]+ s \(stagger\)$/ { wait[f] = $3 + 0 }
        / modules loaded in [0-9]+ s$/ { t1[f] = secs($1); step[f] = "modules loaded" }
        /^job [0-9]+: / { step[f] = "running" }
        /^  done in |^  DONE exists; skipping/ { step[f] = "done" }
        /^  FAILED/ { step[f] = "failed" }
        /DUE TO TIME LIMIT|oom[-_]kill|Out Of Memory/ { step[f] = "killed" }
        /CANCELLED AT/ && !/DUE TO TIME LIMIT/ { step[f] = "cancelled" }
        END {
            for (f in step) {
                logs++; count[step[f]]++
                if (task[f] > last) last = task[f]
                if (step[f] == "started" && now - t0[f] - wait[f] > stall)
                    stuck[task[f]] = sprintf("task %d (%s): no \"modules loaded\" %d min after its stagger wait",
                                             task[f], host[f], (now - t0[f] - wait[f]) / 60)
                if (step[f] == "modules loaded" && now - t1[f] > stall)
                    stuck[task[f]] = sprintf("task %d (%s): no \"job\" line %d min after loading modules",
                                             task[f], host[f], (now - t1[f]) / 60)
            }
            # Logs that are empty, or hold none of the lines above, belong to tasks that never printed a start line
            count["no start line"] = files - logs; logs = files
            split("no start line,started,modules loaded,running,done,failed,killed,cancelled", order, ",")
            line = ""
            for (i = 1; i in order; i++)
                if (count[order[i]]) line = line (line == "" ? "" : ", ") count[order[i]] " " order[i]
            printf "logs: %d (%s)\n", logs, line
            for (i = 0; i <= last; i++) if (i in stuck) n++
            if (n) printf "stuck: %d\n", n
            shown = 0
            for (i = 0; i <= last && shown < 20; i++) if (i in stuck) { print "  " stuck[i]; shown++ }
            if (n > 20) printf "  and %d more\n", n - 20
        }' "${logs[@]}"
done
