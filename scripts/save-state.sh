#!/usr/bin/env bash
# Persists Sunshine pairing/config, NetBird identity, Steam, agy, and Firefox state to /workspace
# Usage: save-state.sh [--agy-only | --agy-if-changed]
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

# 1. Sunshine pairing, certs, apps, and config (skip rotating logs)
if [ -d "${DEV_HOME}/.config/sunshine" ]; then
  for item in sunshine.conf sunshine_state.json apps.json credentials; do
    if [ -e "${DEV_HOME}/.config/sunshine/${item}" ]; then
      cp -rf "${DEV_HOME}/.config/sunshine/${item}" "${WORKSPACE}/sunshine/"
    fi
  done
fi

# 2. NetBird identity & profile
[ -d /var/lib/netbird ] && cp -rf /var/lib/netbird/. "${WORKSPACE}/.workstation/netbird/var_lib/" 2>/dev/null || true
[ -d /etc/netbird ] && cp -rf /etc/netbird/. "${WORKSPACE}/.workstation/netbird/etc/" 2>/dev/null || true

# 3. Steam login tokens & userdata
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

# 4. Antigravity CLI (agy) full auth, config, projects, MCPs, skills, & SQLite-safe conversations
save_agy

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

echo "[save-state] Synced workstation state (Sunshine, NetBird, Steam, agy, Firefox) to ${WORKSPACE}."
