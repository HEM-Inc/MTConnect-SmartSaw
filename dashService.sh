#!/bin/bash

set -o pipefail

SERVICE_NAME="ipc-dashboard"
SERVICE_FILE="${SERVICE_NAME}.service"
SYSTEMD_PATH="/etc/systemd/system"

SMARTSAW_DIR="$(cd "$(dirname "$0")" && pwd)"

GITHUB_OWNER="HEM-Inc"
GITHUB_REPO="ipc-dashboard-release"

# Allows the IPC Dashboard backend to restart only this service.
SUDOERS_FILE="/etc/sudoers.d/ipc-dashboard-update"

# Agent Chat key storage. The dashboard encrypts the customer's AI key with
# a 32-byte data key that systemd decrypts and hands to the service as the
# credential below, decrypted at each start by ${AI_HELPER} into
# /run/ipc-dashboard/ai.key.
AI_CRED_NAME="ipc-dashboard-ai"
AI_CRED_DIR="/etc/credstore.encrypted"
AI_CRED_FILE="${AI_CRED_DIR}/${AI_CRED_NAME}.cred"
# Records which protection the credential was created with (tpm+disk|disk).
AI_PROTECTION_FILE="${AI_CRED_DIR}/${AI_CRED_NAME}.protection"
# Fallback where systemd-creds is missing (Ubuntu before 24.04) or can't
# create the credential: the 32-byte data key in a file only root can read.
AI_ROOT_DIR="/etc/ipc-dashboard"
AI_ROOT_KEY="${AI_ROOT_DIR}/ai-key"
# Root helper the unit runs before the dashboard (ExecStartPre=-+): decrypts
# the credential to /run/ipc-dashboard/ai.key, or writes ai.error.
AI_HELPER_DIR="/usr/local/lib/ipc-dashboard"
AI_HELPER="${AI_HELPER_DIR}/ai-credential.sh"
# TSS2 libraries systemd-creds loads to use the TPM (Ubuntu 24.04 names).
TPM_LIB_PACKAGES=(libtss2-esys-3.0.2-0t64 libtss2-rc0t64 libtss2-mu-4.0.1-0t64)

# Set by --reset-ai-credential.
RESET_AI_CREDENTIAL=0

# Set by setup_ai_credential: the protection of a usable credential
# (tpm+disk|disk), or empty when the unit must not load one.
AI_PROTECTION=""


############################################################
# Help
############################################################

Help() {
    echo "IPC Dashboard Service Manager"
    echo
    echo "Syntax:"
    echo "  sudo bash dashService.sh -I [version]"
    echo "  sudo bash dashService.sh -U [version]"
    echo "  sudo bash dashService.sh -S"
    echo "  sudo bash dashService.sh -T"
    echo "  sudo bash dashService.sh -R"
    echo "  sudo bash dashService.sh -U [version] --reset-ai-credential"
    echo
    echo "Options:"
    echo "  -I [version]  Install/update service and binary"
    echo "  -U [version]  Install/update and restart service"
    echo "  -S            Start service"
    echo "  -T            Stop service"
    echo "  -R            Restart service"
    echo "  -h            Show help"
    echo
    echo "  --reset-ai-credential"
    echo "                With -I or -U: replace the Agent Chat key-storage"
    echo "                credential. The AI key must be entered again in the"
    echo "                dashboard afterwards."
    echo
    echo "Examples:"
    echo "  sudo bash dashService.sh -I"
    echo "  sudo bash dashService.sh -I v1.1.10"
    echo "  sudo bash dashService.sh -U"
}


# Get IPC Dashboard service user
get_service_user() {

    local service_user
    local service_group

    # Use the user who executed sudo.
    if [[ -n "$SUDO_USER" && "$SUDO_USER" != "root" ]]; then
        service_user="$SUDO_USER"
        service_group="$(id -gn "$SUDO_USER")"
    else
        # Fall back to the owner of the SmartSaw directory.
        service_user="$(stat -c '%U' "$SMARTSAW_DIR")"
        service_group="$(stat -c '%G' "$SMARTSAW_DIR")"
    fi

    if [[ -z "$service_user" || "$service_user" == "root" ]]; then
        echo "ERROR: Could not determine IPC Dashboard service user."
        return 1
    fi

    echo "${service_user}:${service_group}"
}


