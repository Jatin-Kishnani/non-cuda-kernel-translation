#!/usr/bin/env bash
# Persists Sunshine pairing/config, NetBird identity, Steam, agy, and Firefox state to /workspace
# Usage: save-state.sh [--agy-only | --agy-if-changed | --force-wine]
set -euo pipefail

DEV_USER="${DEV_USER:-dev}"
DEV_HOME="/home/${DEV_USER}"
WORKSPACE="${WORKSPACE:-/workspace}"
MODE="${1:-full}"

# Prevent overlapping runs
exec 9>/tmp/save-state.lock
flock -n 9 || exit 0

mkdir -p \
  "${WORKSPACE}/sunshine" \
  "${WORKSPACE}/.workstation/netbird/var_lib" \
  "${WORKSPACE}/.workstation/netbird/etc" \
  "${WORKSPACE}/.workstation/steam-state/config" \
  "${WORKSPACE}/.workstation/steam-state/userdata"

save_agy() {
  local marker="/tmp/.agy-last-sync"
  local gemini_dir="${DEV_HOME}/.gemini"
  local cfg_dir="${DEV_HOME}/.config/antigravity"

  if [ ! -d "${gemini_dir}" ] && [ ! -d "${cfg_dir}" ]; then
    return 0
  fi

  if [ "${MODE}" = "--agy-if-changed" ] && [ -f "${marker}" ]; then
    local changed=""
    if [ -d "${gemini_dir}" ]; then
      changed=$(find "${gemini_dir}" \
        \( -path "${gemini_dir}/antigravity-cli/builtin" \
           -o -path "${gemini_dir}/antigravity-cli/cache" \
           -o -path "${gemini_dir}/antigravity-cli/log" \
           -o -path "${gemini_dir}/antigravity-cli/crashes" \
           -o -path "${gemini_dir}/antigravity-cli/updater" \
           -o -path "${gemini_dir}/antigravity-cli/presence" \) -prune \
        -o -type f -newer "${marker}" -print -quit 2>/dev/null || true)
    fi
    if [ -z "${changed}" ] && [ -d "${cfg_dir}" ]; then
      changed=$(find "${cfg_dir}" -type f -newer "${marker}" -print -quit 2>/dev/null || true)
    fi
    [ -z "${changed}" ] && return 0
  fi

  local stage
  stage=$(mktemp -d /tmp/agy-stage.XXXXXX)
  trap 'rm -rf "${stage}"' RETURN

  # Snapshot non-DB files safely so tar never sees live modifications
  if [ -d "${gemini_dir}" ]; then
    mkdir -p "${stage}/.gemini"
    rsync -a \
      --exclude='antigravity-cli/builtin' \
      --exclude='antigravity-cli/cache' \
      --exclude='antigravity-cli/log' \
      --exclude='antigravity-cli/crashes' \
      --exclude='antigravity-cli/updater' \
      --exclude='antigravity-cli/presence' \
      --exclude='*.db' \
      --exclude='*.db-wal' \
      --exclude='*.db-shm' \
      "${gemini_dir}/" "${stage}/.gemini/" 2>/dev/null || true

    # Transactionally snapshot all live WAL-mode SQLite databases via SQLite Online Backup API
    python3 - "${gemini_dir}" "${stage}/.gemini" <<'PYEOF'
import os, shutil, sqlite3, sys

src_root, dst_root = sys.argv[1], sys.argv[2]
skip_dirs = {"builtin", "cache", "log", "crashes", "updater", "presence"}

for dirpath, dirnames, filenames in os.walk(src_root):
    dirnames[:] = [d for d in dirnames if d not in skip_dirs]
    for fn in filenames:
        if not fn.endswith(".db"):
            continue
        src = os.path.join(dirpath, fn)
        rel = os.path.relpath(src, src_root)
        dst = os.path.join(dst_root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        try:
            sconn = sqlite3.connect(src, timeout=10)
            sconn.execute("PRAGMA query_only = ON")
            dconn = sqlite3.connect(dst)
            sconn.backup(dconn)
            dconn.close()
            sconn.close()
            st = os.stat(src)
            os.chmod(dst, st.st_mode & 0o777)
            os.chown(dst, st.st_uid, st.st_gid)
        except Exception:
            shutil.copy2(src, dst)
PYEOF
  fi

  if [ -d "${cfg_dir}" ]; then
    mkdir -p "${stage}/.config/antigravity"
    rsync -a "${cfg_dir}/" "${stage}/.config/antigravity/" 2>/dev/null || true
  fi

  # Pack full agy state (.gemini + .config/antigravity) relative to $DEV_HOME
  local pack_items=()
  [ -d "${stage}/.gemini" ] && pack_items+=(".gemini")
  [ -d "${stage}/.config/antigravity" ] && pack_items+=(".config/antigravity")

  if [ "${#pack_items[@]}" -gt 0 ]; then
    tar -C "${stage}" -cf - "${pack_items[@]}" | \
      zstd -T0 -3 -q -o "${WORKSPACE}/.workstation/agy-full-state.tar.zst.tmp" && \
      mv -f "${WORKSPACE}/.workstation/agy-full-state.tar.zst.tmp" "${WORKSPACE}/.workstation/agy-full-state.tar.zst"
  fi

  # Also update legacy agy-state.tar.zst (antigravity-cli only) for backwards compatibility with older cached images
  if [ -d "${stage}/.gemini/antigravity-cli" ]; then
    tar -C "${stage}/.gemini" -cf - antigravity-cli | \
      zstd -T0 -3 -q -o "${WORKSPACE}/.workstation/agy-state.tar.zst.tmp" && \
      mv -f "${WORKSPACE}/.workstation/agy-state.tar.zst.tmp" "${WORKSPACE}/.workstation/agy-state.tar.zst"
  fi

  touch "${marker}"
  rm -rf "${stage}"
  trap - RETURN
}

if [ "${MODE}" = "--agy-only" ] || [ "${MODE}" = "--agy-if-changed" ]; then
  save_agy
  exit 0
fi

# 1. Antigravity CLI (agy) FIRST — fast (<0.5s) so even 10s SIGTERM->SIGKILL never drops recent turns
save_agy

# 2. Sunshine pairing, certs, apps, and config (skip rotating logs)
if [ -d "${DEV_HOME}/.config/sunshine" ]; then
  for item in sunshine.conf sunshine_state.json apps.json credentials; do
    if [ -e "${DEV_HOME}/.config/sunshine/${item}" ]; then
      cp -rf "${DEV_HOME}/.config/sunshine/${item}" "${WORKSPACE}/sunshine/"
    fi
  done
fi

# 3. NetBird identity & profile
[ -d /var/lib/netbird ] && cp -rf /var/lib/netbird/. "${WORKSPACE}/.workstation/netbird/var_lib/" 2>/dev/null || true
[ -d /etc/netbird ] && cp -rf /etc/netbird/. "${WORKSPACE}/.workstation/netbird/etc/" 2>/dev/null || true

# 4. Steam login tokens & userdata
STEAM_DIR="${DEV_HOME}/.local/share/Steam"
if [ -d "${STEAM_DIR}/config" ]; then
  for f in loginusers.vdf config.vdf libraryfolders.vdf; do
    [ -f "${STEAM_DIR}/config/${f}" ] && cp -f "${STEAM_DIR}/config/${f}" "${WORKSPACE}/.workstation/steam-state/config/"
  done
fi
if [ -d "${STEAM_DIR}/userdata" ]; then
  rsync -a --delete "${STEAM_DIR}/userdata/" "${WORKSPACE}/.workstation/steam-state/userdata/" 2>/dev/null || \
    cp -rf "${STEAM_DIR}/userdata/." "${WORKSPACE}/.workstation/steam-state/userdata/"
fi

# 5. Firefox profile (bookmarks, logins, extensions — skip cache2, packed as single .tar.zst)
if [ -d "${DEV_HOME}/.mozilla" ]; then
  FF_STAGE=$(mktemp -d /tmp/ff-stage.XXXXXX)
  rsync -a \
    --exclude='firefox/*/cache2' \
    --exclude='firefox/*/startupCache' \
    --exclude='firefox/*/storage/temporary' \
    --exclude='firefox/*/datareporting' \
    "${DEV_HOME}/.mozilla/" "${FF_STAGE}/.mozilla/" 2>/dev/null || true
  tar -C "${FF_STAGE}" -cf - .mozilla | \
    zstd -T0 -3 -q -o "${WORKSPACE}/.workstation/firefox-profile.tar.zst.tmp" && \
    mv -f "${WORKSPACE}/.workstation/firefox-profile.tar.zst.tmp" "${WORKSPACE}/.workstation/firefox-profile.tar.zst" || true
  rm -rf "${FF_STAGE}"
fi

# 6. Proton-GE custom builds (auto-archive any new compatibilitytools.d build to /workspace/.workstation/proton)
COMPAT_DIR="${DEV_HOME}/.local/share/Steam/compatibilitytools.d"
mkdir -p "${WORKSPACE}/.workstation/proton"
if [ -d "${COMPAT_DIR}" ]; then
  for pdir in "${COMPAT_DIR}"/*; do
    [ -d "${pdir}" ] || continue
    pname=$(basename "${pdir}")
    if [ ! -f "${WORKSPACE}/.workstation/proton/${pname}.tar.gz" ] && [ ! -f "${WORKSPACE}/.workstation/proton/${pname}.tar.zst" ]; then
      tar -C "${COMPAT_DIR}" -cf - "${pname}" | \
        zstd -T0 -3 -q -o "${WORKSPACE}/.workstation/proton/${pname}.tar.zst.tmp" && \
        mv -f "${WORKSPACE}/.workstation/proton/${pname}.tar.zst.tmp" "${WORKSPACE}/.workstation/proton/${pname}.tar.zst" || true
    fi
  done
fi

# 7. Lutris config & game database
if [ -d "${DEV_HOME}/.config/lutris" ] || [ -d "${DEV_HOME}/.local/share/lutris" ]; then
  LUTRIS_STAGE=$(mktemp -d /tmp/lutris-stage.XXXXXX)
  [ -d "${DEV_HOME}/.config/lutris" ] && mkdir -p "${LUTRIS_STAGE}/.config/lutris" && rsync -a "${DEV_HOME}/.config/lutris/" "${LUTRIS_STAGE}/.config/lutris/" 2>/dev/null || true
  [ -d "${DEV_HOME}/.local/share/lutris" ] && mkdir -p "${LUTRIS_STAGE}/.local/share/lutris" && rsync -a --exclude='runtime' --exclude='runners' --exclude='banners' --exclude='coverart' "${DEV_HOME}/.local/share/lutris/" "${LUTRIS_STAGE}/.local/share/lutris/" 2>/dev/null || true
  LUTRIS_ITEMS=()
  [ -d "${LUTRIS_STAGE}/.config/lutris" ] && LUTRIS_ITEMS+=(".config/lutris")
  [ -d "${LUTRIS_STAGE}/.local/share/lutris" ] && LUTRIS_ITEMS+=(".local/share/lutris")
  if [ "${#LUTRIS_ITEMS[@]}" -gt 0 ]; then
    tar -C "${LUTRIS_STAGE}" -cf - "${LUTRIS_ITEMS[@]}" | \
      zstd -T0 -3 -q -o "${WORKSPACE}/.workstation/lutris-state.tar.zst.tmp" && \
      mv -f "${WORKSPACE}/.workstation/lutris-state.tar.zst.tmp" "${WORKSPACE}/.workstation/lutris-state.tar.zst" || true
  fi
  rm -rf "${LUTRIS_STAGE}"
fi

# 8. Game saves snapshot (drive_c/users/* — small, fast, rolling .prev backup, independent of full prefix)
if [ -d /opt/local-data/prefixes ] && find /opt/local-data/prefixes -maxdepth 12 \( -path '*/drive_c/users/*/AppData/*' -o -path '*/drive_c/users/*/Documents/*' -o -path '*/drive_c/users/*/Saved Games/*' \) -type f 2>/dev/null | grep -q .; then
  SAVE_TMP="${WORKSPACE}/.workstation/game-saves.tar.zst.tmp"
  SAVE_DST="${WORKSPACE}/.workstation/game-saves.tar.zst"
  tar -C /opt/local-data \
    --warning=no-file-changed \
    --exclude='*/Temp/*' \
    --exclude='*/Cache/*' \
    --exclude='*/cache/*' \
    --exclude='*/NVIDIA/*' \
    --exclude='*.dxvk-cache' \
    --exclude='*vkd3d-proton.cache*' \
    -cf - $(cd /opt/local-data && find prefixes -maxdepth 5 -type d -path '*/drive_c/users' 2>/dev/null) 2>/dev/null | \
    zstd -T0 -3 -q -o "${SAVE_TMP}" && {
      if [ -f "${SAVE_DST}" ] && [ "$(stat -c %s "${SAVE_DST}" 2>/dev/null || echo 0)" -gt 1024 ]; then
        cp -f "${SAVE_DST}" "${SAVE_DST}.prev" 2>/dev/null || true
      fi
      mv -f "${SAVE_TMP}" "${SAVE_DST}"
    } || true
