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

# Left on an IPC by the 2.2.0 betas' Agent Chat (since removed): the
# key-storage credential or root-only key file, and its root helper.
# install_service deletes them.
AI_LEFTOVER_FILES=(
    /etc/credstore.encrypted/ipc-dashboard-ai.cred
    /etc/credstore.encrypted/ipc-dashboard-ai.protection
    /etc/ipc-dashboard/ai-key
    /usr/local/lib/ipc-dashboard/ai-credential.sh
)
AI_LEFTOVER_DIRS=(/etc/ipc-dashboard /usr/local/lib/ipc-dashboard)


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
    echo
    echo "Options:"
    echo "  -I [version]  Install/update service and binary"
    echo "  -U [version]  Install/update and restart service"
    echo "  -S            Start service"
    echo "  -T            Stop service"
    echo "  -R            Restart service"
    echo "  -h            Show help"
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
#         without sudo (the log pages, the hardening log on
#         the Security page, and the support bundle).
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
# Remove what the 2.2.0 betas' Agent Chat left behind
#
# The key-storage credential or root-only key file and the
# root helper (AI_LEFTOVER_FILES), and their folders when
# empty. The dashboard deletes its own sealed AI key and
# settings. Nothing is said when there is nothing to remove.
############################################################

remove_ai_leftovers() {

    local f
    local d
    local removed=0

    for f in "${AI_LEFTOVER_FILES[@]}"; do
        if [[ -e "$f" || -L "$f" ]]; then
            rm -f "$f" && removed=1
        fi
    done

    for d in "${AI_LEFTOVER_DIRS[@]}"; do
        [[ -d "$d" ]] && rmdir "$d" 2> /dev/null
    done

    if [[ "$removed" -eq 1 ]]; then
        echo "Removed the Agent Chat key storage left by a 2.2.0 beta."
    fi

    return 0
}


############################################################
# Generate the systemd unit from its template
############################################################

generate_unit_file() {

    local template="$1"
    local output="$2"
    local ipc_dir="$3"
    local ipc_binary="$4"

    sed \
        -e "s|IPCDB_WORKING_DIR|${ipc_dir}|g" \
        -e "s|IPC_BINARY|${ipc_binary}|g" \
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

    # Journal and /var/log access for the log pages, the
    # Security page and the support bundle.
    if ! ensure_user_in_group "$service_user" adm; then
        return 1
    fi

    remove_ai_leftovers

    # Install/update systemd service
    if [[ ! -f "$local_service_path" ]]; then
        echo "ERROR: Service template not found:"
        echo "  $local_service_path"
        return 1
    fi

    resolved_service="$(mktemp "/tmp/${SERVICE_FILE}.XXXXXX")"

    if ! generate_unit_file "$local_service_path" "$resolved_service" \
        "$ipc_dir" "$ipc_binary"; then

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

# --reset-ai-credential (2.2.0 betas) is no longer needed: say so and go on.
ARGS=()
for ARG in "$@"; do
    if [[ "$ARG" == "--reset-ai-credential" ]]; then
        echo "Note: --reset-ai-credential is no longer used (Agent Chat was removed); ignoring it."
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