############################################################
# Fail loudly if the resolved service user won't match who
# the systemd unit actually runs the service as.
#
# get_service_user() resolves whoever ran sudo (or the
# SmartSaw directory owner) so that ownership/restart rights
# land on the right account. But the unit file hardcodes a
# fixed User=/Group=. If those two disagree, ownership and
# restart rights get granted to the wrong account and the
# running service silently can't write its own binary or
# restart itself.
############################################################

check_service_identity_match() {

    local service_user="$1"
    local service_group="$2"
    local unit_file="$3"
    local expected_user
    local expected_group

    if [[ ! -f "$unit_file" ]]; then
        echo "ERROR: Service template not found:"
        echo "  $unit_file"
        return 1
    fi

    expected_user="$(sed -n 's/^User=//p' "$unit_file")"
    expected_group="$(sed -n 's/^Group=//p' "$unit_file")"

    if [[ "$service_user" != "$expected_user" || "$service_group" != "$expected_group" ]]; then
        echo "ERROR: Resolved service identity (${service_user}:${service_group}) does not match"
        echo "  the identity ${SERVICE_FILE} runs the service as (${expected_user}:${expected_group})."
        echo "  Ownership and restart rights would be granted to the wrong account."
        echo "  Log in as '${expected_user}' and re-run this installer from there."
        return 1
    fi

    return 0
}


############################################################
# Utility
############################################################

files_differ() {

    local src="$1"
    local dst="$2"

    # Destination does not exist.
    if [[ ! -f "$dst" ]]; then
        return 0
    fi

    # Files are identical.
    if cmp -s "$src" "$dst"; then
        return 1
    fi

    # Files are different.
    return 0
}


############################################################
# Set IPC Dashboard ownership
#
# Required so the FastAPI backend can download and replace
# the binary inside ipc_dashboard/bin.
############################################################

set_ipc_ownership() {

    local service_user="$1"
    local service_group="$2"
    local bin_dir="$3"

    if [[ ! -d "$bin_dir" ]]; then
        echo "ERROR: IPC Dashboard bin directory not found:"
        echo "  $bin_dir"
        return 1
    fi

    echo "Setting binary directory ownership..."

    if ! chown -R "${service_user}:${service_group}" "$bin_dir"; then
        echo "ERROR: Failed to set binary directory ownership."
        return 1
    fi

    echo "Binary directory ownership configured successfully."

    return 0
}


############################################################
# Configure restricted sudo permission
#
# Allows the backend user to run only:
#
#   sudo systemctl restart ipc-dashboard.service
#
# without requiring a password.
############################################################

setup_restart_permission() {

    local service_user="$1"
    local systemctl_path

    if [[ -z "$service_user" ]]; then
        echo "ERROR: Service user is empty."
        return 1
    fi

    systemctl_path="$(command -v systemctl)"

    if [[ -z "$systemctl_path" ]]; then
        echo "ERROR: systemctl not found."
        return 1
    fi

    echo "Configuring service restart permission for ${service_user}..."

    cat > "$SUDOERS_FILE" <<EOF
# IPC Dashboard backend may restart only its own service.
${service_user} ALL=(root) NOPASSWD: ${systemctl_path} restart ${SERVICE_NAME}.service
EOF

    chmod 440 "$SUDOERS_FILE"

    if ! visudo -cf "$SUDOERS_FILE"; then
        echo "ERROR: Invalid sudoers configuration."
        rm -f "$SUDOERS_FILE"
        return 1
    fi

    echo "Restricted restart permission configured successfully."
}


############################################################
# Download Binary
############################################################

