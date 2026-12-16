#!/bin/bash

SCRIPT_DIR="$(dirname "$0")"
source "$SCRIPT_DIR/lib.sh" || { echo "ERROR: lib.sh not found at $SCRIPT_DIR/lib.sh"; exit 1; }

############################################################
# Help                                                     #
############################################################
Help(){
    # Display Help
    echo "This function updates HEMSaw MTConnect-SmartAdapter, ODS, Devctl, MTconnect Agent and MQTT."
    echo "Any associated device files for MTConnect and Adapter files are updated as per this repo."
    echo
    echo "Syntax: ssUpgrade.sh [-A|-a File_Name|-j File_Name|-d File_Name|-c File_Name|-u Serial_number|-b|-B|-R|-i|-m|-h]"
    echo "options:"
    echo "-A                Update the MTConnect Agent, HEMsaw adapter, ODS, MQTT, Devctl and Mongodb application"
    echo "-a File_Name      Declare the afg file name and update the adapter; Defaults to - SmartSaw_DC_HA.afg"
    echo "-j File_Name      Declare the JSON file name and update the adapter; Defaults to - SmartSaw_alarms.json"
    echo "-d File_Name      Declare the MTConnect agent device file name and update the agent; Defaults to - SmartSaw_DC_HA.xml"
    echo "-c File_Name      Declare the Device control config file name and update devctl; Defaults to - devctl_json_config.json"
    echo "-u Serial_number  Declare the serial number for the uuid; Defaults to - SmartSaw"
    echo "                  Triggers a full update so the serial number propagates to all configs"
    echo "-b                Enable MQTT bridge mode and update the broker; persists ON in env.sh"
    echo "                  devctl runs only in bridge mode, since it talks only to SmartSaw Connect"
    echo "-B                Disable MQTT bridge mode and update the broker (standard config); persists OFF in env.sh"
    echo "                  -A and -u keep a bridge that is already running; only -B turns it off"
    echo "-R                With the bridge: also replace certificates in /etc/mqtt/certs that were changed"
    echo "                  on this IPC with the repo's (files only on the IPC are always kept)"
    echo "-i                ReInit the MongoDB parts and job databases"
    echo "-m                Update the MongoDB database with default materials"
    echo "-h                Print this Help."
    echo ""
    echo "AFG files"
    ls adapter/config/
    echo ""
    echo "MTConnect Device files"
    ls agent/config/devices
    echo ""
}

############################################################
# Docker                                                   #
############################################################
# Function to install and run Docker
# Images were pulled before anything was stopped (see "Pull images" below).
RunDocker(){
    if service_exists docker; then
        echo "Shutting down any old Docker containers"
        if ! docker compose down; then
            echo "ERROR: 'docker compose down' failed; the containers were not restarted." >&2
            exit 1
        fi

        echo "Starting up the Docker containers..."
        if ! docker compose up --remove-orphans -d; then
            echo "ERROR: 'docker compose up' failed; some containers may not be running." >&2
            echo "       Check 'docker compose ps', fix the cause, then run this script again." >&2
            exit 1
        fi
    fi

    # Display logs
    echo "Displaying container logs..."
    docker compose logs $(compose_log_services)
}


