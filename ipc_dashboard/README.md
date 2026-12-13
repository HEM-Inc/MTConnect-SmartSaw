# IPC Dashboard

A FastAPI-based web management interface for the SmartSaw MTConnect IPC. The dashboard provides a browser-based alternative to running command-line scripts for managing Docker containers, viewing system status, and performing install/upgrade/clean operations.

**Status**: Optional (planned to become core in a future release)

---

## Table of Contents

- [Architecture](#architecture)
- [Features](#features)
- [Installation](#installation)
- [Service Management](#service-management)
- [Agent Chat key storage](#agent-chat-key-storage)
- [Configuration](#configuration)
- [API Endpoints](#api-endpoints)
- [Ports and Exposed Services](#ports-and-exposed-services)

---

## Architecture

The IPC Dashboard is a Python FastAPI application that runs as a **host-level systemd service**, not inside Docker. It communicates with the host Docker daemon and systemd to manage the MTConnect SmartSaw stack. It is deployed here as a prebuilt binary; the sections below describe the runtime behavior of that binary.

```
User Browser
    |           https://localhost:8000/ (TLS optional)
    |           http://localhost:8000/ (plain)
    ▼
[ IPC Dashboard ]
   FastAPI Backend (Python)
   ├── Static File Serving (frontend/)
   ├── API Routes (/api/*)
   │   ├── /api/auth/*       User authentication
   │   ├── /api/ipc/status   Container status
   │   ├── /api/ipc/upgrade  Upgrade/install operations
   │   ├── /api/cert/*       Certificate management
   │   └── /api/timezones    Timezone selection
   └── SSE Manager           Server-Sent Events for live status
    |
    ├─ Docker Socket (read-only) → Container inspection
    ├─ systemd → Service control (ipc-dashboard.service)
    └─ /etc/ filesystem → Config viewing (read-only)
```

### Source Code and Releases

The dashboard's application code (FastAPI backend and frontend) is **not maintained in this repository**. The source lives in the [`HEM-Inc/ipc-dashboard-release`](https://github.com/HEM-Inc/ipc-dashboard-release) repository, which also publishes prebuilt `ipc-dashboard` binary releases. This repo ships only the deployment pieces:

| Item | Path | Purpose |
|---|---|---|
| Install script | `dashService.sh` (repo root) | Downloads the binary, verifies its checksum, and manages the systemd service |
| Service template | `services/ipc-dashboard.service` | systemd unit template resolved at install time |
| Dashboard config | `config/backend_ipc_config.json` | Configuration consumed by the binary at runtime |

Binary versions, release notes, and reporting for dashboard bugs live in the release repository.

---

## Features

- **Real-time Container Status**: View all Docker containers (names, states, uptime, image versions) without running `docker ps`
- **System Control**: Trigger `ssInstall.sh`, `ssUpgrade.sh`, or `ssClean.sh` operations from the browser
- **Configuration Updates**: Change AFG, device XML, alarm JSON, and other configs through the web UI
- **Certificate Management**: Download MQTT CA, client certificate, and client key for bridge setup
- **User Authentication**: Role-based access with session cookies (HTTPOnly, Secure, SameSite)
- **Live Updates**: Server-Sent Events stream real-time container state changes
- **Timezone Support**: Configurable timezone for timestamps displayed in the UI

---

## Installation

The dashboard is **optional** in the current release. It is not installed automatically by `ssInstall.sh`.

### Prerequisites

- Ubuntu 20.04+ (or compatible Linux distribution)
- `curl` (used by `dashService.sh` to fetch releases; `jq`, used to verify them, is installed automatically via `apt` if missing)
- Docker and Docker Compose V2 installed

The IPC Dashboard is distributed as a prebuilt binary — there is no local Python source, `pyproject.toml`, or virtual environment to manage in this repo. `dashService.sh` downloads it automatically from `HEM-Inc/ipc-dashboard-release` on GitHub. Available versions and release notes are published there.

### Manual Install

```bash
cd /path/to/MTConnect-SmartSaw
sudo bash dashService.sh -U
```

This will:
1. Determine the service user/group to run as
2. Download the latest (or requested) `ipc-dashboard` binary release and verify its checksum
3. Set ownership on `ipc_dashboard/bin/` so the backend can self-update
4. Configure a restricted, passwordless `sudo systemctl restart ipc-dashboard.service` rule for the backend
5. Add the service user to the `adm` group, so the dashboard can read the journal and `/var/log` without sudo (applies at the next dashboard restart)
6. Create the Agent Chat key-storage credential if it doesn't exist yet (first installing the TPM libraries where the IPC has a TPM) and install the root helper that decrypts it at each start (see [Agent Chat key storage](#agent-chat-key-storage))
7. Generate and install `ipc-dashboard.service` to `/etc/systemd/system/`, then enable and start it

### Verify

```bash
sudo systemctl status ipc-dashboard
# or check that the login page loads (prints 200)
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8000/
```

Then open a browser to `http://<ipc-ip>:8000/`.

---

## Service Management

```bash
cd /path/to/MTConnect-SmartSaw

# Install / update service file and reload systemd
sudo bash dashService.sh -I

# Start
sudo bash dashService.sh -S

# Stop
sudo bash dashService.sh -T

# Restart
sudo bash dashService.sh -R

# Full update (install + restart)
sudo bash dashService.sh -U

# Display help
sudo bash dashService.sh -h
```

### systemd Unit File

The generated service (`/etc/systemd/system/ipc-dashboard.service`) runs:
- **User/Group**: `hemsaw`
- **Working Directory**: `ipc_dashboard/`
- **ExecStart**: `ipc_dashboard/bin/ipc-dashboard` (the downloaded binary)
- **Restart**: Always, with 5-second backoff
- **Logs**: Written to journald (`journalctl -u ipc-dashboard -f`)
- **Runtime directory**: `/run/ipc-dashboard` (`RuntimeDirectory=ipc-dashboard`, mode `0700`, owned by the service user, removed when the service stops)
- **Agent Chat credential**: only when the credential exists, two more lines:

  ```ini
  ExecStartPre=-+/usr/local/lib/ipc-dashboard/ai-credential.sh
  Environment=IPC_DASHBOARD_AI_PROTECTION=tpm+disk
  ```

  (`disk` instead of `tpm+disk` on an IPC without a working TPM). `+` runs the helper as root; `-` means its failure never stops the dashboard from starting. Without a credential both lines are left out and Agent Chat is unavailable.

---

## Agent Chat key storage

Agent Chat uses the customer's own AI provider key. The dashboard stores that key encrypted on the IPC, with a data key that systemd keeps for it as an encrypted credential. `dashService.sh -I`/`-U` sets this up as root:

| What | Where | Notes |
|---|---|---|
| Credential: 32 random bytes, encrypted by `systemd-creds` | `/etc/credstore.encrypted/ipc-dashboard-ai.cred` | Directory `0700 root`, file `0600 root`. Created once; never replaced on later runs. |
| Decrypt helper, run as root before each start | `/usr/local/lib/ipc-dashboard/ai-credential.sh` (`0755 root`) | Installed from `ipc_dashboard/services/ai-credential.sh` with the service user and credential path filled in. Writes `/run/ipc-dashboard/ai.key` (the data key, owned by the service user, `0400`), or on failure removes it and writes `/run/ipc-dashboard/ai.error` containing `decrypt-failed`. Always exits 0. |
| Fallback: 32 random bytes in a root-only file, where `systemd-creds` is missing (Ubuntu before 24.04) or fails | `/etc/ipc-dashboard/ai-key` | Directory `0700 root`, file `0600 root`. Readable only by root, like `systemd-creds`' own host key; the dashboard shows it as `disk`. Once made it stays in use, even after an upgrade to 24.04, because the stored AI key is sealed with it. |
| Protection used (`tpm+disk` or `disk`) | `/etc/credstore.encrypted/ipc-dashboard-ai.protection` | Passed to the dashboard as `IPC_DASHBOARD_AI_PROTECTION`; the settings pop-up shows it. |
| TPM libraries (only where `/dev/tpmrm0` exists and `systemd-creds has-tpm2` says `partial`) | `libtss2-esys-3.0.2-0t64`, `libtss2-rc0t64`, `libtss2-mu-4.0.1-0t64` via `apt-get` | The libraries systemd loads for the TPM. If those Ubuntu 24.04 names aren't available, `tpm2-tools` is installed instead, which pulls in the same libraries. |

- **Protection.** With a working TPM 2.0 the credential is sealed with this IPC's host key *and* its TPM (`--with-key=host+tpm2`, shown as `tpm+disk`). Without one it is sealed with the host key alone (`/var/lib/systemd/credential.secret`, readable only by root; shown as `disk`). Either way the data key is never written to disk in plain text and can't be decrypted on another machine, and the AI key it protects never leaves the IPC except in requests to the provider the customer chose. At each start the helper decrypts it into `/run/ipc-dashboard/ai.key` (memory-backed `tmpfs`, readable only by the service user, deleted when the service stops).
- **Ubuntu 20.04 and 22.04.** `systemd-creds` needs systemd 250 (20.04 has 245, 22.04 has 249). There `dashService.sh` prints `systemd-creds is not available (Ubuntu before 24.04): using a root-only key file.` and uses `/etc/ipc-dashboard/ai-key`. The same fallback is used on 24.04 if `systemd-creds` can't create the credential. `--reset-ai-credential` replaces either kind.
- **BIOS reset or firmware update.** On IPCs with a firmware TPM (Intel PTT, AMD fTPM), a BIOS reset or a BIOS/firmware update can clear the TPM. The credential then can't be decrypted and the stored AI key is lost: the helper writes `ai.error` instead of `ai.key`, the rest of the dashboard runs normally, and Agent Chat asks for the key again. `dashService.sh` also warns when it finds a credential that no longer decrypts, and says to reset it.
- **Reset.** To create a new credential, for example after the TPM was cleared:

  ```bash
  sudo bash dashService.sh -U --reset-ai-credential
  ```

  This replaces the credential, so the AI key saved in the dashboard can no longer be read: enter it again in the Agent Chat settings. Without `--reset-ai-credential` an existing credential is never replaced, because that would orphan the saved key.

---

## Configuration

### Backend Configuration

`config/backend_ipc_config.json`:

```json
{
    "deployment_path": "..",
    "binary_release_repository" : {
        "repo_name": "ipc-dashboard-release",
        "repo_owner": "HEM-Inc"
    },
    "name": "IPC Dashboard",
    "type": "fastapi",
    "timezone": "America/Chicago",
    "logger_config": {
        "logging_level": "INFO",
        "file_logging": "No"
    },
    "fastapi": {
        "enable": "Yes",
        "host": "0.0.0.0",
        "port": 8000,
        "domain_names": [],
        "security": {
            "enable": "No",
            "type": "ssl",
            "ca_file": "ipc_dashboard/certs/ca.crt",
            "cert_file": "ipc_dashboard/certs/server.crt",
            "key_file": "ipc_dashboard/certs/server.key"
        }
    },
    "certs": {
        "ca_cert_path": "/etc/mqtt/certs/ca.crt"
    }
}
```

`deployment_path` is the SmartSaw install directory (the one holding `env.sh`, `ssUpgrade.sh` and `ipc_dashboard/`). The default `..` is resolved against the dashboard's working directory, which the systemd unit installed by `dashService.sh` always sets to `<install dir>/ipc_dashboard`, so it points at the install directory wherever the repo was cloned (`~/mtconnect`, `~/MTConnect-SmartSaw`, ...). Leave it as `..` unless the dashboard is run some other way; an absolute path also works but has to match the machine, and editing it makes the file a local change that `git pull` can conflict on. If the path does not exist, the dashboard exits at startup with `Deployment path not configured in config`.

`binary_release_repository` is metadata only — `dashService.sh` pulls `ipc-dashboard` binary releases from a hardcoded `GITHUB_OWNER`/`GITHUB_REPO` (`HEM-Inc`/`ipc-dashboard-release`) at the top of the script, not from this file.

### User Credentials

The dashboard creates a `.env` file on first startup to store user credentials. This file is created at `ipc_dashboard/.env` and stores `bcrypt` hashed passwords.

Passwords are managed via the dashboard UI (Security page). There is no command-line password reset utility.

### Certificate Paths

For TLS bridge certificate download, ensure the following files exist on the host:
- `/etc/mqtt/certs/ca.crt`
- `/etc/mqtt/certs/client.crt`
- `/etc/mqtt/certs/client.key`

These paths are read by the dashboard backend and exposed through the `/api/cert/*` endpoints.

---

## API Endpoints

### Authentication

| Method | Endpoint | Description |
|---|---|---|
| POST | `/api/auth/login` | Authenticate and receive session cookie |
| POST | `/api/auth/logout` | Invalidate session |
| GET | `/api/auth/me` | Get current user profile |

### IPC Status

| Method | Endpoint | Auth Required | Description |
|---|---|---|---|
| GET | `/api/ipc/status` | Yes | Docker container summary |
| GET | `/api/ipc/status/stream` | Yes | SSE stream of container events |
| GET | `/api/ipc/logs` | Yes | Fetch container logs |

### IPC Upgrade / Operations

| Method | Endpoint | Auth Required | Description |
|---|---|---|---|
| POST | `/api/ipc/upgrade` | Admin | Run `ssUpgrade.sh` with options |
| POST | `/api/ipc/install` | Admin | Run `ssInstall.sh` with options |
| POST | `/api/ipc/clean` | Admin | Run `ssClean.sh` with options |

### Certificates

| Method | Endpoint | Auth Required | Description |
|---|---|---|---|
| GET | `/api/cert/ca` | Yes | Download CA certificate |
| GET | `/api/cert/client` | Yes | Download client certificate |
| GET | `/api/cert/key` | Yes | Download client private key |

### Utilities

| Method | Endpoint | Auth Required | Description |
|---|---|---|---|
| GET | `/api/timezones` | Yes | List available timezones |
| GET | `/api/timezones/valid` | Yes | Filtered timezone list |

### Web UI

| Method | Endpoint | Description |
|---|---|---|
| GET | `/` | Login page |
| GET | `/html/*` | Static dashboard pages |
| GET | `/js/*`, `/css/*`, `/images/*` | Frontend assets |

---

## Ports and Exposed Services

| Port | Protocol | Component | Access |
|---|---|---|---|
| 8000 | HTTP | IPC Dashboard FastAPI | Browser / API clients |
| 5000 | HTTP | MTConnect Agent | External clients |
| 7878 | TCP | HEMsaw Adapter SHDR | Internal (Agent → Adapter) |
| 9625 | HTTP | ODS REST API | Internal |
| 1883 | MQTT | Mosquitto Broker | Internal / Bridge |
| 8883 | MQTT-TLS | Mosquitto Broker (TLS) | Internal / Bridge |
| 27017 | TCP | MongoDB | Localhost only |

---

## Troubleshooting

- **Dashboard not reachable**
  - Check: `sudo systemctl status ipc-dashboard`
  - Verify port 8000 is open and not blocked by firewall
  - Check journal: `sudo journalctl -u ipc-dashboard -n 100`

- **Authentication errors**
  - Clear the `.env` file in `ipc_dashboard/` and restart to re-initialize default users
  - Ensure browser cookies are enabled (session cookie is required)

- **Certificate download fails**
  - Confirm files exist at `/etc/mqtt/certs/ca.crt`, `client.crt`, `client.key`
  - Verify file permissions allow read access for the `hemsaw` user

- **Container status not updating**
  - Confirm the dashboard user has permission to read the Docker socket
  - Verify Docker is running: `sudo docker ps`

- **Agent Chat says the stored AI key can no longer be read**
  - Check: `sudo cat /run/ipc-dashboard/ai.error` prints `decrypt-failed`, and `sudo journalctl -u ipc-dashboard -n 50` shows `ai-credential: ... could not be decrypted`
  - The TPM was probably cleared (BIOS reset or firmware update). Run `sudo bash dashService.sh -U --reset-ai-credential`, then enter the key again

- **Agent Chat is unavailable and there is no `/run/ipc-dashboard/ai.key` or `ai.error`**
  - Check the unit has the `ExecStartPre=-+/usr/local/lib/ipc-dashboard/ai-credential.sh` line (`systemctl cat ipc-dashboard`). If not, the credential doesn't exist yet or the IPC runs Ubuntu 22.04; run `sudo bash dashService.sh -U`

- **Agent Chat can't read the journal or `/var/log`**
  - Check `id hemsaw` lists `adm`; `dashService.sh -I`/`-U` adds it. Restart the dashboard afterwards (`sudo bash dashService.sh -R`)

- **Dashboard bugs or missing features**
  - The application source is not in this repo — report issues in the `HEM-Inc/ipc-dashboard-release` repository

## License

See the repository LICENSE file for details.