download_binary() {

    local version="${1:-latest}"
    local bin_dir="$2"
    local ipc_binary="$3"
    local release_url
    local release_json
    local download_url
    local expected_digest
    local actual_digest
    local temp_binary

    # Require jq - install if not present
    if ! command -v jq &> /dev/null; then
        echo "jq not found, installing jq..."
        apt update --fix-missing && apt install -y jq --fix-missing
        apt clean
        if ! command -v jq &> /dev/null; then
            echo "ERROR: Failed to install jq."
            echo "Please install it manually: apt install jq on Ubuntu"
            return 1
        fi
    fi

    mkdir -p "$bin_dir"

    if [[ "$version" != "latest" ]]; then
        release_url="https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/releases/tags/${version}"
    else
        release_url="https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/releases/latest"
    fi

    if ! release_json="$(curl -fsSL "$release_url")"; then
        echo "ERROR: Release '${version}' does not exist."
        return 1
    fi

    download_url="$(echo "$release_json" | jq -r '.assets[] | select(.name == "ipc-dashboard") | .browser_download_url')"
    expected_digest="$(echo "$release_json" | jq -r '.assets[] | select(.name == "ipc-dashboard") | .digest')"

    if [[ -z "$download_url" ]]; then
        echo "ERROR: No 'ipc-dashboard' asset found for release '${version}'."
        return 1
    fi

    echo
    echo "Downloading IPC Dashboard ${version}..."
    echo "$download_url"
    echo

    # Download first to a temporary file.
    # Existing binary remains untouched if download or verification fails.
    temp_binary="$(mktemp "${bin_dir}/.ipc-dashboard.XXXXXX")"

    if ! curl -fL -o "$temp_binary" "$download_url"; then
        echo "ERROR: Failed to download binary."
        rm -f "$temp_binary"
        return 1
    fi

    if [[ -n "$expected_digest" && "$expected_digest" != "null" ]]; then
        actual_digest="sha256:$(sha256sum "$temp_binary" | awk '{print $1}')"

        if [[ "$actual_digest" != "$expected_digest" ]]; then
            echo "ERROR: Downloaded binary failed checksum verification."
            echo "  Expected: $expected_digest"
            echo "  Actual:   $actual_digest"
            rm -f "$temp_binary"
            return 1
        fi

        echo "Checksum verified."
    else
        echo "WARNING: No checksum published for this release; skipping verification."
    fi

    chmod +x "$temp_binary"

    # Replace the binary only after a successful, verified download.
    if ! mv -f "$temp_binary" "$ipc_binary"; then
        echo "ERROR: Failed to replace IPC Dashboard binary."
        rm -f "$temp_binary"
        return 1
    fi

    echo
    echo "IPC Dashboard ${version} installed successfully."
    echo "Binary: $ipc_binary"

    return 0
}


############################################################
# Add the service user to a supplementary group
#
# docker: lets the dashboard manage the SmartSaw containers.
# adm:    lets the dashboard read the journal and /var/log
#         without sudo (Agent Chat and the log pages).
#
# Group changes apply to the service at its next restart.
############################################################

ensure_user_in_group() {

    local user="$1"
    local group="$2"

    if grep -qw "$group" <<< "$(id -nG "$user")"; then
        echo "User already in ${group} group."
        return 0
    fi

    echo "Adding ${user} to ${group} group..."

    if ! usermod -aG "$group" "$user"; then
        echo "ERROR: Failed to add ${user} to ${group} group."
        return 1
    fi

    echo "${group} group added; it applies at the next IPC Dashboard restart."

    return 0
}


############################################################
# TPM state as systemd-creds reports it: yes, partial or no.
############################################################

tpm2_state() {

    local state

    state="$(systemd-creds has-tpm2 2>/dev/null | head -n 1)"

    echo "${state:-no}"
}


############################################################
# Install the TSS2 libraries systemd-creds needs for the TPM
#
# Only when the IPC has a TPM (/dev/tpmrm0) and systemd-creds
# reports "partial" with the libraries missing. The three
# library packages are what systemd loads; tpm2-tools pulls
# in the same libraries and is the fallback where those
# package names differ (other Ubuntu releases).
#
# Never fatal: without the libraries the credential is
# protected by this disk alone.
############################################################

