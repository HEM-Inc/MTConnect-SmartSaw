# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
For build level release notes see https://github.com/mtconnect/cppagent/

---

## Types of changes

### `Added` for new features.

### `Changed` for changes in existing functionality.

### `Deprecated` for soon-to-be removed features.

### `Removed` for now removed features.

### `Fixed` for any bug fixes.

### `Security` in case of vulnerabilities.

---

## [Unreleased]

### Added

- `dashService.sh -I`/`-U` prepares the IPC Dashboard's Agent Chat (bring-your-own AI key):
  - Adds the service user to the `adm` group, so the dashboard can read the journal and `/var/log` without sudo. It applies at the next dashboard restart.
  - Creates the key-storage credential `/etc/credstore.encrypted/ipc-dashboard-ai.cred` (32 random bytes encrypted by `systemd-creds`; directory `0700`, file `0600`, root) and installs `/usr/local/lib/ipc-dashboard/ai-credential.sh`, which the unit runs as root before each start (`ExecStartPre=-+`, failure ignored) to decrypt it into `/run/ipc-dashboard/ai.key` (`RuntimeDirectory=ipc-dashboard`, `0700`), plus `Environment=IPC_DASHBOARD_AI_PROTECTION=tpm+disk|disk`. The dashboard encrypts the customer's AI key with it, so the key never leaves the IPC except in requests to the chosen provider. With a working TPM 2.0 the credential needs both this disk's host key and the TPM; otherwise the host key alone. Where the IPC has a TPM but `systemd-creds has-tpm2` says `partial`, the TSS2 libraries (`libtss2-esys-3.0.2-0t64`, `libtss2-rc0t64`, `libtss2-mu-4.0.1-0t64`, or `tpm2-tools` as a fallback) are installed first.
  - An existing credential is never replaced, since that would orphan the saved key. `--reset-ai-credential` replaces it; the AI key must then be entered again. A BIOS reset or firmware update can clear a firmware TPM: the helper then writes `/run/ipc-dashboard/ai.error` (`decrypt-failed`) instead of the key, the dashboard still starts, and only Agent Chat asks for the key again. `LoadCredentialEncrypted=` is not used because systemd refuses to start the whole unit when it can't decrypt.
  - Where `systemd-creds` is missing (Ubuntu 20.04 has systemd 245, 22.04 has 249) or can't create the credential, the 32 bytes go in a root-only file instead, `/etc/ipc-dashboard/ai-key` (directory `0700`, file `0600`, root), which the helper hands over the same way. A key file made this way stays in use after an upgrade to 24.04.
  - The help text and messages say `sudo bash dashService.sh`: the script is not executable in the repo.

- `ssUpgrade.sh -R`: with the bridge (`-b`, or `-A`/`-u` with the bridge on), also replace certificates in `/etc/mqtt/certs` that were changed on the IPC with the repo's `mqtt/certs`. Files only on the IPC are always kept.

### Changed