fi

# 9. Wine/Proton prefixes (/opt/local-data/prefixes -> /workspace/.workstation/wine-prefixes.tar.zst)
# Guard: ONLY archive if at least one initialized Wine prefix (system.reg) exists + keep rolling .prev backup!
# Periodic sync runs automatically if total prefixes <= 4 GiB; larger prefixes sync on shutdown or --force-wine
if [ -d /opt/local-data/prefixes ] && find /opt/local-data/prefixes -maxdepth 4 -name 'system.reg' 2>/dev/null | grep -q .; then
  PFX_MB=$(du -sm /opt/local-data/prefixes 2>/dev/null | awk '{print $1}' || echo 0)
  PFX_DST="${WORKSPACE}/.workstation/wine-prefixes.tar.zst"
  if [ "${MODE}" = "--force-wine" ] || [ "${PFX_MB}" -le 4096 ]; then
    tar -C /opt/local-data \
      --warning=no-file-changed \
      --exclude='prefixes/*/*.dxvk-cache' \
      --exclude='prefixes/*/vkd3d-proton.cache*' \
      --exclude='prefixes/*/drive_c/windows/Temp/*' \
      --exclude='prefixes/*/drive_c/users/*/Temp/*' \
      --exclude='prefixes/*/drive_c/users/*/AppData/Local/Temp/*' \
      -cf - prefixes 2>/dev/null | \
      zstd -T0 -3 -q -o "${PFX_DST}.tmp" && {
        if [ -f "${PFX_DST}" ] && [ "$(stat -c %s "${PFX_DST}" 2>/dev/null || echo 0)" -gt 1048576 ]; then
          cp -f "${PFX_DST}" "${PFX_DST}.prev" 2>/dev/null || true
        fi
        mv -f "${PFX_DST}.tmp" "${PFX_DST}"
      } || true
  fi
fi

echo "[save-state] Synced workstation state (Sunshine, NetBird, Steam, agy, Firefox, Proton/Wine, Lutris) to ${WORKSPACE}."