############################################################
# Updaters                                                 #
############################################################
# Function to update adapter files
Update_Adapter(){
    echo "Checking adapter files..."
    if [[ -d /etc/adapter/config/ ]]; then
        # Check if config file needs updating
        if files_differ "./adapter/config/$Afg_File" "/etc/adapter/config/$Afg_File"; then
            echo "Updating adapter config file..."
            cp -p "./adapter/config/$Afg_File" "/etc/adapter/config/"
        else
            echo "Adapter config file already up to date"
        fi

        # Check if JSON file needs updating
        if files_differ "./adapter/data/$Json_File" "/etc/adapter/data/$Json_File"; then
            echo "Updating adapter JSON file..."
            cp -p "./adapter/data/$Json_File" "/etc/adapter/data/"
        else
            echo "Adapter JSON file already up to date"
        fi

        # Remove any other AFG files so only the selected remains
        if [ -d /etc/adapter/config ]; then
            find /etc/adapter/config -maxdepth 1 -type f -name "*.afg" ! -name "$Afg_File" -exec rm -f {} +
        fi

        # Remove any other JSON files so only the selected remains
        if [ -d /etc/adapter/data ]; then
            find /etc/adapter/data -maxdepth 1 -type f -name "*.json" ! -name "$Json_File" -exec rm -f {} +
        fi

        # Clear logs - always do this
        rm -rf /etc/adapter/log/*
    else
        echo "Installing adapter files..."
        mkdir -p /etc/adapter/
        mkdir -p /etc/adapter/config/
        mkdir -p /etc/adapter/data/
        mkdir -p /etc/adapter/log
        cp -p "./adapter/config/$Afg_File" /etc/adapter/config/
        cp -p "./adapter/data/$Json_File" /etc/adapter/data/
    fi
    chown -R 1100:1100 /etc/adapter/
}

# Function to update MTConnect Agent files
Update_Agent(){
    echo "Checking MTConnect Agent files..."
    if [[ -f /etc/mtconnect/config/agent.cfg ]]; then
        # Check if agent.cfg needs updating
        if files_differ "./agent/config/agent.cfg" "/etc/mtconnect/config/agent.cfg"; then
            echo "Updating MTConnect Agent configuration..."
            cp -p ./agent/config/agent.cfg /etc/mtconnect/config/
            update_agent_cfg
        else
            echo "MTConnect Agent configuration already up to date"
        fi

        # Check if device file needs updating
        if files_differ "./agent/config/devices/$Device_File" "/etc/mtconnect/config/$Device_File"; then
            echo "Updating MTConnect device file..."
            cp -p ./agent/config/devices/"$Device_File" /etc/mtconnect/config/
            sed -i "s|<Device[[:space:]].*id=\"saw\".*|        <Device id=\"saw\" uuid=\"HEMSaw-$Serial_Number\" name=\"Saw\">|" /etc/mtconnect/config/"$Device_File"
        else
            echo "MTConnect device file already up to date"
        fi

        # Ensure only the selected device XML remains
        if [ -d /etc/mtconnect/config ]; then
            find /etc/mtconnect/config -maxdepth 1 -type f -name "*.xml" ! -name "$Device_File" -exec rm -f {} +
        fi

        # Check if ruby scripts need updating
        if dir_needs_update "./agent/data/ruby" "/etc/mtconnect/data/ruby"; then
            echo "Updating MTConnect ruby scripts..."
            rm -rf /etc/mtconnect/data/ruby
            mkdir -p /etc/mtconnect/data/ruby
            cp -R ./agent/data/ruby/. /etc/mtconnect/data/ruby/
        else
            echo "MTConnect ruby scripts already up to date"
        fi
    else
        echo "Installing MTConnect Agent files..."
        mkdir -p /etc/mtconnect/
        mkdir -p /etc/mtconnect/config/
        mkdir -p /etc/mtconnect/data/

        cp -p ./agent/config/agent.cfg /etc/mtconnect/config/
        update_agent_cfg
        cp -p ./agent/config/devices/"$Device_File" /etc/mtconnect/config/
        sed -i "s|<Device[[:space:]].*id=\"saw\".*|        <Device id=\"saw\" uuid=\"HEMSaw-$Serial_Number\" name=\"Saw\">|" /etc/mtconnect/config/"$Device_File"
        cp -R ./agent/data/ruby/. /etc/mtconnect/data/ruby/
    fi

    chown -R 1000:1000 /etc/mtconnect/
}


# Function to update MQTT Broker files
Update_MQTT_Broker(){
    if $run_update_mqtt_bridge; then
        if [[ -d /etc/mqtt/config/ ]]; then
            echo "Checking MQTT bridge files..."

            # Always rewrite mosquitto.conf: the live copy carries client IDs built
            # from the serial number, so comparing it with the repo's tells nothing,
            # and a copy without them (set up by hand) would never get them.
            echo "Updating MQTT bridge configuration..."
            cp -p ./mqtt/config/mosq_bridge.conf /etc/mqtt/config/mosquitto.conf
            update_remote_clientid || return 1

            # Check if ACL needs updating
            if files_differ "./mqtt/data/acl" "/etc/mqtt/data/acl"; then
                echo "Updating MQTT bridge ACL..."
                cp -p ./mqtt/data/acl /etc/mqtt/data/acl
                chmod 0700 /etc/mqtt/data/acl
            else
                echo "MQTT bridge ACL already up to date"
            fi

            # Certs: add missing ones; keep the IPC's own and any it changed (unless -R)
            echo "Checking MQTT certificates..."
            sync_certs ./mqtt/certs /etc/mqtt/certs "$CERTS_RECORD" "$run_replace_certs" || return 1
        else
            echo "Installing MQTT bridge files"
            mkdir -p /etc/mqtt/config/
            mkdir -p /etc/mqtt/data/
            mkdir -p /etc/mqtt/certs/

            # Load the Broker UUID
            cp -p ./mqtt/config/mosq_bridge.conf /etc/mqtt/config/mosquitto.conf
            update_remote_clientid

            cp -p ./mqtt/data/acl /etc/mqtt/data/acl
            sync_certs ./mqtt/certs /etc/mqtt/certs "$CERTS_RECORD" "$run_replace_certs" || return 1
            chmod 0700 /etc/mqtt/data/acl
        fi
    else
        if [[ -d /etc/mqtt/config/ ]]; then
            echo "Checking MQTT files..."

            # Check if mosquitto.conf needs updating
            if files_differ "./mqtt/config/mosquitto.conf" "/etc/mqtt/config/mosquitto.conf"; then
                echo "Updating MQTT configuration..."
                cp -p ./mqtt/config/mosquitto.conf /etc/mqtt/config/
            else
                echo "MQTT configuration already up to date"
            fi

            # Check if ACL needs updating
            if files_differ "./mqtt/data/acl" "/etc/mqtt/data/acl"; then
                echo "Updating MQTT ACL..."
                cp -p ./mqtt/data/acl /etc/mqtt/data/
                chmod 0700 /etc/mqtt/data/acl
            else
                echo "MQTT ACL already up to date"
            fi
        else
            echo "Installing MQTT files..."
            mkdir -p /etc/mqtt/config/
            mkdir -p /etc/mqtt/data/
            cp -p ./mqtt/config/mosquitto.conf /etc/mqtt/config/
            cp -p ./mqtt/data/acl /etc/mqtt/data/
            chmod 0700 /etc/mqtt/data/acl
        fi
    fi
}

# Function to update ODS files
Update_ODS(){
    echo "Checking ODS files..."
    if [[ -d /etc/ods/config/ ]]; then
        # Check if ODS config needs updating
        # ODS writes its log files to log/ in this folder (its working directory),
        # so leave log/ out of the comparison and out of the clean-up.
        if dir_needs_update "./ods/config" "/etc/ods/config" "log"; then
            echo "Updating ODS configuration (keeping the ODS logs in /etc/ods/config/log)..."
            find /etc/ods/config -mindepth 1 -maxdepth 1 ! -name log -exec rm -rf {} +
            cp -R ./ods/config/. /etc/ods/config/
        else
            echo "ODS configuration already up to date"
        fi
    else
        echo "Installing ODS files..."
        mkdir -p /etc/ods/config/
        cp -R ./ods/config/. /etc/ods/config
    fi
    chown -R 1200:1200 /etc/ods/
}

# Function to update Devctl files
Update_Devctl(){
    echo "Checking Devctl files..."
    if [[ -d /etc/devctl/config/ ]] && [[ -d /etc/devctl/logs/ ]]; then
        # Check if DevCTL config needs updating
        if files_differ "./devctl/config/$DevCTL_File" "/etc/devctl/config/devctl_json_config.json"; then
            echo "Updating Devctl configuration..."
            cp -p ./devctl/config/"$DevCTL_File" /etc/devctl/config/devctl_json_config.json
            sed -i "s|\"device_uid\"[[:space:]]*:.*|        \"device_uid\" : \"HEMSaw-$Serial_Number\",|" /etc/devctl/config/devctl_json_config.json
        else
            echo "Devctl configuration already up to date"
        fi
    else
        echo "Installing Devctl..."
        mkdir -p /etc/devctl/
        mkdir -p /etc/devctl/config/
        mkdir -p /etc/devctl/logs/
        cp -p ./devctl/config/"$DevCTL_File" /etc/devctl/config/devctl_json_config.json
        sed -i "s|\"device_uid\"[[:space:]]*:.*|        \"device_uid\" : \"HEMSaw-$Serial_Number\",|" /etc/devctl/config/devctl_json_config.json
    fi
    chown -R 1300:1300 /etc/devctl/
}

# Function to update MongoDB files
Update_Mongodb(){
    echo "Checking MongoDB files..."
    if [[ -d /etc/mongodb/config/ ]]; then
        # Check if MongoDB config needs updating
        if dir_needs_update "./mongodb/config" "/etc/mongodb/config"; then
            echo "Updating MongoDB configuration..."
            rm -rf /etc/mongodb/config
            mkdir -p /etc/mongodb/config
            cp -R ./mongodb/config/. /etc/mongodb/config/
        else
            echo "MongoDB configuration already up to date"
        fi

        # Check if MongoDB data needs updating (exclude runtime db/ directory)
        if dir_needs_update "./mongodb/data" "/etc/mongodb/data" "db"; then
            echo "Updating MongoDB data files..."
            cp -R ./mongodb/data/. /etc/mongodb/data/
        else
            echo "MongoDB data files already up to date"
        fi
    else
        echo "Installing MongoDB files..."
        mkdir -p /etc/mongodb/
        mkdir -p /etc/mongodb/config/
        mkdir -p /etc/mongodb/data/
        mkdir -p /etc/mongodb/data/db
        cp -R ./mongodb/config/. /etc/mongodb/config/
        cp -R ./mongodb/data/. /etc/mongodb/data/
    fi
    chown -R 1000:1000 /etc/mongodb/
}

# Function to initialize jobs and parts
Init_Jobs_Parts(){
    echo "Reseting the Parts and Jobs..."
    ensure_venv || return 1
    /etc/mongodb/venv/bin/python /etc/mongodb/data/jobs_parts_init.py
}

# Function to update the materials to default stored in the csv
Update_Materials(){
    echo "Updating or reseting the materials to default..."
    ensure_venv || return 1
    /etc/mongodb/venv/bin/python /etc/mongodb/data/upload_materials.py
}

############################################################
############################################################
# Main program                                             #
############################################################
############################################################

if [[ $(id -u) -ne 0 ]] ; then echo "Please run ssUpgrade.sh as sudo" ; exit 1 ; fi

## Set default variables
# Source the env.sh file
if [[ -f "$SCRIPT_DIR/env.sh" ]]; then
    set -a
    # shellcheck disable=SC1091  # env.sh is per saw; not linted here
    source "$SCRIPT_DIR/env.sh"
    set +a
else
    echo "env.sh file not found. Using default values."
    Afg_File="SmartSaw_DC_HA.afg"
    Json_File="SmartSaw_alarms.json"
    Device_File="SmartSaw_DC_HA.xml"
    Serial_Number="SmartSaw"
    DevCTL_File="devctl_json_config.json"
fi

run_update_adapter=false
run_update_agent=false
run_update_mqtt_broker=false
run_update_mqtt_bridge=false
run_update_ods=false
run_update_devctl=false
run_update_mongodb=false
run_update_materials=false
run_init_jp=false
run_full_update=false
run_replace_certs=false
bridge_flag_given=false

# sha256 of each bridge certificate as last copied from the repo (see sync_certs)
CERTS_RECORD=/etc/mqtt/certs-from-repo.sha256

#####################################################
# Process the input options. Add options as needed. #
#####################################################

validate_args "$@" || { Help; exit 1; }

# Get the options
while getopts ":a:j:d:c:u:AbBRhmi" option; do
    case ${option} in
        h) # display Help
            Help
            exit;;
        A) # Update All Containers
            run_full_update=true;;
        a) # Enter an AFG file name and update the adapter
            Afg_File="$OPTARG"
            run_update_adapter=true
            [[ -f "$SCRIPT_DIR/env.sh" ]] && sed -i "s|^export Afg_File=.*|export Afg_File=\"$Afg_File\"|" "$SCRIPT_DIR/env.sh";;
        j) # Enter JSON file name and update the adapter
            Json_File="$OPTARG"
            run_update_adapter=true
            [[ -f "$SCRIPT_DIR/env.sh" ]] && sed -i "s|^export Json_File=.*|export Json_File=\"$Json_File\"|" "$SCRIPT_DIR/env.sh";;
        d) # Enter a Device file name and update the agent
            Device_File="$OPTARG"
            run_update_agent=true
            [[ -f "$SCRIPT_DIR/env.sh" ]] && sed -i "s|^export Device_File=.*|export Device_File=\"$Device_File\"|" "$SCRIPT_DIR/env.sh";;
        c) # Enter a Device control file name and update devctl
            DevCTL_File="$OPTARG"
            run_update_devctl=true
            [[ -f "$SCRIPT_DIR/env.sh" ]] && sed -i "s|^export DevCTL_File=.*|export DevCTL_File=\"$DevCTL_File\"|" "$SCRIPT_DIR/env.sh";;
        u) # Enter a serial number for the UUID
            Serial_Number="$OPTARG"
            [[ -f "$SCRIPT_DIR/env.sh" ]] && sed -i "s|^export Serial_Number=.*|export Serial_Number=\"$Serial_Number\"|" "$SCRIPT_DIR/env.sh"
            # Serial changes must propagate to all configs; trigger a full update
            run_full_update=true;;
        m) # Update Mongodb materials
            run_update_materials=true;;
        i) # Init Mongodb jobs and parts
            run_init_jp=true;;
        b) # Enable MQTT Bridge and redeploy the broker config
            run_update_mqtt_bridge=true
            run_update_mqtt_broker=true
            Use_MQTT_Bridge=true
            bridge_flag_given=true
            save_env_setting "$SCRIPT_DIR/env.sh" Use_MQTT_Bridge true
            ;;
        B) # Disable MQTT Bridge and redeploy the standard broker config
            run_update_mqtt_bridge=false
            run_update_mqtt_broker=true
            Use_MQTT_Bridge=false
            bridge_flag_given=true
            save_env_setting "$SCRIPT_DIR/env.sh" Use_MQTT_Bridge false
            ;;
        R) # Replace bridge certificates changed on this IPC with the repo's
            run_replace_certs=true;;
        \?) # Invalid option
            echo "ERROR[1] - Invalid option chosen: -$OPTARG"
            echo "Use -h for help and list of valid options"
            Help
            exit 1;;
    esac
done

# Check for any remaining unprocessed arguments that might be malformed options
shift "$((OPTIND-1))"
if [[ $# -gt 0 ]]; then
    for remaining_arg in "$@"; do
        if [[ "$remaining_arg" =~ ^[A-Za-z]$ ]]; then
            echo "ERROR[1] - Unrecognized argument '$remaining_arg'"
            echo "Did you mean to use '-$remaining_arg'?"
            echo "Check for spaces between dash and option letters"
            Help
            exit 1
        fi
    done
fi

# Arguments are parsed and valid. Nothing below this point is safe to run
# concurrently with another install/upgrade/clean, so take the lock before
# the first mutation (apt, docker, systemd, or any write under /etc).
acquire_upgrade_lock upgrade

# Expand a full-update request into individual component flags
if [[ "$run_full_update" == true ]]; then
    run_update_mqtt_broker=true
    run_update_adapter=true
    run_update_agent=true
    run_update_ods=true
    run_update_devctl=true
    run_update_mongodb=true
fi

# Bridge mode on a full update (-A, -u) without -b or -B:
#  - env.sh says "true": use the bridge.
#  - otherwise, if the live mosquitto.conf is a bridge config, keep the bridge
#    and save "true" in env.sh. "false" is also the repo's default, so it can't
#    tell a saw that chose no bridge from one whose bridge was set up by hand
#    or before the choice was saved. Only -B turns a running bridge off.
if [[ "$run_full_update" == true ]] && [[ "$bridge_flag_given" != true ]]; then
    if [[ "${Use_MQTT_Bridge:-false}" == "true" ]]; then
        run_update_mqtt_bridge=true
    elif mqtt_conf_is_bridge; then
        echo "The live MQTT config (/etc/mqtt/config/mosquitto.conf) is a bridge; keeping the bridge"
        echo "  and saving Use_MQTT_Bridge=\"true\" in env.sh. Run ssUpgrade.sh -B to turn the bridge off."
        run_update_mqtt_bridge=true
        Use_MQTT_Bridge=true
        save_env_setting "$SCRIPT_DIR/env.sh" Use_MQTT_Bridge true
    fi
fi

# Require Docker Compose v2 - install if not present
if ! docker compose version &> /dev/null; then
    echo "Docker Compose v2 not found, installing docker-compose-v2..."
    apt update --fix-missing && apt install -y docker-compose-v2 --fix-missing
    apt clean
    if ! docker compose version &> /dev/null; then
        echo "ERROR: Failed to install docker-compose-v2. Please install it manually: apt install docker-compose-v2"
        exit 1
    fi
fi

# Stop before changing anything if docker-compose.yml does not parse
check_compose_file || exit 1

# check if install or upgrade
if [[ ! -f /etc/mtconnect/config/agent.cfg ]]; then
    echo 'ERROR: System appears not to be installed (/etc/mtconnect/config/agent.cfg missing).'
    echo 'Run ssInstall.sh to install, then use ssUpgrade.sh for updates.'
    exit 1
fi

echo 'MTConnect agent.cfg found, continuing upgrade...'

echo ""

# The native adapter (hemadapter.service) is a leftover from before the adapter
# moved into Docker (mtc_adapter). Where it is still enabled it polls the PLC a
# second time and serves a feed nothing reads (port 2221), so stop it and keep
# it from starting at boot. Its unit file and program are left in place:
# 'sudo systemctl enable --now hemadapter' brings it back.
if service_exists hemadapter; then
    if systemctl is-enabled --quiet hemadapter 2>/dev/null || systemctl is-active --quiet hemadapter; then
        echo "Disabling the legacy hemadapter systemd service (the adapter runs in Docker as mtc_adapter)..."
        systemctl disable --now hemadapter || echo "WARNING: could not disable hemadapter.service"
    fi
fi

# check if systemd services are running
if systemctl is-active --quiet adapter || systemctl is-active --quiet ods || systemctl is-active --quiet mongod; then
    echo "Adapter, ODS and/or Mongodb is running as a systemd service, stopping the systemd services..."
    echo " -- Recommend running 'sudo bash ssClean.sh -d' to disable the daemons for future updates"
    systemctl stop adapter
    systemctl stop ods
    systemctl stop mongod
fi

###############################################
# Continue Main program                       #
###############################################

echo "Printing the options..."
echo "Update Adapter set to run = "$run_update_adapter
echo "Update MTConnect Agent set to run = "$run_update_agent
echo "Update MQTT Broker set to run = "$run_update_mqtt_broker
echo "Update MQTT Bridge set to run = "$run_update_mqtt_bridge
echo "Update ODS set to run = "$run_update_ods
echo "Update Devctl set to run = "$run_update_devctl
echo "Update Mongodb set to run = "$run_update_mongodb
echo "Update Materials set to run = "$run_update_materials
echo "Init Jobs and Parts set to run = "$run_init_jp
echo "Docker Compose Version = 2"
echo ""

echo "Printing the settings..."
echo "AFG file = $Afg_File"
echo "JSON file = $Json_File"
echo "MTConnect Agent file = $Device_File"
echo "MTConnect UUID = HEMSaw-$Serial_Number"
echo "Device Control file = $DevCTL_File"
echo ""

# check if files are correct
if [[ ! -f ./agent/config/devices/$Device_File ]]; then
    echo 'ERROR[1] - MTConnect device file not found, check file name! Exiting install...'
    echo "Available MTConnect Device files..."
    ls agent/config/devices
    exit 1
fi
if [[ ! -f ./adapter/config/$Afg_File ]]; then
    echo 'ERROR[1] - Adapter config file not found, check file name! Exiting install...'
    echo "Available Adapter config files..."
    ls adapter/config
    exit 1
fi
if [[ ! -f ./adapter/data/$Json_File ]]; then
    echo 'ERROR[1] - Adapter alarm json file not found, check file name! Exiting install...'
    echo "Available Adapter alarm json files..."
    ls adapter/data
    exit 1
fi
if [[ ! -f ./devctl/config/$DevCTL_File ]]; then
    echo 'ERROR[1] - Device Control file not found, check file name! Exiting install...'
    echo "Available Device Control files..."
    ls devctl/config
    exit 1
fi

# Pull images while the old containers are still running, so a failed pull
# (no network, or a pinned tag that is not published) leaves the saw running.
if service_exists docker; then
    echo "Pulling Docker images..."
    if ! docker compose pull; then
        echo "ERROR: 'docker compose pull' failed; nothing was changed and the containers are still running." >&2
        exit 1
    fi
fi

# Shutdown any old Docker containers before updating files
if service_exists docker; then
    echo "Shutting down any old Docker containers"
    if ! docker compose down; then
        echo "ERROR: 'docker compose down' failed; no files were updated." >&2
        exit 1
    fi
fi
echo ""

cleanup_on_interrupt() {
    echo "Interrupted — terminating background updates..." >&2
    if [ "${#PIDS[@]}" -gt 0 ]; then
        for pid in "${PIDS[@]}"; do
            kill "$pid" 2>/dev/null || true
        done
        wait 2>/dev/null || true
    fi
    exit 130
}
trap 'cleanup_on_interrupt' INT TERM

# Run update functions in parallel
declare -A PIDS=()
if [[ "$run_update_adapter" == true ]]; then
    Update_Adapter &
    PIDS[adapter]=$!
fi
if [[ "$run_update_agent" == true ]]; then
    Update_Agent &
    PIDS[agent]=$!
fi
if [[ "$run_update_mqtt_broker" == true ]] || [[ "$run_update_mqtt_bridge" == true ]]; then
    Update_MQTT_Broker &
    PIDS[mqtt]=$!
fi
if [[ "$run_update_ods" == true ]]; then
    Update_ODS &
    PIDS[ods]=$!
fi
if [[ "$run_update_devctl" == true ]]; then
    Update_Devctl &
    PIDS[devctl]=$!
fi
if [[ "$run_update_mongodb" == true ]]; then
    Update_Mongodb &
    PIDS[mongodb]=$!
fi

# Wait for all background processes to complete
failed=0
for name in "${!PIDS[@]}"; do
    if ! wait "${PIDS[$name]}"; then
        echo "ERROR: $name update failed" >&2
        failed=1
    else
        echo "$name update completed"
    fi
done
(( failed )) && exit 1

echo ""
# Run devctl only if the broker config now deployed is a bridge (see
# apply_devctl_scale in lib.sh). Decided here, after the broker update, because
# -A and -u can keep a running bridge that env.sh does not record.
apply_devctl_scale || echo "WARNING: could not write .env; devctl keeps its previous setting." >&2

# Run Docker after all updates
RunDocker

echo ""
# These operations are sequential as they depend on the running containers
if [[ "$run_init_jp" == true ]]; then
    Init_Jobs_Parts
fi
if [[ "$run_update_materials" == true ]]; then
    Update_Materials
fi

echo ""
echo "Check to verify containers are running:"

# Project-scoped pruning: only remove dangling images and unused volumes
# created by this project's compose stack. Safer if other Docker projects
# are ever added to the host.
echo "Pruning dangling images from this project..."
if docker image prune --filter "dangling=true" --force > /dev/null; then
    echo "Dangling image pruning completed successfully"
else
    echo "No dangling images to prune or pruning failed"
fi

echo "Pruning unused Docker volumes..."
if docker volume prune --force > /dev/null; then
    echo "Volume pruning completed successfully"
else
    echo "No volumes to prune or pruning failed"
fi

docker ps
