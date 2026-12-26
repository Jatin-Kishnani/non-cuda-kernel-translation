---
description: RunPod workstation persistence rules for daily driving (Global Volume, Proton/Wine, packages, dotfiles, and agy state)
---

# Persistent Workstation Guidelines (RunPod + Global Volume)

You are operating inside a **RunPod GPU workstation** (`RTX PRO 6000`, KDE Plasma X11, Sunshine/Moonlight, NetBird) whose persistent storage is a **RunPod Global Volume** mounted at `/workspace` (`fuse.geesefs`, S3-backed FUSE).

**Treat persistence as a mandatory requirement for every configuration, install, or setup task.**

## 1. Storage Rules (Container NVMe vs `/workspace` S3 FUSE)

- **Ephemeral fast NVMe (`150 GB`):** `/`, `/home/dev`, `/opt`, `/usr`, `/etc` are **wiped on every pod stop or migration**.
- **Persistent Global Volume (`/workspace`):** Survives every pod stop and migration, but runs on **`fuse.geesefs` (S3 FUSE)**:
  - **GOOD on `/workspace`:** Source code, projects, downloads, archives (`.tar.zst`, `.zip`), read-mostly game/app data, scripts, configs, models/datasets.
  - **NEVER directly on `/workspace`:** Live SQLite WAL databases, Wine/Proton prefixes (`WINEPREFIX`), `wineserver` sockets, `apt` installs, or heavy random-write caches. They break or stall on S3 FUSE.

## 2. What Already Persists Automatically

`/usr/local/bin/save-state.sh` syncs state to `/workspace/.workstation/` (every 5 min, on shutdown, and every 60s for `agy` changes), and `/usr/local/bin/entrypoint.sh` restores it on boot:

| Component | Runtime Path (NVMe) | Persistent Store (`/workspace`) |
| :--- | :--- | :--- |
| **`agy` CLI** (auth, config, rules, MCPs, conversations) | `~/.gemini/`, `~/.config/antigravity/` | `/workspace/.workstation/agy-full-state.tar.zst` |
| **Proton-GE builds** | `~/.local/share/Steam/compatibilitytools.d/`, `/opt/proton-ge` | `/workspace/.workstation/proton/*.tar.{gz,zst}` |
| **Wine / Proton prefixes** | `/opt/local-data/prefixes/` (`~/.wine` → `prefixes/default`) | `/workspace/.workstation/wine-prefixes.tar.zst` (auto if `<= 4 GB`, always on `--force-wine` / shutdown) |
| **Winetricks download cache** | `~/.cache/winetricks` (symlink) | `/workspace/.workstation/winetricks-cache` |
| **Steam login & saves** | `~/.local/share/Steam/{config,userdata}` | `/workspace/.workstation/steam-state/` |
| **Lutris config & DB** | `~/.config/lutris/`, `~/.local/share/lutris/` | `/workspace/.workstation/lutris-state.tar.zst` |
| **Firefox profile** | `~/.mozilla/` | `/workspace/.workstation/firefox-profile.tar.zst` |
| **Sunshine & NetBird** | `~/.config/sunshine/`, `/var/lib/netbird/`, `/etc/netbird/` | `/workspace/sunshine/`, `/workspace/.workstation/netbird/` |
| **Custom boot hooks** | Executed on every pod boot | `/workspace/.workstation/init.d/*.sh` |
| **Shell customizations** | Sourced by `/home/dev/.bashrc` | `/workspace/.workstation/bashrc.local` |

## 3. Mandatory Procedures for Daily-Driving Tasks

### Configuring Games / Windows Apps with Proton-GE or Wine
1. **Never place a `WINEPREFIX` on `/workspace`.** Always place prefixes on NVMe under `/opt/local-data/prefixes/<name>` (or use the default `/opt/local-data/prefixes/default`).
2. **Launch with `proton-run`** (`/usr/local/bin/proton-run`), which wraps `umu-run` with `PROTONPATH=/opt/proton-ge` and NVIDIA NVAPI/DXVK/VKD3D env vars:
   ```bash
   proton-run --prefix <name> /path/to/app.exe
   ```
3. **Keep prefixes compact (`<= 4 GB`)** so they auto-sync and restore quickly:
   - Keep large game/app payloads outside `drive_c` — either unpacked under `/workspace/<folder>` (if read-mostly) or on NVMe under `/opt/local-data/<name>` archived with `workspace-sync.sh pack <name>` / `workspace-sync.sh unpack <name>`.
   - Keep DLL overrides, `winetricks`/`protontricks` runtimes, registry tweaks, and Windows save files inside `/opt/local-data/prefixes/<name>`.
4. **Create persistent launch shortcuts:** If you create a KDE `.desktop` shortcut or helper launcher script, store the script in `/workspace/.workstation/bin/` (or `/workspace/.workstation/init.d/`) and restore any `/home/dev/Desktop/*.desktop` files via `/workspace/.workstation/init.d/`.
5. **Flush immediately after setup:** Run `sudo /usr/local/bin/save-state.sh --force-wine` when done.

### Installing Packages, Custom Tools, Dotfiles, or System Tweaks
- Anything installed with `apt`, `pip` (system), or written outside the auto-synced paths above is lost on pod migration.
- To make **any** extra package, symlink, desktop shortcut, or config survive migrations:
  - Put shell aliases, `PATH` additions, and env vars in `/workspace/.workstation/bashrc.local`.
  - Put idempotent boot-time setup scripts (`chmod +x`) in `/workspace/.workstation/init.d/` (e.g., `10-packages.sh`, `20-shortcuts.sh`). Keep them fast and idempotent (`command -v foo || sudo apt-get ...`).
  - For heavy/slow system packages, also note that they can be baked into the workstation Docker image (`Jatin-Kishnani/non-cuda-kernel-translation`).

### Projects, Downloads, and Python Environments
- Keep all user code, notes, scripts, and downloaded files under `/workspace/` (never only in `/home/dev/`).
- Keep large Python `venv`s on NVMe (`/opt/local-data/venvs/`) backed by `pyproject.toml`/`uv.lock` in `/workspace/`.

### Display & Audio Reminders (Do Not Break)
- Display is `DISPLAY=:0`; PulseAudio is `PULSE_SERVER=unix:/tmp/runtime-dev/pulse/native` with default sink `sunshine_sink`.
- In `~/.config/sunshine/sunshine.conf`, `audio_sink` **must** remain `sunshine_sink` (never `sunshine_sink.monitor`).

### End-of-Task Persistence Checklist
Before reporting a setup/configuration task as complete:
1. Confirm persistent data lives in `/workspace` (or `/opt/local-data/prefixes` for Wine/Proton prefixes).
2. Confirm any extra packages/shortcuts/dotfiles have an idempotent restore script in `/workspace/.workstation/init.d/` or `/workspace/.workstation/bashrc.local`.
3. Run `sudo /usr/local/bin/save-state.sh` (or `--force-wine` after Wine/Proton changes).
