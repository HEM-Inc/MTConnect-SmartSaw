#!/bin/bash

############################################################
# Shared library — sourced by ssInstall.sh and ssUpgrade.sh
############################################################

# Check if a systemd service exists.
service_exists() {
    local n=$1
    if [[ $(systemctl list-units --all -t service --full --no-legend "$n.service" | sed 's/^\s*//g' | cut -f1 -d' ') == $n.service ]]; then
        return 0
    else
        return 1
    fi
}


# Check that docker-compose.yml in the current directory is valid before
# anything is stopped or changed. `docker compose` fails on every command when
# the file does not parse, for example after a `git pull` or `git stash pop`
# leaves conflict markers in it.
# Prints an error and returns 1 if the file is invalid.
check_compose_file() {
    local out
    if out=$(docker compose config -q 2>&1); then
        return 0
    fi
    echo "ERROR: docker-compose.yml is not valid; nothing was changed." >&2
    echo "$out" >&2
    if grep -qE '^(<<<<<<<|>>>>>>>)' docker-compose.yml 2>/dev/null; then
        echo "       It contains git conflict markers (<<<<<<< / >>>>>>>), for example from" >&2
        echo "       'git pull' or 'git stash pop'. Resolve them, then run this script again." >&2
    fi
    return 1
}

# devctl only talks to SmartSaw Connect (SSC) through the MQTT bridge: it publishes
# on monitor/ and listens on control/, and only the bridge carries those to and
# from SSC. With the bridge off nothing answers it, and its material sync logs a
# timeout every 3 minutes. So devctl runs only when the broker config deployed to
# /etc/mqtt/config/mosquitto.conf is a bridge (mqtt_conf_is_bridge). That is what
# -b/-B and Use_MQTT_Bridge decide, and also covers a running bridge that -A or -u
# kept. Call this after the broker config is installed or updated.
#
# docker-compose.yml sets devctl's `scale` from DEVCTL_SCALE (default 1). Write it
# to .env next to docker-compose.yml, so every `docker compose` command run in this
# folder, by these scripts or by hand, keeps the state the last install or upgrade
# set. With 0, `docker compose up` also removes a devctl that is still running.
# Other lines in .env are kept.
apply_devctl_scale() {
    local scale=0 tmp
    mqtt_conf_is_bridge && scale=1
    tmp=$(mktemp ./.env.XXXXXX) || return 1
    [[ -f .env ]] && grep -v '^DEVCTL_SCALE=' .env > "$tmp"
    echo "DEVCTL_SCALE=$scale" >> "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" .env
    export DEVCTL_SCALE="$scale"
    if [[ "$scale" == 1 ]]; then
        echo "MQTT config is a bridge: devctl will run (DEVCTL_SCALE=1 in .env)"
    else
        echo "MQTT config has no bridge: devctl will not run (DEVCTL_SCALE=0 in .env)"
    fi
}

# Services to show logs for after a restart; devctl only when it runs.
compose_log_services() {
    local services="mtc_adapter mtc_agent mosquitto ods mongodb"
    [[ "${DEVCTL_SCALE:-1}" != 0 ]] && services="$services devctl"
    echo "$services"
}

# Validate command-line arguments for common formatting mistakes.
# Prints an error and returns 1 if a standalone dash or standalone
# letter (likely a mistyped option) is found.
validate_args() {
    local arg
    for arg in "$@"; do
        if [[ "$arg" == "-" ]]; then
            echo "ERROR[1] - Invalid option format: standalone dash detected"
            echo "Did you use a space between dash and option letter?"
            echo "Correct format: -d (not - d)"
            return 1
        fi
        if [[ "$arg" =~ ^[A-Za-z]$ ]]; then
            echo "ERROR[1] - Standalone letter '$arg' detected"
            echo "Did you mean to use '-$arg' instead of '- $arg'?"
            echo "Options should have no space between the dash and letter"
            return 1
        fi
    done
}


