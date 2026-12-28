#!/bin/bash
set -eEuo pipefail

ENV_FILE="$HOME/nas-backup/backup.env"
LOG_DIR="/var/log/nas-backup"
LOG_FILE="${LOG_DIR}/$(date +%F_%H%M%S).log"
LOG_RETENTION_DAYS=90
LOCK_FILE="/var/lock/nas-backup.lock"
VERSION_RETENTION_DAYS=90
CONN_MAX_ATTEMPTS=60
CONN_WAIT_INTERVAL=10
CONN_INITIAL_SLEEP=30
WARNINGS=()

SSH_OPTS=(
	-o BatchMode=yes
	-o ConnectTimeout=10
	-o ServerAliveInterval=30
	-o ServerAliveCountMax=20
)

# --- Logging: timestamp every line, append to log, also echo to stdout ---
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(ts '[%Y-%m-%d %H:%M:%S]' | tee -a "$LOG_FILE") 2>&1

log() {
	local level="$1"; shift
	local msg="$*"
	printf '[%s] %s\n' "$level" "$msg"
	if [[ "$level" == "WARN" ]]; then
		WARNINGS+=("$msg")
	fi
}

format_warnings() {
	if ((${#WARNINGS[@]} == 0)); then
		return 0
	fi
	printf '\nWarnings (%d):\n' "${#WARNINGS[@]}"
		printf -- '- %s\n' "${WARNINGS[@]}"
}

notify_failure() {
	trap - ERR
	local exit_code=$?
	local failed_cmd="${1:-unknown}"
	local msg="NAS backup FAILED (exit $exit_code): ${failed_cmd}"

	log ERROR "$msg"

	curl -fsS -m 10 --retry 3 --get \
		--data-urlencode "status=down" \
		--data-urlencode "msg=$msg" \
		--data-urlencode "ping=" \
		"$KUMA_PUSH_URL" \
		|| log WARN "kuma down push failed"

	exit "$exit_code"
}

check_required_vars_set() {
	: "${WG_INTERFACE:?}" \
		"${BACKUP_NAS_MAC:?}" \
		"${SRC_DIR:?}" \
		"${DST_DIR:?}" \
		"${VERSIONS_DIR:?}" \
		"${KUMA_PUSH_URL:?}" \
		"${NTFY_TOPIC_URL:?}" \
		"${BACKUP_NAS_SSH_ALIAS:?}" \
		"${RPI_SSH_ALIAS:?}"
}

load_config() {
	if [[ ! -f "$ENV_FILE" ]]; then
		log ERROR "Missing env file: $ENV_FILE"
		# KUMA_PUSH_URL unknown so no status down push
		exit 1
	fi

	source "$ENV_FILE"
	check_required_vars_set
}

acquire_lock() {
	log INFO "acquiring lock file"
	exec 9>"$LOCK_FILE"
	if ! flock -n 9; then
		log WARN "Another backup is already running; exiting"
		exit 0
	fi
}

prune_old_logs() {
	log INFO "Pruning logs older than ${LOG_RETENTION_DAYS} days"
	local pruned
	if ! pruned=$(find "$LOG_DIR" -maxdepth 1 -type f -name '*.log' -mtime +"$LOG_RETENTION_DAYS" -print -delete 2>&1); then
		log WARN "log prune failed: $(printf '%s' "$pruned" | tr '\n' ' ')"
		return
	fi
	if [[ -n "$pruned" ]]; then
		log INFO "Pruned logs: $(printf '%s' "$pruned" | tr '\n' ' ')"
	fi
}

shutdown_backup_nas() {
	log INFO "Shutting down $BACKUP_NAS_SSH_ALIAS"
	ssh "${SSH_OPTS[@]}" "$BACKUP_NAS_SSH_ALIAS" "sudo -n /sbin/shutdown -h now" \
		|| log WARN "shutdown command returned non-zero (expected when connection drops)"
}

cleanup() {
	shutdown_backup_nas

	if wg show "$WG_INTERFACE" >/dev/null 2>&1; then
		log INFO "Bringing WireGuard down: $WG_INTERFACE"
		wg-quick down "$WG_INTERFACE" || log WARN "wg-quick down failed"
	fi
}

set_traps() {
	trap 'notify_failure "$BASH_COMMAND"' ERR
	trap cleanup EXIT
}

connect_vpn() {
	if wg show "$WG_INTERFACE" >/dev/null 2>&1; then
		log INFO "WireGuard already up: $WG_INTERFACE"
		return 0
	fi

	log INFO "Bringing WireGuard up: $WG_INTERFACE"
	wg-quick up "$WG_INTERFACE"
}

send_wol() {
	log INFO "Sending WOL to $BACKUP_NAS_MAC via $RPI_SSH_ALIAS"
	ssh "${SSH_OPTS[@]}" "$RPI_SSH_ALIAS" "wakeonlan $BACKUP_NAS_MAC"
}

wait_for_backup_nas() {
	log INFO "Waiting ${CONN_INITIAL_SLEEP}s for $BACKUP_NAS_SSH_ALIAS to boot..."
	sleep "$CONN_INITIAL_SLEEP"

	local attempt=0
	until ssh "${SSH_OPTS[@]}" "$BACKUP_NAS_SSH_ALIAS" "test -d '$DST_DIR'" 2>/dev/null; do
		attempt=$((attempt + 1))
		if ((attempt >= CONN_MAX_ATTEMPTS)); then
			log ERROR "$BACKUP_NAS_SSH_ALIAS not ready after $((CONN_MAX_ATTEMPTS * CONN_WAIT_INTERVAL))s"
			return 1
		fi
		sleep "$CONN_WAIT_INTERVAL"
	done
	log INFO "$BACKUP_NAS_SSH_ALIAS ready (attempt $attempt)"
}

backup() {
	local TODAY="$(date +%F)"
	log INFO "rsync: $SRC_DIR/ -> $BACKUP_NAS_SSH_ALIAS:$DST_DIR/ (backup-dir $VERSIONS_DIR/$TODAY)"

	rsync -aAXH --numeric-ids --partial --delete-after \
		--backup --backup-dir="$VERSIONS_DIR/$TODAY" \
		--info=stats2 \
		-e "ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=20" \
		"$SRC_DIR/" \
		"$BACKUP_NAS_SSH_ALIAS:$DST_DIR/"

	log INFO "rsync complete"
}

prune_old_version_dirs() {
	log INFO "Pruning version dirs older than ${VERSION_RETENTION_DAYS} days in $VERSIONS_DIR"
	local pruned
	if ! pruned=$(ssh "${SSH_OPTS[@]}" "$BACKUP_NAS_SSH_ALIAS" \
		"find '$VERSIONS_DIR' -mindepth 1 -maxdepth 1 -type d -mtime +${VERSION_RETENTION_DAYS} -print -exec rm -rf {} +" 2>&1); then
	log WARN "version prune failed: $(printf '%s' "$pruned" | tr '\n' ' ')"
	return
	fi
	if [[ -n "$pruned" ]]; then
		log INFO "Pruned version dirs: $(printf '%s' "$pruned" | tr '\n' ' ')"
	fi
}

ping_kuma_up() {
	curl -fsS -m 10 --retry 3 --get \
		--data-urlencode "status=up" \
		--data-urlencode "msg=backup OK $(date -Iseconds)" \
		--data-urlencode "ping=" \
		"$KUMA_PUSH_URL" \
		|| log WARN "kuma up push failed"
}

publish_ntfy_ok() {
	local notify_title notify_tags notify_body

	if ((${#WARNINGS[@]} > 0)); then
		notify_title="NAS backup OK (with ${#WARNINGS[@]} warning(s))"
			notify_tags="warning"
		else
			notify_title="NAS backup OK"
			notify_tags="white_check_mark"
	fi

	notify_body="NAS backup OK: $(date -Iseconds)$(format_warnings)"

	curl -fsS -m 10 --retry 3 \
		-H "Title: $notify_title" \
		-H "Priority: default" \
		-H "Tags: $notify_tags" \
		-d "$notify_body" \
		"${NTFY_TOPIC_URL}" \
		|| log WARN "ntfy OK publish failed"
}

notify_success() {
	log INFO "sending success notifications"
	ping_kuma_up
	publish_ntfy_ok
}

init() {
	load_config
	set_traps
	acquire_lock
}

main() {
	log INFO "Starting backup"	
	init
	prune_old_logs
	connect_vpn
	send_wol
	wait_for_backup_nas
	backup
	prune_old_version_dirs
	notify_success
	log INFO "Backup complete"
}

main
