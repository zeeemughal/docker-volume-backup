#!/bin/bash
# docker-volume-backup v2 — scheduled restic backups of mounted folders, with optional
# stop/start of containers around the backup for consistency.
#
# Commands (container entrypoint argument):
#   (none) | scheduler       validate, init repo, optional startup run, then run crond (default)
#   backup                   run one backup now
#   prune                    run `restic forget $RESTIC_FORGET_ARGS` now
#   check                    run `restic check $RESTIC_CHECK_ARGS` now
#   snapshots                list snapshots
#   restore [ID] [TARGET]    restore snapshot ID (default latest) to TARGET (default /)
#   restic ARGS...           run any restic command with the container's config
#
# Environment — all v1 variables keep working:
#   RESTIC_REPOSITORY, RESTIC_PASSWORD   required
#   BACKUP_CRON, PRUNE_CRON, CHECK_CRON  standard 5-field cron (ranges, lists, steps work)
#   RESTIC_JOB_ARGS                      extra args for `restic backup`
#   RESTIC_FORGET_ARGS                   e.g. "--prune --keep-last 5"
#   RESTIC_CHECK_ARGS                    e.g. "--read-data"
#   RESTIC_INIT_ARGS                     extra args for `restic init`
#   DOCKER_STOP_CONTAINERS               comma-separated containers stopped during backup
#   RUN_ON_STARTUP                       "true" = backup + prune + check once at start
#   TZ                                   timezone for schedules and logs
# New in v2:
#   BACKUP_PATHS                         space-separated paths (default /data/backup)
#   STOP_WAIT_SECONDS                    wait after stopping containers (default 10)
#   PRE_BACKUP_CMD / POST_BACKUP_CMD     shell commands run before / after the backup
#                                        (POST always runs; gets BACKUP_STATUS=<exit code>)
#   NOTIFY_URL                           webhook; receives a JSON {"text": ...} POST on failure
#   NOTIFY_ON_SUCCESS                    "true" = also notify on success
#   HOSTNAME_TAG                         restic --host value (default: container hostname)

set -uo pipefail

LOCK_FILE=/run/docker-volume-backup.lock
ENV_FILE=/run/docker-volume-backup.env
STATUS_DIR=/run/docker-volume-backup