# Return 0 if src and dest files differ or dest does not exist.
files_differ() {
    local src="$1"
    local dest="$2"

    if [ ! -f "$dest" ]; then
        return 0  # Files differ if destination doesn't exist
    fi

    if cmp -s "$src" "$dest"; then
        return 1  # Files are identical
    else
        return 0  # Files differ
    fi
}


# Return 0 if src and dest directories differ or dest does not exist.
# Optional third argument: exclude pattern passed to diff --exclude.
dir_needs_update() {
    local src="$1"
    local dest="$2"
    local exclude="$3"

    if [ ! -d "$dest" ]; then
        return 0  # Needs update if destination doesn't exist
    fi

    if [ -n "$exclude" ]; then
        if diff -rq --exclude="$exclude" "$src" "$dest" > /dev/null 2>&1; then
            return 1  # Directories are identical
        else
            return 0  # Directories differ
        fi
    else
        if diff -rq "$src" "$dest" > /dev/null 2>&1; then
            return 1  # Directories are identical
        else
            return 0  # Directories differ
        fi
    fi
}


# Create /etc/mongodb/venv and install Python deps if not already present.
ensure_venv() {
    if [ ! -x /etc/mongodb/venv/bin/python ]; then
        if ! dpkg -s python3-venv python3-pip >/dev/null 2>&1; then
            if ! { apt-get update && apt-get install -y python3-venv python3-pip; }; then
                echo "ERROR: Failed to install python3-venv/python3-pip"; return 1
            fi
        fi
        python3 -m venv /etc/mongodb/venv || { echo "ERROR: Failed to create venv at /etc/mongodb/venv"; return 1; }
    fi

    # Some distro python builds omit ensurepip's bundled wheels even with
    # python3-venv installed (e.g. Install-Recommends disabled), leaving the
    # venv without pip. Bootstrap it directly rather than failing.
    if ! /etc/mongodb/venv/bin/python -m pip --version >/dev/null 2>&1; then
        /etc/mongodb/venv/bin/python -m ensurepip --upgrade || { echo "ERROR: Failed to bootstrap pip in venv"; return 1; }
    fi

    # Check independently of venv creation above: a venv left over from a
    # prior failed attempt (e.g. python3-venv missing at the time) can have
    # bin/python but no pymongo, which would otherwise go unnoticed forever.
    if ! /etc/mongodb/venv/bin/python -c "import pymongo" >/dev/null 2>&1; then
        /etc/mongodb/venv/bin/python -m pip install --quiet pymongo || { echo "ERROR: Failed to install pymongo"; return 1; }
    fi
}


# Acquire an exclusive advisory lock on /var/lock/HEMsaw-mtconnect.lock
# so only one install, upgrade, OR clean instance runs at a time —
# whether triggered from the CLI or the IPC Dashboard.
#
# Call this AFTER argument parsing (so -h and malformed args exit
# without taking the lock) and BEFORE the first mutation: package
# installs, docker compose, systemd changes, or any write under /etc.
#
# Pass a short operation label ("install" | "upgrade" | "clean") so a
# blocked caller can report what is holding the lock.
#
# If HEMSAW_UPGRADE_LOCKED is already set this is a no-op: a parent
# script already holds the lock on a file descriptor this process
# inherited. No script execs another today, but the guard is cheap.
acquire_upgrade_lock() {
    if [ -n "${HEMSAW_UPGRADE_LOCKED:-}" ]; then
        return 0
    fi

    mkdir -p /var/lock
    local lock_file="/var/lock/HEMsaw-mtconnect.lock"
    local op="${1:-operation}"

    # Open read-write without truncating, so a blocked caller can still
    # read the current holder's details before it gives up.
    exec 200<> "$lock_file"
    if ! flock -n 200; then
        echo "ERROR: Another install, upgrade, or clean is already in progress." >&2
        local holder
        holder="$(cat "$lock_file" 2>/dev/null)"
        [ -n "$holder" ] && echo "       Holder: $holder" >&2
        exit 1
    fi

    # Lock is held now; record who holds it for the next caller.
    : > "$lock_file"
    printf '%s pid=%s started=%s\n' "$op" "$$" "$(date -Is 2>/dev/null || date)" >&200

    HEMSAW_UPGRADE_LOCKED=1
    export HEMSAW_UPGRADE_LOCKED
}