ensure_tpm_libraries() {

    local lib
    local missing=0

    # No TPM: nothing to do, say nothing.
    if [[ ! -e /dev/tpmrm0 ]]; then
        return 0
    fi

    if [[ "$(tpm2_state)" != "partial" ]]; then
        return 0
    fi

    for lib in libtss2-esys.so.0 libtss2-rc.so.0 libtss2-mu.so.0; do
        if ! grep -q "$lib" <<< "$(ldconfig -p)"; then
            missing=1
        fi
    done

    if [[ "$missing" -eq 0 ]]; then
        return 0
    fi

    echo "Installing TPM libraries for key storage..."

    if apt-get install -y "${TPM_LIB_PACKAGES[@]}" \
        || apt-get install -y tpm2-tools; then
        echo "TPM libraries installed."
    else
        echo "WARNING: Could not install the TPM libraries;"
        echo "  the AI key will be protected by this disk only."
    fi

    return 0
}


############################################################
# Agent Chat key-storage credential
#
# Creates ${AI_CRED_FILE} once, as root: 32 random bytes
# encrypted by systemd-creds with this IPC's host key and,
# where there is a working TPM 2.0, the TPM as well. The
# plaintext is never written to disk and the credential
# can only be decrypted on this IPC.
#
# Where systemd-creds is missing (systemd before 250, i.e.
# Ubuntu before 24.04) or fails, the 32 bytes go in
# ${AI_ROOT_KEY} instead (root:root 0600, in a 0700 folder):
# readable only by root, like systemd-creds' own host key.
#
# An existing credential is never replaced: the dashboard's
# stored AI key is encrypted with it. --reset-ai-credential
# replaces it, and the key must then be entered again.
#
# Sets AI_PROTECTION to tpm+disk or disk when the unit can
# load the credential, or leaves it empty.
############################################################

setup_ai_credential() {

    local with_key
    local protection
    local temp_cred

    AI_PROTECTION=""

    if [[ "$RESET_AI_CREDENTIAL" -eq 1 ]]; then
        # Replace whichever kind exists; the stored AI key is lost either way.
        rm -f "$AI_ROOT_KEY"
    fi

    # A root-only key file made earlier stays in use, even after an
    # upgrade to 24.04: the dashboard's stored AI key is sealed with it.
    if [[ -f "$AI_ROOT_KEY" ]]; then
        echo "AI key-storage key present (root-only file)."
        AI_PROTECTION="disk"
        return 0
    fi

    # systemd-creds arrived in systemd 250 (Ubuntu 24.04 has 255).
    if ! command -v systemd-creds &> /dev/null; then
        echo "systemd-creds is not available (Ubuntu before 24.04): using a root-only key file."
        setup_ai_root_key
        return $?
    fi

    if [[ -f "$AI_CRED_FILE" && "$RESET_AI_CREDENTIAL" -ne 1 ]]; then

        # Check it still decrypts: after a BIOS reset or firmware
        # update a firmware TPM can be cleared. The dashboard still
        # starts (the helper's failure is ignored); Agent Chat
        # reports the problem.
        if ! systemd-creds decrypt --name="$AI_CRED_NAME" "$AI_CRED_FILE" - > /dev/null 2>&1; then
            echo "WARNING: The AI key-storage credential can no longer be decrypted"
            echo "  (the TPM may have been cleared by a BIOS reset or firmware update)."
            echo "  The dashboard still starts; Agent Chat will ask for the key again."
            echo "  To create a new credential, run:"
            echo "    sudo bash dashService.sh -U --reset-ai-credential"
            echo "  then enter the AI key again in the dashboard."
        fi

        protection="$(cat "$AI_PROTECTION_FILE" 2>/dev/null)"

        if [[ "$protection" != "tpm+disk" && "$protection" != "disk" ]]; then
            protection="disk"
            [[ "$(tpm2_state)" == "yes" ]] && protection="tpm+disk"
        fi

        echo "AI key-storage credential present (${protection})."
        AI_PROTECTION="$protection"
        return 0
    fi

    if [[ "$(tpm2_state)" == "yes" ]]; then
        with_key="host+tpm2"
        protection="tpm+disk"
    else
        with_key="host"
        protection="disk"
    fi

    if [[ -f "$AI_CRED_FILE" ]]; then
        echo "Replacing the AI key-storage credential (--reset-ai-credential)..."
    else
        echo "Creating the AI key-storage credential (${protection})..."
    fi

    if ! install -d -m 0700 -o root -g root "$AI_CRED_DIR"; then
        echo "ERROR: Failed to create ${AI_CRED_DIR}."
        return 1
    fi

    temp_cred="$(mktemp "${AI_CRED_DIR}/.${AI_CRED_NAME}.XXXXXX")"

    if ! head -c 32 /dev/urandom \
        | systemd-creds encrypt --name="$AI_CRED_NAME" --with-key="$with_key" - "$temp_cred"; then
        echo "WARNING: systemd-creds could not create the credential (${protection}): using a root-only key file."
        rm -f "$temp_cred"
        setup_ai_root_key
        return $?
    fi

    chown root:root "$temp_cred"
    chmod 0600 "$temp_cred"

    if ! mv -f "$temp_cred" "$AI_CRED_FILE"; then
        echo "ERROR: Failed to install the AI key-storage credential."
        rm -f "$temp_cred"
        return 1
    fi

    echo "$protection" > "$AI_PROTECTION_FILE"
    chmod 0600 "$AI_PROTECTION_FILE"

    echo "AI key-storage credential created: ${AI_CRED_FILE}"

    if [[ "$RESET_AI_CREDENTIAL" -eq 1 ]]; then
        echo "The AI key must be entered again in the dashboard (Agent Chat settings)."
    fi

    AI_PROTECTION="$protection"

    return 0
}


