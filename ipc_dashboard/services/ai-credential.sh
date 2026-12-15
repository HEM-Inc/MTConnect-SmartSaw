#!/bin/bash

############################################################
# IPC Dashboard: decrypt the Agent Chat key-storage credential
#
# Installed by dashService.sh as
# /usr/local/lib/ipc-dashboard/ai-credential.sh (0755 root),
# with the service user and credential path filled in.
# ipc-dashboard.service runs it as root before the dashboard
# starts (ExecStartPre=-+...).
#
# The data key comes from the systemd-creds credential, or,
# where dashService.sh fell back to it (Ubuntu before 24.04,
# or systemd-creds failed), from a root-only key file.
#
# Success: /run/ipc-dashboard/ai.key, the 32-byte data key,
#          owned by the service user, mode 0400.
# Failure: no ai.key, and /run/ipc-dashboard/ai.error (0444)
#          containing "decrypt-failed", e.g. after a BIOS
#          reset or firmware update cleared the TPM.
#
# Always exits 0: the dashboard must start either way; only
# Agent Chat reports the problem.
#
# RUN_DIR belongs to the service user, who could swap a file
# there for a symlink between our steps. So every file is made,
# filled, chowned and chmodded in STAGE_DIR, which only root can
# write, and only then renamed into RUN_DIR (a rename replaces a
# symlink there; it never follows it).
############################################################

SERVICE_USER="IPC_SERVICE_USER"
CRED_NAME="ipc-dashboard-ai"
CRED_FILE="IPC_AI_CREDENTIAL"
ROOT_KEY="IPC_AI_ROOT_KEY"
KEY_SIZE=32

# systemd sets RUNTIME_DIRECTORY from RuntimeDirectory=ipc-dashboard.
RUN_DIR="${RUNTIME_DIRECTORY:-/run/ipc-dashboard}"
KEY_FILE="${RUN_DIR}/ai.key"
ERROR_FILE="${RUN_DIR}/ai.error"
# Root-only, beside RUN_DIR so the final rename stays on one filesystem.
STAGE_DIR="$(dirname "$RUN_DIR")/.ipc-dashboard-ai-stage"

umask 077

rm -rf "$STAGE_DIR"
install -d -m 0700 -o root -g root "$STAGE_DIR" || exit 0
trap 'rm -rf "$STAGE_DIR"' EXIT

report_failure() {

    local temp_error

    rm -f "$KEY_FILE"

    temp_error="$(mktemp "${STAGE_DIR}/ai.error.XXXXXX")" || exit 0
    printf '%s' "decrypt-failed" > "$temp_error"
    chmod 0444 "$temp_error"
    mv -fT "$temp_error" "$ERROR_FILE"

    echo "ai-credential: ${CRED_FILE} could not be decrypted; Agent Chat needs its key entered again." >&2
    exit 0
}

if [[ ! -d "$RUN_DIR" ]]; then
    install -d -m 0700 -o "$SERVICE_USER" "$RUN_DIR" || exit 0
fi

rm -f "$ERROR_FILE"

temp_key="$(mktemp "${STAGE_DIR}/ai.key.XXXXXX")" || report_failure

# The root-only file, when dashService.sh made one; otherwise the credential.
read_key() {
    if [[ -f "$ROOT_KEY" ]]; then
        cat "$ROOT_KEY"
    else
        systemd-creds decrypt --name="$CRED_NAME" "$CRED_FILE" - 2> /dev/null
    fi
}

if read_key > "$temp_key" \
    && [[ "$(stat -c %s "$temp_key")" -eq "$KEY_SIZE" ]] \
    && chown "$SERVICE_USER" "$temp_key" \
    && chmod 0400 "$temp_key" \
    && mv -fT "$temp_key" "$KEY_FILE"; then
    exit 0
fi

rm -f "$temp_key"
report_failure