# Set (or replace) "Devices = /mtconnect/config/<Device_File>" on line 1 of agent.cfg.
# Relies on global: Device_File
update_agent_cfg() {
    local CONFIG_FILE="/etc/mtconnect/config/agent.cfg"

    if [[ -z "$Device_File" ]]; then
        echo "ERROR: Device_File is not set. Aborting."
        return 1
    fi

    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo "ERROR: Config file not found: $CONFIG_FILE"
        return 1
    fi

    if grep -qE '^Devices[[:space:]]*=' "$CONFIG_FILE"; then
        awk -v dev="$Device_File" '
            /^Devices[[:space:]]*=/ && !found {
                print "Devices = /mtconnect/config/" dev
                found = 1
                next
            }
            { print }
        ' "$CONFIG_FILE" > "${CONFIG_FILE}.tmp" || { echo "ERROR: awk processing failed. Original file unchanged."; rm -f "${CONFIG_FILE}.tmp"; return 1; }
    else
        { echo "Devices = /mtconnect/config/$Device_File"; cat "$CONFIG_FILE"; } > "${CONFIG_FILE}.tmp" || { echo "ERROR: failed to prepend Devices line. Original file unchanged."; rm -f "${CONFIG_FILE}.tmp"; return 1; }
    fi

    mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
}