############################################################
# Agent Chat key-storage fallback: a root-only key file
#
# ${AI_ROOT_KEY}: 32 random bytes, root:root 0600, in
# ${AI_ROOT_DIR} (0700). Sets AI_PROTECTION to disk.
############################################################

setup_ai_root_key() {

    local temp_key

    if ! install -d -m 0700 -o root -g root "$AI_ROOT_DIR"; then
        echo "ERROR: Failed to create ${AI_ROOT_DIR}."
        return 1
    fi

    temp_key="$(mktemp "${AI_ROOT_DIR}/.ai-key.XXXXXX")" || return 1

    if ! head -c 32 /dev/urandom > "$temp_key" \
        || [[ "$(stat -c %s "$temp_key")" -ne 32 ]] \
        || ! chown root:root "$temp_key" \
        || ! chmod 0600 "$temp_key" \
        || ! mv -f "$temp_key" "$AI_ROOT_KEY"; then
        echo "ERROR: Failed to create ${AI_ROOT_KEY}."
        rm -f "$temp_key"
        return 1
    fi

    # A systemd-creds credential left from before would be ignored.
    rm -f "$AI_CRED_FILE" "$AI_PROTECTION_FILE"

    echo "AI key-storage key created: ${AI_ROOT_KEY} (root-only file)"

    if [[ "$RESET_AI_CREDENTIAL" -eq 1 ]]; then
        echo "The AI key must be entered again in the dashboard (Agent Chat settings)."
    fi

    AI_PROTECTION="disk"

    return 0
}


############################################################
# Install the Agent Chat credential helper
#
# ${AI_HELPER}, 0755 root, from ipc_dashboard/services/
# ai-credential.sh with the service user and credential path
# filled in. The unit runs it as root before each start.
############################################################