- devctl runs only when the MQTT bridge is on (`Use_MQTT_Bridge="true"`). Everything devctl does goes through the bridge to SmartSaw Connect, so with the bridge off nothing answered it and its material sync logged `Response message not received,wait time out` and `Material sync poller send and receive sync message failed` every 3 minutes. `docker-compose.yml` now sets devctl's `scale` from `DEVCTL_SCALE` (default 1), and `ssInstall.sh` and `ssUpgrade.sh` write `DEVCTL_SCALE=1` or `0` to `.env` next to it (other lines in `.env` are kept), from whether the broker config they just deployed to `/etc/mqtt/config/mosquitto.conf` is a bridge. That follows `-b`/`-B` and `Use_MQTT_Bridge`, and also a running bridge that `-A`/`-u` kept. Every `docker compose` command run in that folder, by the scripts or by hand, reads `.env`, so devctl stays as the last install or upgrade set it; with `0`, `docker compose up` stops and removes a running devctl. Without `.env` (a saw that has pulled this change but not run `ssUpgrade` since) devctl runs as before. After a restart the scripts show devctl's logs only when it runs. The devctl config is still installed in both modes, so `ssUpgrade.sh -b` can start it later.
- devctl now logs at `info` (`devctl/config/devctl_json_config.json`), not `debug`, and the bridged Mosquitto config (`mqtt/config/mosq_bridge.conf`) drops `log_type all` for Mosquitto's default (error, warning, notice, information). Both wrote far more to the eMMC than normal running needs; raise them only while troubleshooting. Takes effect on the next ssUpgrade.
- Reverted the MTConnect schema from 2.8 to 2.7 in `agent.cfg` and all device XML config files. MTConnect has published 2.8 only as JSON schema; `MTConnectDevices_2.8.xsd` does not exist (404), so the 2.8 `schemaLocation` could not be validated.
- Adapter AFGs now send `* mtconnectVersion: 2.7` (was 2.3) to match the agent schema.
- The five default AFGs (`DC_HA`, `DC_HM`, `DC_SA`, `DC_SM`, `VT_HA`) start with a comment banner saying each is a general PLC tag mapping, not machine specific, with model and machine specifications in the agent device XML chosen with `-d`. They also set `vendor: omron`, so the Go adapter 2.x logs a warning when the device at `plc_host` is not an Omron PLC; the C++ 1.x adapter logs one "Invalid configuration ID" warning for it at startup and ignores it. No other settings changed.
- The five default AFGs send `saw_serial_number` through the adapter's `serial_number()` function (`saw_serial_number = serial_number(input = gMachineInformation.Serial)`), so they now need smartsaw-adapter 2.1.0 or later; an older adapter refuses to start with "function not found". The agent reads `SERIAL_NUMBER` as an integer, so it cut a rebuilt saw's serial such as `12564289R17` to `12564289` and logged "cannot convert string '' to integer" for an empty one. The adapter now sends the leading digits, or `UNAVAILABLE` when there are none, and logs each such serial once. `cmd_serial_number` and `cmd_uuid` still use the raw serial. Saws on `smartsaw-adapter:2` get 2.1.0 from Watchtower; the AFG change reaches them through `ssUpgrade`.
- HEMSaw images are pinned instead of `:latest`: `smartsaw-adapter:2`, `mtconnect:2.8`, `mosquitto:2.1`, `ods:1.2`, `devctl:1.5`. Watchtower now updates a saw only within the pinned tag, so it takes patch releases automatically, and a new minor (a new major for the adapter) reaches a saw only through `ssUpgrade`, which also copies the configs that version needs. Before, Watchtower moved every saw to each image's newest `:latest`, still running the configs from its last `ssUpgrade`, in combinations of versions that had not been tested together.
- Watchtower also checks for updates when it starts (`WATCHTOWER_UPDATE_ON_START=true`). Machines that are powered off every night were never on at 03:00, so they never received updates.

### Fixed