# Jobs started by crond do not inherit the container environment; load the saved copy.
if [[ "${1:-scheduler}" != "scheduler" && -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$ENV_FILE"
fi

BACKUP_PATHS="${BACKUP_PATHS:-/data/backup}"
STOP_WAIT_SECONDS="${STOP_WAIT_SECONDS:-10}"
HOST_TAG="${HOSTNAME_TAG:-$(hostname)}"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S %Z') [$1] ${*:2}"; }

notify() {  # notify <ok|failed> <job> <message>
    local status=$1 job=$2 msg=$3
    [[ -z "${NOTIFY_URL:-}" ]] && return 0
    [[ "$status" == "ok" && "${NOTIFY_ON_SUCCESS:-false}" != "true" ]] && return 0
    local text="[$status] restic $job on $HOST_TAG ($RESTIC_REPOSITORY): $msg"
    text=${text//\\/\\\\}; text=${text//\"/\\\"}
    wget -q -T 15 -O /dev/null --header 'Content-Type: application/json' \
        --post-data "{\"text\":\"$text\"}" "$NOTIFY_URL" \
        || log WARN "notification to NOTIFY_URL failed"
}

require_env() {
    if [[ -z "${RESTIC_REPOSITORY:-}" || -z "${RESTIC_PASSWORD:-}" ]]; then
        log ERROR "RESTIC_REPOSITORY and RESTIC_PASSWORD must be set."
        exit 1
    fi
}

ensure_repo() {
    local err
    if err=$(restic cat config 2>&1 >/dev/null); then
        log INFO "Repository reachable."
        return 0
    fi
    # Only create a repository when restic says there is none. Any other error (wrong
    # password, expired token, network) must not lead to a new, empty repository.
    if ! grep -q 'Fatal: repository does not exist' <<< "$err"; then
        log ERROR "Repository not reachable (password, rclone token or network): $(tail -n 1 <<< "$err")"
        return 1
    fi
    log INFO "No repository at $RESTIC_REPOSITORY yet — running restic init."
    # shellcheck disable=SC2086
    if ! restic init ${RESTIC_INIT_ARGS:-}; then
        log ERROR "restic init failed — check RESTIC_REPOSITORY, password, rclone config and network."
        return 1
    fi
    log INFO "Repository initialized."
}

# ---- container stop/start (stopped containers are always started again) --------------
STOPPED_CONTAINERS=()

stop_containers() {
    [[ -z "${DOCKER_STOP_CONTAINERS:-}" ]] && return 0
    local c wanted
    IFS=',' read -ra wanted <<< "$DOCKER_STOP_CONTAINERS"
    for c in "${wanted[@]}"; do
        c="${c// /}"; [[ -z "$c" ]] && continue
        if [[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" == "true" ]]; then
            log INFO "Stopping container: $c"
            if docker stop "$c" >/dev/null; then
                STOPPED_CONTAINERS+=("$c")
            else
                log ERROR "Failed to stop $c"
                return 1
            fi
        else
            log WARN "Container $c is not running (or not found); leaving it as is."
        fi
    done
    if [[ ${#STOPPED_CONTAINERS[@]} -gt 0 ]]; then sleep "$STOP_WAIT_SECONDS"; fi
    return 0
}

start_containers() {
    local c rc=0
    for c in "${STOPPED_CONTAINERS[@]}"; do
        log INFO "Starting container: $c"
        docker start "$c" >/dev/null || { log ERROR "Failed to start $c"; rc=1; }
    done
    STOPPED_CONTAINERS=()
    return $rc
}

# ---- jobs -------------------------------------------------------------------------------
run_backup() {
    local rc=0 start brc took
    start=$(date +%s)
    log INFO "Backup started: paths=[$BACKUP_PATHS] host=$HOST_TAG"
    # Safety net: if the script is killed mid-backup, still start the containers.
    trap 'start_containers' EXIT

    if [[ -n "${PRE_BACKUP_CMD:-}" ]]; then
        log INFO "Running PRE_BACKUP_CMD"
        sh -c "$PRE_BACKUP_CMD" || { log ERROR "PRE_BACKUP_CMD failed; backup skipped."; rc=1; }
    fi

    # Create the repository if there is none yet; don't stop the app if it is unreachable.
    if [[ $rc -eq 0 ]] && ! ensure_repo; then
        log ERROR "Containers not stopped, backup skipped."
        rc=1
    fi

    if [[ $rc -eq 0 ]]; then
        stop_containers || rc=1
    fi

    if [[ $rc -eq 0 ]]; then
        # shellcheck disable=SC2086
        restic backup --host "$HOST_TAG" ${RESTIC_JOB_ARGS:-} $BACKUP_PATHS
        brc=$?
        if [[ $brc -eq 3 ]]; then
            log WARN "Snapshot saved, but some files could not be read (restic exit 3)."
            rc=3
        elif [[ $brc -ne 0 ]]; then
            log ERROR "restic backup failed (exit $brc)."
            rc=$brc
        fi
    fi

    if ! start_containers; then
        [[ $rc -eq 0 ]] && rc=1
    fi
    trap - EXIT

    if [[ -n "${POST_BACKUP_CMD:-}" ]]; then
        log INFO "Running POST_BACKUP_CMD (BACKUP_STATUS=$rc)"
        BACKUP_STATUS=$rc sh -c "$POST_BACKUP_CMD" || log WARN "POST_BACKUP_CMD failed."
    fi

    took=$(( $(date +%s) - start ))
    if [[ $rc -eq 0 ]]; then
        date +%s > "$STATUS_DIR/last_backup_ok"
        log INFO "Backup finished OK in ${took}s."
        notify ok backup "finished in ${took}s"
    else
        log ERROR "Backup FAILED (rc=$rc) after ${took}s."
        notify failed backup "rc=$rc after ${took}s - see container logs"
    fi
    return $rc
}

run_prune() {
    if [[ -z "${RESTIC_FORGET_ARGS:-}" ]]; then
        log WARN "RESTIC_FORGET_ARGS not set; nothing to prune."
        return 0
    fi
    log INFO "Prune: restic forget $RESTIC_FORGET_ARGS"
    local rc
    # shellcheck disable=SC2086
    restic forget $RESTIC_FORGET_ARGS; rc=$?
    if [[ $rc -eq 0 ]]; then
        log INFO "Prune finished OK."; notify ok prune "done"
    else
        log ERROR "Prune FAILED (rc=$rc)."; notify failed prune "rc=$rc"
    fi
    return $rc
}

run_check() {
    log INFO "Check: restic check ${RESTIC_CHECK_ARGS:-}"
    local rc
    # shellcheck disable=SC2086
    restic check ${RESTIC_CHECK_ARGS:-}; rc=$?
    if [[ $rc -eq 0 ]]; then
        log INFO "Check finished OK."; notify ok check "no errors"
    else
        log ERROR "Check FAILED (rc=$rc)."; notify failed check "rc=$rc"
    fi
    return $rc
}

# Run a job under a lock so backup / prune / check never overlap.
locked() {
    local job=$1; shift
    mkdir -p "$STATUS_DIR"
    exec 9>"$LOCK_FILE"
    if ! flock -w 7200 9; then
        log ERROR "$job skipped: another job is still running after 2h."
        notify failed "$job" "skipped: previous job still running"
        return 1
    fi
    # Remove stale repository locks left by a crashed run (restic only removes stale ones).
    restic unlock >/dev/null 2>&1 || true
    "$@"
}

# ---- scheduler --------------------------------------------------------------------------
write_crontab() {
    local tab=/etc/crontabs/root self job var cmd
    self=$(readlink -f "$0")
    mkdir -p /etc/crontabs
    : > "$tab"
    # Save the environment for cron jobs (crond starts them with an empty environment).
    ( umask 077; export -p | grep -E '^declare -x (RESTIC_|RCLONE_|AWS_|B2_|AZURE_|GOOGLE_|OS_|ST_|BACKUP_|PRUNE_|CHECK_|DOCKER_STOP|RUN_ON|STOP_WAIT|PRE_BACKUP|POST_BACKUP|NOTIFY_|HOSTNAME_TAG|TZ=|HOME=|PATH=)' > "$ENV_FILE" )
    for job in BACKUP:backup PRUNE:prune CHECK:check; do
        var="${job%%:*}_CRON"; cmd="${job##*:}"
        if [[ -n "${!var:-}" ]]; then
            if [[ $(awk '{print NF}' <<< "${!var}") -ne 5 ]]; then
                log ERROR "$var='${!var}' must have exactly 5 fields (minute hour day month weekday)."
                exit 1
            fi
            echo "${!var} $self $cmd > /proc/1/fd/1 2>&1" >> "$tab"
            log INFO "Scheduled $cmd at '${!var}' (TZ=${TZ:-UTC})"
        else
            log INFO "$var not set; $cmd not scheduled."
        fi
    done
}

main_scheduler() {
    require_env
    mkdir -p "$STATUS_DIR"
    log INFO "docker-volume-backup v2 starting (repo: $RESTIC_REPOSITORY)"
    ensure_repo || exit 1

    if [[ "${RUN_ON_STARTUP:-false}" == "true" ]]; then
        log INFO "RUN_ON_STARTUP=true: running jobs now."
        if [[ -n "${BACKUP_CRON:-}" ]]; then locked backup run_backup; fi
        if [[ -n "${PRUNE_CRON:-}" ]]; then locked prune run_prune; fi
        if [[ -n "${CHECK_CRON:-}" ]]; then locked check run_check; fi
        exec 9>&-
    fi

    write_crontab
    if [[ ! -s /etc/crontabs/root ]]; then
        log WARN "No schedules configured; idling. Use 'docker exec <container> /backup.sh backup' for manual runs."
        exec sleep infinity
    fi
    log INFO "Starting crond."
    exec crond -f -l 8 -c /etc/crontabs
}

# ---- entry ------------------------------------------------------------------------------
cmd="${1:-scheduler}"
case "$cmd" in
    scheduler) main_scheduler ;;
    backup)    require_env; locked backup run_backup ;;
    prune)     require_env; locked prune run_prune ;;
    check)     require_env; locked check run_check ;;
    snapshots) require_env; exec restic snapshots ;;
    restore)
        require_env
        snap="${2:-latest}"; target="${3:-/}"
        log INFO "Restoring snapshot $snap to $target"
        exec restic restore "$snap" --target "$target"
        ;;
    restic)    require_env; shift; exec restic "$@" ;;
    *) echo "Unknown command: $cmd (use: scheduler|backup|prune|check|snapshots|restore|restic)" >&2; exit 2 ;;
esac