install_ai_helper() {

    local template="$1"
    local service_user="$2"
    local temp_helper

    if [[ ! -f "$template" ]]; then
        echo "ERROR: AI credential helper not found:"
        echo "  $template"
        return 1
    fi

    if ! install -d -m 0755 -o root -g root "$AI_HELPER_DIR"; then
        echo "ERROR: Failed to create ${AI_HELPER_DIR}."
        return 1
    fi

    temp_helper="$(mktemp "${AI_HELPER_DIR}/.ai-credential.XXXXXX")"

    if ! sed \
        -e "s|IPC_SERVICE_USER|${service_user}|g" \
        -e "s|IPC_AI_CREDENTIAL|${AI_CRED_FILE}|g" \
        -e "s|IPC_AI_ROOT_KEY|${AI_ROOT_KEY}|g" \
        "$template" > "$temp_helper" \
        || ! chown root:root "$temp_helper" \
        || ! chmod 0755 "$temp_helper" \
        || ! mv -f "$temp_helper" "$AI_HELPER"; then
        echo "ERROR: Failed to install ${AI_HELPER}."
        rm -f "$temp_helper"
        return 1
    fi

    return 0
}


############################################################
# Generate the systemd unit from its template
#
# The Agent Chat lines (ExecStartPre helper and protection)
# are kept only when ai_protection is set, i.e. when the
# credential exists.
############################################################

generate_unit_file() {

    local template="$1"
    local output="$2"
    local ipc_dir="$3"
    local ipc_binary="$4"
    local ai_protection="$5"
    local ai_args

    if [[ -n "$ai_protection" ]]; then
        ai_args=(
            -e "s|IPC_AI_HELPER|${AI_HELPER}|g"
            -e "s|IPC_AI_PROTECTION|${ai_protection}|g"
        )
    else
        ai_args=(
            -e "/IPC_AI_HELPER/d"
            -e "/IPC_AI_PROTECTION/d"
        )
    fi

    sed \
        -e "s|IPCDB_WORKING_DIR|${ipc_dir}|g" \
        -e "s|IPC_BINARY|${ipc_binary}|g" \
        "${ai_args[@]}" \
        "$template" \
        > "$output"
}


############################################################
# Install/Update service
############################################################

install_service() {

    local version="$1"
    local user_info
    local service_user
    local service_group
    local ipc_dir="${SMARTSAW_DIR}/ipc_dashboard"
    local bin_dir="${ipc_dir}/bin"
    local ipc_binary="${bin_dir}/ipc-dashboard"
    local local_service_path="${ipc_dir}/services/${SERVICE_FILE}"
    local resolved_service

    # Determine service user
    user_info="$(get_service_user)"

    if [[ $? -ne 0 || -z "$user_info" ]]; then
        echo "ERROR: Failed to determine IPC Dashboard service user."
        return 1
    fi

    service_user="${user_info%%:*}"
    service_group="${user_info##*:}"

    echo "IPC Dashboard service user: ${service_user}"
    echo "IPC Dashboard service group: ${service_group}"

    # Fail loudly here rather than silently granting ownership/restart
    # rights to an account the systemd unit won't actually run as.
    if ! check_service_identity_match "$service_user" "$service_group" "$local_service_path"; then
        return 1
    fi

    # Download binary
    if ! download_binary "$version" "$bin_dir" "$ipc_binary"; then
        echo "ERROR: IPC Dashboard binary download failed."
        return 1
    fi

    if [[ ! -x "$ipc_binary" ]]; then
        echo "ERROR: Binary missing or not executable:"
        echo "  $ipc_binary"
        return 1
    fi

    # Set ownership
    # Allows the Python backend to write/update the binary.
    if ! set_ipc_ownership "$service_user" "$service_group" "$bin_dir"; then
        return 1
    fi

    # Configure backend restart permission
    if ! setup_restart_permission "$service_user"; then
        return 1
    fi

    # Agent Chat: journal and /var/log access, TPM libraries,
    # and the key-storage credential the unit loads.
    if ! ensure_user_in_group "$service_user" adm; then
        return 1
    fi

    ensure_tpm_libraries

    if ! setup_ai_credential; then
        return 1
    fi

    if [[ -n "$AI_PROTECTION" ]] \
        && ! install_ai_helper "${ipc_dir}/services/ai-credential.sh" "$service_user"; then
        return 1
    fi

    # Install/update systemd service
    if [[ ! -f "$local_service_path" ]]; then
        echo "ERROR: Service template not found:"
        echo "  $local_service_path"
        return 1
    fi

    resolved_service="$(mktemp "/tmp/${SERVICE_FILE}.XXXXXX")"

    if ! generate_unit_file "$local_service_path" "$resolved_service" \
        "$ipc_dir" "$ipc_binary" "$AI_PROTECTION"; then

        echo "ERROR: Failed to generate systemd service file."
        rm -f "$resolved_service"
        return 1
    fi

    if files_differ "$resolved_service" "${SYSTEMD_PATH}/${SERVICE_FILE}"; then

        echo "Installing systemd service..."

        if ! cp "$resolved_service" "${SYSTEMD_PATH}/${SERVICE_FILE}"; then
            echo "ERROR: Failed to install systemd service."
            rm -f "$resolved_service"
            return 1
        fi

        chmod 644 "${SYSTEMD_PATH}/${SERVICE_FILE}"

        if ! systemctl daemon-reload; then
            echo "ERROR: Failed to reload systemd configuration."
            rm -f "$resolved_service"
            return 1
        fi

    else

        echo "Service file already up to date."

    fi

    rm -f "$resolved_service"

    # Enable service
    if ! systemctl is-enabled --quiet "$SERVICE_NAME"; then

        echo "Enabling service..."

        if ! systemctl enable "$SERVICE_NAME"; then
            echo "ERROR: Failed to enable service."
            return 1
        fi

    fi

    # Docker sudo/group handling
    if [ -n "$SUDO_USER" ]; then

        if ! grep -qw docker <<< "$(id -nG "$SUDO_USER")"; then

            echo "Adding $SUDO_USER to docker group..."

            if ! usermod -aG docker "$SUDO_USER"; then
                echo "ERROR: Failed to add $SUDO_USER to docker group."
                return 1
            fi

            echo "Docker group added."

            # Immediate usability inside script
            sg docker -c "docker ps >/dev/null 2>&1" && \
                echo "Docker usable inside script without sudo."

        else

            echo "User already in docker group."
        fi
    fi

    echo
    echo "IPC Dashboard installation/update completed successfully."

    return 0
}