- `dashService.sh`: the docker group check no longer reads the output of `id -nG` through a pipe into `grep -q`, which under `set -o pipefail` could report a failure when `grep` exited early.
- `discrete="FALSE"` on `saw_maintenance_list` changed to `discrete="false"` in all device XMLs (invalid xs:boolean).
- `SmartSaw_DC22A-SCT.xml`: corrected the `xmlns:xsi` namespace (`http:://` typo).
- All 23 device XMLs now validate against `MTConnectDevices_2.7_1.0.xsd`.
- `agent.cfg` MqttService topics use `[device]` instead of `#` (e.g. `mtconnect/probe/[device]`). The agent appends the device UUID to a topic without `[device]`, so it published to `mtconnect/probe/#/<uuid>`; `#` is not allowed in a publish topic and mosquitto disconnected the `mtc_agent` client every 5 s ("malformed packet"), so nothing reached the `mtconnect/` topics.
- `agent.cfg` sets `MqttQOS = 1` instead of `at_least_once`. The agent reads the option as a number and logged `Cannot convert option at_least_once: stoi` at startup; it fell back to its default of 1, so delivery (QoS 1, at least once) is unchanged.
- IPC dashboard `deployment_path` defaults to `..` (the install directory, resolved from the dashboard's working directory) instead of `~/MTConnect-SmartSaw`. Machines cloned anywhere else, such as `~/mtconnect`, failed at startup with `Deployment path not configured in config` after a dashboard update.
- `ssUpgrade.sh -a`, `-j`, `-d` and `-c` now update the component that uses the file (adapter for `-a`/`-j`, agent for `-d`, devctl for `-c`). They only recorded the file name in `env.sh`, so without `-A` the script restarted every container and copied nothing. This is what the IPC dashboard's Restart System runs when files are selected.
- Watchtower uses `nickfedor/watchtower:1.24.3`, the maintained fork of `containrrr/watchtower`. `containrrr/watchtower` is no longer maintained and always uses Docker API 1.25, which Docker 29 rejects (`client version 1.25 is too old. Minimum supported API version is 1.44`), so watchtower restarted in a loop and no nightly image updates ran. The fork negotiates the API version with each machine's Docker, so it works on both older and newer Docker. The `WATCHTOWER_*` settings and `com.centurylinklabs.watchtower.enable` labels are unchanged.
- Watchtower's 03:00 schedule runs at 03:00 local time. The compose mounted `/etc/timezone`, which watchtower does not read, so the schedule ran at 03:00 UTC (10–11 PM Eastern, 7–8 PM Pacific), during second shift at some shops. It now mounts `/etc/localtime`.
- `ssUpgrade.sh` stops when `docker-compose.yml` is invalid or a `docker compose` step fails. Before, it kept going: with conflict markers left in the compose file by `git pull`/`git stash pop`, every `docker compose` command failed with `yaml: line 10: could not find expected ':'`, yet the script copied the new configs to `/etc`, reported each component "update completed", and left the old containers running on the new configs. It now checks the file (`docker compose config`) before changing anything, pulls images while the old containers are still running (a failed pull leaves the saw as it was), and exits non-zero if `down` or `up` fails.
- Watchtower no longer stops for good after a restart. With `WATCHTOWER_ROLLING_RESTART=true`, `nickfedor/watchtower` refuses to run when a watched container has `depends_on` (`mtc_agent`, `devctl`, `ods`): it logged `Rolling restart compatibility validation failed`, exited, and set its own restart policy to `no`, so no updates ran until someone started it again. The compose now sets `WATCHTOWER_USE_COMPOSE_DEPENDS_ON=false`, so Watchtower ignores `depends_on` and keeps restarting one container at a time; Compose still uses `depends_on` for start order. When Watchtower updates the adapter or mosquitto it no longer restarts `mtc_agent` with it; the agent reconnects. A stopped Watchtower comes back with `docker compose up -d watchtower` or the next `ssUpgrade`.
- Watchtower starts after the containers it watches (`depends_on`). It started first, so the update-on-start check found no containers (`scanned=0`) and updated nothing at boot.
- `ssUpgrade.sh -b` and `-B` now update the MQTT broker. `-B` only set `Use_MQTT_Bridge="false"` in `env.sh`; without `-A` the deployed `mosquitto.conf` kept the bridge connection, so the bridge stayed on. `-B` now redeploys the standard `mosquitto.conf`, and `-b` the bridge config.
- `ssUpgrade.sh` no longer deletes the ODS log files. ODS writes them to `log/` in `/etc/ods/config` (its working directory), so the folder always differed from the repo's and every `-A` ran `rm -rf /etc/ods/config`. The comparison now leaves out `log/`, and an update replaces the other files and keeps `log/`.
- `ssUpgrade.sh -A` and `-u` no longer turn off an MQTT bridge that is running. `Use_MQTT_Bridge="false"` is also the repo default, so it can't tell a saw that chose no bridge from one whose bridge was set up by hand or before the choice was saved. Now, without `-b` or `-B`: `"true"` in env.sh means the bridge; otherwise, if the live `/etc/mqtt/config/mosquitto.conf` has an active `connection` line, the bridge is kept and `"true"` is saved in env.sh. Only `-B` turns a bridge off.
- `ssUpgrade.sh` in bridge mode no longer replaces `/etc/mqtt/certs` with the repo's `mqtt/certs` whenever they differ, which deleted site-specific certificates. Files only on the IPC are kept and missing repo files are added. A file that differs is replaced only if the IPC still has the copy ssUpgrade installed last time (recorded in `/etc/mqtt/certs-from-repo.sha256`, outside the folder mounted into Mosquitto), so certificates HEM changes in the repo still arrive. A certificate changed on the IPC is kept and reported unless `-R` is given. On the first run after this change, a certificate that already differs from the repo's counts as the IPC's own.
- `ssUpgrade.sh` in bridge mode always rewrites `mosquitto.conf` and its client IDs. A bridge config copied by hand (identical to `mosq_bridge.conf`, without client IDs) counted as up to date, so it never got client IDs and `-u` did not change them.
- `ssUpgrade.sh` and `lib.sh` pass shellcheck (quoting, `cp -R`, one `&& ||` written as `if`).

# [Released]

## [4.2.2] - 2026/09/07 - max harris

### Changed

- Bumped MTConnect schema from 2.7 to 2.8 in `agent.cfg` and all device XML config files.
- Generalized the LICENSE to cover monitoring of any machine or equipment, clarified licensing/payment terms, corrected typos, and added a section disclosing third-party and open-source component licenses.
- Moved `acquire_upgrade_lock` in `ssInstall.sh` and `ssUpgrade.sh` to run after argument parsing and before the first mutation. `ssUpgrade.sh` previously locked after the `docker-compose-v2` bootstrap; `ssInstall.sh` locked before the root check and ran the legacy-daemon teardown on `-h`.
- A blocked install/upgrade/clean now reports the holding operation, pid, and start time instead of a bare "in progress" message.

### Fixed

- `ssClean.sh` now acquires `/var/lock/HEMsaw-mtconnect.lock` before an uninstall, so a dashboard or CLI clean can no longer delete `/etc/*` trees or tear down Docker Compose state during an in-flight install or upgrade. `-L` log repair stays outside the lock.

## [4.2.1] - 2026/08/19 - emprarthanak

### Changed

- Updated IPC Dashboard service management script with safer binary updates, service user ownership handling, and restricted restart permissions
- Added binary release repository configuration in IPC Dashboard config

## [4.2.0] - 2026/07/23 - emprarthanak

### Added

- Added IPC Dashboard service management script, service file and configs 

## [4.1.0] - 2026/06/19 - emnidhish

### Changed

- Added new topics to devctl configuration to support heartbeat feature.

## [4.0.0] - 2026/06/04 - max harris

### Added

- Added IPC Dashboard — a FastAPI-based web dashboard for local management of the SmartSaw IPC.
  - Real-time Docker container status via browser UI
  - Web-based control for install, upgrade, and clean operations
  - User authentication with role-based access control
  - Certificate download for MQTT TLS bridge setup
  - Server-Sent Events (SSE) for live status updates
  - Runs as a Docker container on port 8000
- Added `ipc_dashboard/` directory containing backend (FastAPI), frontend (HTML/JS/CSS), and service management (`dashService.sh`).
- Added IPC Dashboard Control page with full frontend implementation: setup, logs, clean, and updateConfig views.
- Added IPC Dashboard backend API modules: install (`beapi_ipcinstall`), clean (`beapi_ipcclean`), logs (`beapi_ipclogs`), file manager (`beapi_filemanager`), and IPC manager (`beapi_ipcmanager`).
- Added IPC Dashboard timezone modal and certificate download on the Security page.
- Added security headers to the IPC Dashboard FastAPI backend.
- Added CIP protocol support to SmartSaw adapter configs to match adapter 1.7.0, with backward-compatible Sysmac platform configuration.
- Added exclusive `flock` lock on `/var/lock/HEMsaw-mtconnect.lock` in `ssInstall.sh` and `ssUpgrade.sh` to prevent concurrent invocations from CLI or the IPC Dashboard.
- Added `SIGINT`/`SIGTERM` trap in `ssUpgrade.sh` to kill background update jobs before releasing the lock, preventing partial upgrades.
- Added container exclude support (`-x`) and persistent `Use_MQTT_Bridge` env variable for MQTT bridge preference across installs and upgrades.
- Added architecture decision records in `docs/adr/` (ADR-0001: preserve MongoDB data on install; ADR-0002: single-instance lock; ADR-0003: no conditional upgrade-to-install fallback) and domain glossary in `docs/CONTEXT.md`.

### Changed

- Bumped MTConnect schema from 2.5 to 2.7 in `agent.cfg` and all device XML config files.
- Changed schema namespace URLs from HTTPS to HTTP across all device config files.
- Migrated IPC Dashboard from a host-level systemd service to a Docker container.
- `ssUpgrade.sh` `-u` flag now triggers a full stack update; deprecated `-v` flag removed.
- Refactored `ssInstall.sh`, `ssUpgrade.sh`, and `ssClean.sh` to use shared `lib.sh` with centralized CLI argument validation and MQTT bridge detection logic.
- Replaced `rsync` with `rm + cp` in upgrade scripts for more predictable file replacement.
- Updated MQTT TLS certificates.

### Fixed

- `InstallMongodb()` now preserves `/etc/mongodb/data/db/` (production data) during upgrades and reinstalls, preventing accidental data loss.
- Removed automatic fallback from `ssUpgrade` to `ssInstall` when `agent.cfg` is missing, preventing surprise full reinstalls during selective upgrades.
- Fixed shell script path quoting in `ssInstall.sh` and `ssUpgrade.sh`.
- Fixed `cp` globbing to include hidden files (`cp -r dir/.` instead of `dir/*`) during upgrade.
- Fixed `update_agent_cfg` to handle a missing `Devices` line.
- Fixed `ssClean.sh` error message that referenced the wrong script name.

## [3.3.0] - 2026/01/08 - maxharris

### Added

- Added saw_maintenance_list to the Adapter AFG.
- Added saw_maintenance_list to the Agent XML.
- Added TLS support for MQTT bridge on 8883.

## [3.2.0] - 2025/10/15 - emkarthikb

### Added

- Added Devctl logging configuration via the configuration file.

## [3.1.2] - 2025/05/27 - Max Harris

### Added

- Added a check to auto-detect the docker-compose version and a way to force a specific version.

## [3.1.1] - 2025/05/02 - emkarthikb

### Fixed

- Fixed Devctl config file json syntax issue

## [3.1.0] - 2025/04/29 - emprarthanak

### Added

- logs folder added to devctl

## [3.0.0] - 2025/03/25 - Max Harris

### Changed

- Refactored the ssUpgrade.sh and ssInstall.sh scripts to nativly support the new docker-compose v2 commands by auto-detecting the docker-compose version.
- Refactored the ssUpgrade.sh script to run in parallel

### Deprecated

- Removed the -1 and -2 options in the ssUpgrade.sh, ssInstall.sh, and ssClean.sh scripts

## [2.3.3] - 2024/12/26 - Max Harris

### Fixed

- Removed the XML formatting that was created from Zed. This broke the Agent XML Parser.

## [2.3.2] - 2024/12/17 - Max Harris

### Added

- Model name added to agent device xml

## [2.3.1] - 2024/12/12 - Max Harris

### Fixed

- Corrected a mistake of what line is being updated on the sed for the devctl file

### Changed

- Updated Readme to add -c option

## [2.3.0] - 2024/12/11 - emprarthanak

### Added

- Jira ID - EP7US23TS4
  - Devctl(device control) container included within docker-compose.
  - 'devctl' directory containing configuration files.

### Changed

- Updated scripts to support docker-compose.
- Updated README.md file.

## [2.2.1] - 2024/10/09 - Max Harris

### Fixed

- Fixed the issue where it did not default the run_init_jp to false so init ran all the time.

## [2.2.0] - 2024/10/09 - Max Harris

### Added

- A way to init the jobs and parts DB on the upgrade, the install will auto clear the databases.

## [2.1.5] - 2024/10/08 - Max Harris

### Changed

- Modified the agent devices to have an a0 axis specification and extended the a0 axis dimension to the workenvelope.

## [2.1.4] - 2024/10/07 - Max Harris

### Added

- Check to see if the file names are there before running or exit with an error code.

## [2.1.3] - 2024/09/30 - Max Harris

### Changed

- Replace the device file device uuid line 11 insted of adding additional line which needed commenting out of the origional line.

## [2.1.2] - 2024/09/29 - Max Harris

### Added

- Added the ability to remember the last overwrite command (-a,-u,-d,-j) to the ssInstall and ssUpgrade bash files

## [2.1.1] - 2024/08/29 - Max Harris

### Changed

- Modified the bridge to set the uuid as the serial number declared in the env.sh or from the command line.

## [2.1.0] - 2024/08/21 - Max Harris

### Added

- Added a env.sh file for defining the default env

## [2.0.0] - 2024/08/09 - Max Harris

### Changed

- Removed the individual update tags infavor of a full update with an env file
- Updated the readme

### Added

- Created a Source env.sh file for setting the default file names for the unique install.

## [1.4.0] - 2024/06/18 - emsumithn

### Added

- Jira ID: EP4US8
  - added message event data items configurations to afg files
  - added message event data items definition to device files
  - saw_service_status, saw_switch_status

### Changed

- Updated alarm Json data file of adapter

## [1.3.6] - 2024/06/12 - Max Harris

### Added

- add Clean log to the ssClean.sh bash script as -L

## [1.3.5] - 2024/05/15 - emsumithn

### Changed

- Updated configurations for condition functions in afg files
  - x0_axis_condition, z0_axis_condition, c0_axis_condition
  - communication_condition, hyd_low_level_cond, end_of_bar_cond

## [1.3.4] - 2024/05/14 - emsumithn

### Added

- Added adapter log folder support in scripts and docker compose

### Changed

- Updated README file

### Fixed

- Fixed adapter data folder file updates in ssUpgrade

## [1.3.3] - 2024/05/13 - Max Harris

### Added

- Added compatibility for the docker compose v2 commands (needed for Ubuntu 24.04)

## [1.3.2] - 2024/05/13 - Max Harris

### Fixed

- Fixed the adapter data folder call from ssInstall and ssUpgrade
- Updated the afg and device files to 2.3

## [1.3.1] - 2024/05/10 - emAdithyaShenoy

### Changed

- Jira Id: EP4US7
  - renamed mongod.conf.orig to mongod.conf

### Fixed

- corrected mongodb script to take custom configuration file

## [1.3.0] - 2024/05/09 - emsumithn

### Added

- Jira ID : EP4US3
  - Alarm JSON file to support generic function for Condition

### Changed

- Updated script to handle Alarm JSON File

## [1.2.3] - 2024/05/09 - Max Harris

### Fixed

- Corrected the volume issue for mongodb

## [1.2.2] - 2024/05/02 - Max Harris

### Changed

- Changed the localhost to use host.docker.internal as an extrahost for directing the host ipaddress - @MaxHarris

### Fixed

- Fixed duplicate material entry

## [1.2.1] - 2024/05/01 - Max Harris

### Added

- Upload the mongodb default material to upgrade and install script
- ssClean script removes the daemons with the -d command

### Changed

- Changed the port 9800 to 7878 (mtconnect default adapter port)

## [1.2.0] - 2024/04/29 - emAdithyaShenoy

### Added

- Jira Id: EP4US7
  - MongoDB container included within docker-compose.
  - 'mongodb' directory containing configuration files.

### Changed

- Updated scripts to support docker-compose.
- Updated README file.

## [1.1.0] - 2024/04/05 - emprarthanak

### Added

- Jira Id: EP4US1
  - ODS container included within docker-compose.
  - 'ods' directory containing configuration files.

### Changed

- Adapter from systemd to docker container.
  - Added adapter container to docker-compose.
- Updated scripts to support docker-compose.
- Update the adapter (HA, SA, SM) afg(s) for commands - @MaxHarris

## [1.0.1] - 2023/12/18 - Max Harris

### Added

- SmartSaw_DC30M-SCT.xml to the device file list.

## [1.0.0] - 2023/12/05 - Max Harris

### Added

- This is the intial revisioned release of the code.