# Inject (or replace) remote_clientid / local_clientid inside every
# connection block of mosquitto.conf.
# Relies on global: Serial_Number
update_remote_clientid() {
    local CONFIG_FILE="/etc/mqtt/config/mosquitto.conf"

    if [[ -z "$Serial_Number" ]]; then
        echo "ERROR: Serial_Number is not set. Aborting."
        return 1
    fi

    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo "ERROR: Config file not found: $CONFIG_FILE"
        return 1
    fi

    echo "Updating remote_clientid and local_clientid in $CONFIG_FILE"

    awk -v serial="$Serial_Number" '

    # flush_block: called at end-of-block or EOF.
    # Only injects client IDs here if no address line was seen
    # (they would have been injected inline after address otherwise).
    function flush_block(    i) {
        if (!in_conn) return

        for (i = 0; i < block_len; i++) {
            print block_lines[i]

            # Inject after connection line if no address line in block
            if (!found_address && i == 0) {
                print "remote_clientid HEMSaw-" serial "-MQTT"
                print "local_clientid local.HEMSaw-" serial "-MQTT-" conn_name
            }
        }

        # Reset state
        block_len     = 0
        found_address = 0
        conn_name     = ""
        in_conn       = 0
    }

    # New connection block detected
    /^connection [^ ]/ {
        flush_block()

        in_conn       = 1
        found_address = 0
        block_len     = 0
        conn_name     = $2

        block_lines[block_len++] = $0
        next
    }

    # Inside a connection block
    in_conn {

        # Suppress existing remote_clientid / local_clientid anywhere
        # in the block — correct values are injected after address line
        if ($0 ~ /^[[:space:]]*(#[[:space:]]*)?remote_clientid([[:space:]]|$)/ ||
            $0 ~ /^[[:space:]]*(#[[:space:]]*)?local_clientid([[:space:]]|$)/) {
            next
        }

        # Address line found: buffer it, then immediately inject client IDs
        if ($0 ~ /^[[:space:]]*address[[:space:]]/) {
            found_address = 1
            block_lines[block_len++] = $0
            block_lines[block_len++] = "remote_clientid HEMSaw-" serial "-MQTT"
            block_lines[block_len++] = "local_clientid local.HEMSaw-" serial "-MQTT-" conn_name
            next
        }

        block_lines[block_len++] = $0
        next
    }

    # Lines outside any connection block — print as-is
    { print }

    END { flush_block() }

    ' "$CONFIG_FILE" > "${CONFIG_FILE}.tmp" || { echo "ERROR: awk processing failed. Original file unchanged."; rm -f "${CONFIG_FILE}.tmp"; return 1; }

    cp "$CONFIG_FILE" "${CONFIG_FILE}.bak"
    mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
    echo "Updated mosquitto config file successfully."
}


# Save NAME="VALUE" in the env.sh file at $1, replacing its export line or
# appending one. Does nothing if the file does not exist.
save_env_setting() {
    local env_file="$1" name="$2" value="$3"
    [[ -f "$env_file" ]] || return 0
    if grep -q "^export $name=" "$env_file"; then
        sed -i "s|^export $name=.*|export $name=\"$value\"|" "$env_file"
    else
        echo "export $name=\"$value\"" >> "$env_file"
    fi
}


# Return 0 if the Mosquitto config at $1 (default: the live one) has an
# active (uncommented) bridge "connection" line.
mqtt_conf_is_bridge() {
    local conf="${1:-/etc/mqtt/config/mosquitto.conf}"
    [[ -f "$conf" ]] && grep -qE '^[[:space:]]*connection[[:space:]]+[^[:space:]#]' "$conf"
}


# Bring the MQTT bridge certificates in $2 up to date with the repo's in $1
# without losing the IPC's own certificates:
#   - a file that is only on the IPC is left alone;
#   - a repo file missing on the IPC is copied;
#   - a file that differs is replaced only if the IPC still has the copy this
#     function installed last time (so certificates HEM changes in the repo
#     still arrive), or if $4 is "true" (ssUpgrade -R). Otherwise the IPC's
#     copy is kept and reported.
# $3 records the sha256 of each file as last copied from the repo, in
# sha256sum format. Keep it outside $2, which is mounted into the container.
sync_certs() {
    local src="$1" dest="$2" record="$3" force="${4:-false}"
    local f name src_sum dest_sum rec_sum new_record

    mkdir -p "$dest"
    new_record="$(mktemp "${record}.XXXXXX")" || return 1

    for f in "$src"/*; do
        [[ -f "$f" ]] || continue
        name="${f##*/}"
        src_sum="$(sha256sum < "$f" | cut -d' ' -f1)"
        rec_sum=""
        if [[ -f "$record" ]]; then
            rec_sum="$(awk -v n="$name" '$2 == n { print $1; exit }' "$record")"
        fi

        if [[ ! -f "$dest/$name" ]]; then
            echo "Adding MQTT certificate $name"
            cp "$f" "$dest/$name" || { rm -f "$new_record"; return 1; }
            echo "$src_sum  $name" >> "$new_record"
            continue
        fi

        dest_sum="$(sha256sum < "$dest/$name" | cut -d' ' -f1)"
        if [[ "$dest_sum" == "$src_sum" ]]; then
            echo "$src_sum  $name" >> "$new_record"
        elif [[ "$force" == true ]] || [[ -n "$rec_sum" && "$dest_sum" == "$rec_sum" ]]; then
            echo "Updating MQTT certificate $name"
            cp "$f" "$dest/$name" || { rm -f "$new_record"; return 1; }
            echo "$src_sum  $name" >> "$new_record"
        else
            echo "Keeping $dest/$name: it differs from the repo's and was changed on this IPC."
            echo "  To replace it with mqtt/certs/$name, run ssUpgrade.sh again with -R as well."
            [[ -n "$rec_sum" ]] && echo "$rec_sum  $name" >> "$new_record"
        fi
    done

    mv "$new_record" "$record"
}