############################################################
# Service controls
############################################################

start_service() {
    echo "Starting service..."
    systemctl start "$SERVICE_NAME"
}

stop_service() {
    echo "Stopping service..."
    systemctl stop "$SERVICE_NAME"
}

restart_service() {
    echo "Restarting service..."
    systemctl restart "$SERVICE_NAME"
}

status_service() {
    echo
    echo "Service Status:"
    echo
    systemctl status "$SERVICE_NAME" --no-pager
}

logs_service() {
    echo
    echo "Recent Logs:"
    echo
    journalctl -u "$SERVICE_NAME" -n 20 --no-pager
}


############################################################
# Main
############################################################

# Stop here when sourced (tests use the functions above).
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

if [[ "$(id -u)" -ne 0 ]]; then
    echo "ERROR: Please run using sudo."
    exit 1
fi

# --reset-ai-credential may appear anywhere on the command line.
ARGS=()
for ARG in "$@"; do
    if [[ "$ARG" == "--reset-ai-credential" ]]; then
        RESET_AI_CREDENTIAL=1
    else
        ARGS+=("$ARG")
    fi
done
set -- "${ARGS[@]}"

if [[ $# -eq 0 ]]; then
    Help
    exit 1
fi

OPTION="$1"
VERSION="$2"

case "$OPTION" in

    -I)
        if ! install_service "$VERSION"; then
            exit 1
        fi
        ;;

    -S)
        start_service
        ;;

    -T)
        stop_service
        ;;

    -R)
        restart_service
        ;;

    -U)
        # Download/install first.
        # The running service remains untouched if installation fails.
        if ! install_service "$VERSION"; then
            echo "ERROR: Update failed. Existing service was not restarted."
            exit 1
        fi

        if ! restart_service; then
            echo "ERROR: Failed to restart IPC Dashboard service."
            exit 1
        fi
        ;;

    -h)
        Help
        exit 0
        ;;

    *)
        echo "Invalid option."
        Help
        exit 1
        ;;
esac


status_service
logs_service
