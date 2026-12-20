#!/bin/bash
set -eE

notify_failure() {
	local exit_code=$?
	local failed_cmd=$1

	echo "ERROR: Script failed (exit code: $exit_code)" >&2
	echo "Failed command: failed_cmd" >&2

	# TODO: email alert
	# mail -s "NAS Backup Failure" $EMAIL_RECIPIENT
}

trap 'notify_failure "$BASH_COMMAND"' ERR

wait_for_backup_nas() {
	until ssh -o ConnectTimeout=2 -o BatchMode=yes $BACKUP_NAS_SSH_HOST "test -d '$DST_DIR'" 2>/dev/null; do
		sleep 10
	done
}

ENV_FILE_PATH="./backup.env"
source "$ENV_FILE_PATH"

wg-quick up $WG_INTERFACE
ssh $RPI_SSH_HOST "wakeonlan $BACKUP_NAS_MAC"

timeout 600 bash -c wait_for_backup_nas || {echo "backup nas not ready after 10 minutes" >&2; exit 1; }

# TODO: rsync


# TODO: check if sudo prompts for password
ssh $BACKUP_NAS_SSH_HOST "sudo poweroff"

wg-quick down $WG_INTERFACE
