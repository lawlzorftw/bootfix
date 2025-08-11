#!/usr/bin/env bash
# restore-refind.sh
# Safely detect, validate, and restore the rEFInd bootloader for dual-boot Windows + Linux.
# Designed to be run from a UEFI live environment; now ignores USB/removable ESPs by default.
# Tested on Arch/CachyOS; includes fallbacks for Debian/Ubuntu/Fedora/openSUSE.
#
# Usage:
#   sudo bash restore-refind.sh [--dry-run] [--force-unsigned] [--include-usb]
#
# Changelog (USB ignore):
# - Filters ESP candidates whose parent disk is USB/removable/ROM.
# - Prints an excluded list with reasons.
# - If no internal ESP is found, offers to include USB and continue.

set -Eeuo pipefail

LOG_FILE="/var/log/restore-refind.log"
DRY_RUN=0
FORCE_UNSIGNED=0
INCLUDE_USB=0

log()  { echo -e "[*] $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "[!] $*" | tee -a "$LOG_FILE" >&2; }
err()  { echo -e "[X] $*" | tee -a "$LOG_FILE" >&2; exit 1; }

ask_yes_no() {
  local prompt="$1" default="${2:-Y}" suffix="[y/N]"
  [[ "$default" =~ ^[Yy]$ ]] && suffix="[Y/n]"
  while true; do
    read -r -p "$prompt $suffix " reply || true
    reply="${reply:-$default}"
    case "$reply" in [Yy]*) return 0 ;; [Nn]*) return 1 ;; *) echo "Please answer y or n." ;; esac
  done
}

run() { if (( DRY_RUN )); then log "(dry-run) $*"; else log "$*"; eval "$@"; fi; }

cleanup() {
  if [[ -n "${ESP_MOUNTPOINT_TEMP:-}" && -d "$ESP_MOUNTPOINT_TEMP" && -n "${ESP_MOUNTED_TEMP:-}" ]]; then
    mountpoint -q "$ESP_MOUNTPOINT_TEMP" && run "umount '$ESP_MOUNTPOINT_TEMP'" || true
    rmdir "$ESP_MOUNTPOINT_TEMP" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# --------- Args ----------
for arg in "${@:-}"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --force-unsigned) FORCE_UNSIGNED=1 ;;
    --include-usb) INCLUDE_USB=1 ;;
    -h|--help)
      cat <<EOF
restore-refind.sh
Safely detect, validate, and restore rEFInd for dual-boot Windows + Linux.

Options:
  --dry-run          Show what would happen without making changes.
  --force-unsigned   Proceed even if Secure Boot is enabled and binaries are unsigned.
  --include-usb      Include USB/removable disks when searching for the ESP (default: ignored).
  -h, --help         Show this help.
EOF
      exit 0
      ;;
    *) err "Unknown argument: $arg" ;;
  esac
done

[[ $EUID -eq 0 ]] || err "Please run as root (use sudo)."
touch "$LOG_FILE" 2>/dev/null || err "Cannot write to $LOG_FILE; ensure root and writable /var/log."
log "Starting rEFInd restoration at $(date -Is)."
log "dry-run=$DRY_RUN force-unsigned=$FORCE_UNSIGNED include-usb=$INCLUDE_USB"

# --------- UEFI / Secure Boot ----------
[[ -d /sys/firmware/efi ]] || err "System is not booted in UEFI mode (/sys/firmware/efi missing)."

SECURE_BOOT_STATE="unknown"
if ls /sys/firmware/efi/efivars/SecureBoot-* >/dev/null 2>&1; then
  SB_VAR="$(ls /sys/firmware/efi/efivars/SecureBoot-*)"
  SB_VAL=$(hexdump -v -e '1/1 "%u"' "$SB_VAR" 2>/dev/null | cut -c9 || echo "")
  [[ "$SB_VAL" == "1" ]] && SECURE_BOOT_STATE="enabled"
  [[ "$SB_VAL" == "0" ]] && SECURE_BOOT_STATE="disabled"
fi
if command -v bootctl >/dev/null 2>&1; then
  if bootctl is-secure-boot >/dev/null 2>&1; then SECURE_BOOT_STATE="enabled"
  elif bootctl is-secure-boot 2>&1 | grep -qi "disabled"; then SECURE_BOOT_STATE="disabled"; fi
fi
log "Secure Boot: $SECURE_BOOT_STATE"
if [[ "$SECURE_BOOT_STATE" == "enabled" && $FORCE_UNSIGNED -ne 1 ]]; then
  warn "Secure Boot appears enabled; distro rEFInd is typically unsigned."
  if ask_yes_no "Abort so you can disable Secure Boot / enroll keys?" "Y"; then
    err "Aborting due to Secure Boot enabled."
  else
    warn "Proceeding with Secure Boot enabled at your request."
  fi
fi

# --------- Linux root (info only) ----------
LINUX_ROOT_SRC="$(findmnt / -no SOURCE || true)"
log "Linux root device: ${LINUX_ROOT_SRC:-unknown}"

# --------- Detect ESPs; ignore USB/removable by default ----------
EFI_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"

declare -a ESP_CANDIDATES
declare -a ESP_EXCLUDED

get_parent_attr() {
  local dev="$1" field="$2"
  local pk parent
  pk="$(lsblk -no PKNAME "$dev" 2>/dev/null | head -n1 || true)"
  [[ -n "$pk" ]] || { echo ""; return; }
  parent="/dev/$pk"
  lsblk -no "$field" "$parent" 2>/dev/null | head -n1 || true
}

while IFS= read -r line; do
  eval "$line"  # produces NAME= PATH= FSTYPE= PARTTYPE= PARTLABEL= SIZE= MOUNTPOINT= RM= RO= TRAN= PKNAME= TYPE=
  [[ "${TYPE:-}" == "part" ]] || continue
  [[ "${FSTYPE:-}" =~ ^(vfat|fat32)$ ]] || continue
  if [[ "${PARTTYPE:-}" != "$EFI_GUID" && ! "${PARTLABEL:-}" =~ [Ee][Ff][Ii] ]]; then
    continue
  fi

  # Parent disk attributes
  P_TRAN="$(get_parent_attr "${PATH}" TRAN)"
  P_RM="$(get_parent_attr "${PATH}" RM)"
  P_MODEL="$(get_parent_attr "${PATH}" MODEL)"

  # Decide inclusion/exclusion
  if (( INCLUDE_USB == 0 )); then
    if [[ "$P_TRAN" == "usb" || "$P_RM" == "1" ]]; then
      ESP_EXCLUDED+=("${PATH}|${MOUNTPOINT:-}|${SIZE}|${PARTLABEL:-}|${PARTTYPE:-}|reason=parent disk is USB/removable (TRAN=${P_TRAN:-?} RM=${P_RM:-?} MODEL=${P_MODEL:-?})")
      continue
    fi
  fi

  ESP_CANDIDATES+=("${PATH}|${MOUNTPOINT:-}|${SIZE}|${PARTLABEL:-}|${PARTTYPE:-}|parent=${PKNAME:-?},TRAN=${P_TRAN:-?},RM=${P_RM:-?}")
done < <(lsblk -o NAME,PATH,FSTYPE,PARTTYPE,PARTLABEL,SIZE,MOUNTPOINT,RM,RO,TRAN,PKNAME,TYPE -P -n)

# Show excluded list (informational)
if ((${#ESP_EXCLUDED[@]} > 0)); then
  log "Excluded ESP candidates (USB/removable):"
  for e in "${ESP_EXCLUDED[@]}"; do log "  - $e"; done
fi

if ((${#ESP_CANDIDATES[@]} == 0)); then
  warn "No internal ESP candidates found after excluding USB/removable."
  if ask_yes_no "Include USB/removable ESPs and re-run discovery?" "Y"; then
    INCLUDE_USB=1
    # Re-run discovery including USB
    ESP_CANDIDATES=()
    while IFS= read -r line; do
      eval "$line"
      [[ "${TYPE:-}" == "part" ]] || continue
      [[ "${FSTYPE:-}" =~ ^(vfat|fat32)$ ]] || continue
      if [[ "${PARTTYPE:-}" != "$EFI_GUID" && ! "${PARTLABEL:-}" =~ [Ee][Ff][Ii] ]]; then
        continue
      fi
      P_TRAN="$(get_parent_attr "${PATH}" TRAN)"
      P_RM="$(get_parent_attr "${PATH}" RM)"
      ESP_CANDIDATES+=("${PATH}|${MOUNTPOINT:-}|${SIZE}|${PARTLABEL:-}|${PARTTYPE:-}|parent=${PKNAME:-?},TRAN=${P_TRAN:-?},RM=${P_RM:-?}")
    done < <(lsblk -o NAME,PATH,FSTYPE,PARTTYPE,PARTLABEL,SIZE,MOUNTPOINT,RM,RO,TRAN,PKNAME,TYPE -P -n)
  fi
fi

((${#ESP_CANDIDATES[@]} > 0)) || err "No EFI System Partition detected. Ensure the internal disk uses GPT and has an ESP."

log "Detected ${#ESP_CANDIDATES[@]} candidate ESP partition(s):"
idx=0
for c in "${ESP_CANDIDATES[@]}"; do
  IFS='|' read -r path mnt size label ptype meta <<<"$c"
  log " [$idx] $path  size=$size  label='${label}'  mounted='${mnt:-}'  ($meta)"
  ((idx++))
done

# Prefer mounted at /boot/efi or /efi
ESP_ENTRY_INDEX=-1
for pm in /boot/efi /efi; do
  for i in "${!ESP_CANDIDATES[@]}"; do
    IFS='|' read -r path mnt _ _ _ _ <<<"${ESP_CANDIDATES[$i]}"
    [[ "${mnt:-}" == "$pm" ]] && ESP_ENTRY_INDEX="$i" && break 2
  done
done

if [[ "$ESP_ENTRY_INDEX" == "-1" && ${#ESP_CANDIDATES[@]} -gt 1 ]]; then
  warn "Multiple ESP candidates found (USB ignored by default = $((1-INCLUDE_USB)))."
  echo "Select the ESP to use:"
  for i in "${!ESP_CANDIDATES[@]}"; do
    IFS='|' read -r path mnt size label ptype meta <<<"${ESP_CANDIDATES[$i]}"
    echo "  ($i) $path  size=$size  label='${label}'  mounted='${mnt:-}'  ($meta)"
  done
  read -r -p "Enter index: " ESP_ENTRY_INDEX
fi
[[ "$ESP_ENTRY_INDEX" == "-1" ]] && ESP_ENTRY_INDEX=0

IFS='|' read -r ESP_DEV ESP_MOUNT CURRENT_SIZE ESP_LABEL ESP_PTYPE _META <<<"${ESP_CANDIDATES[$ESP_ENTRY_INDEX]}"
log "Selected ESP: $ESP_DEV (label='${ESP_LABEL}'), mounted='${ESP_MOUNT:-}'"

# --------- Mount ESP if needed ----------
ESP_MOUNTPOINT="${ESP_MOUNT:-}"
ESP_MOUNTPOINT_TEMP=""
ESP_MOUNTED_TEMP=""
if [[ -z "${ESP_MOUNTPOINT}" ]]; then
  ESP_MOUNTPOINT_TEMP="/mnt/esp-$(date +%s)"
  run "mkdir -p '$ESP_MOUNTPOINT_TEMP'"
  if ask_yes_no "Mount $ESP_DEV at $ESP_MOUNTPOINT_TEMP ?" "Y"; then
    run "mount '$ESP_DEV' '$ESP_MOUNTPOINT_TEMP'"
    ESP_MOUNTPOINT="$ESP_MOUNTPOINT_TEMP"
    ESP_MOUNTED_TEMP="yes"
  else
    err "Cannot proceed without mounting the ESP."
  fi
fi

# --------- Validate Windows presence ----------
WIN_BOOT_EFI="$ESP_MOUNTPOINT/EFI/Microsoft/Boot/bootmgfw.efi"
if [[ -f "$WIN_BOOT_EFI" ]]; then
  log "Windows Boot Manager found at $WIN_BOOT_EFI"
else
  warn "Windows Boot Manager NOT found at $WIN_BOOT_EFI"
  if ! ask_yes_no "Continue anyway? rEFInd can still work if Windows lives on another ESP." "Y"; then
    err "Aborting due to missing Windows Boot Manager on selected ESP."
  fi
fi

# --------- Ensure tools ----------
ensure_pkg() {
  local exe="$1" pkg_hint="$2"
  command -v "$exe" >/dev/null 2>&1 && return 0
  warn "'$exe' not found. Will attempt to install ($pkg_hint)."
  if ask_yes_no "Install '$pkg_hint' now?" "Y"; then
    if command -v pacman >/dev/null 2>&1; then
      run "pacman -Sy --needed --noconfirm $pkg_hint"
    elif command -v apt-get >/dev/null 2>&1; then
      run "apt-get update -y && apt-get install -y $pkg_hint"
    elif command -v dnf >/dev/null 2>&1; then
      run "dnf install -y $pkg_hint"
    elif command -v zypper >/dev/null 2>&1; then
      run "zypper --non-interactive in $pkg_hint"
    else
      err "No supported package manager found. Please install '$pkg_hint' manually and re-run."
    fi
  else
    err "Cannot proceed without '$exe'."
  fi
}
ensure_pkg "efibootmgr" "efibootmgr"
if ! command -v refind-install >/dev/null 2>&1; then
  warn "'refind-install' not found."
  if ask_yes_no "Install rEFInd package now?" "Y"; then
    if command -v pacman >/dev/null 2>&1; then
      run "pacman -Sy --needed --noconfirm refind"
    elif command -v apt-get >/dev/null 2>&1; then
      run "apt-get update -y && apt-get install -y refind || apt-get install -y refind-platform"
    elif command -v dnf >/dev/null 2>&1; then
      run "dnf install -y refind"
    elif command -v zypper >/dev/null 2>&1; then
      run "zypper --non-interactive in refind"
    else
      err "No supported package manager found for rEFInd. Install manually and re-run."
    fi
  else
    err "Cannot proceed without rEFInd."
  fi
fi
command -v refind-install >/dev/null 2>&1 || err "refind-install still not found after installation."

# --------- Install/Repair rEFInd on ESP ----------
REFIND_DIR="$ESP_MOUNTPOINT/EFI/refind"
REFIND_EFI="$REFIND_DIR/refind_x64.efi"
[[ -f "$REFIND_EFI" ]] && log "Existing rEFInd files detected at $REFIND_DIR" || warn "rEFInd files not present at $REFIND_DIR"

if ask_yes_no "Run 'refind-install' to (re)install rEFInd to the selected ESP?" "Y"; then
  if refind-install --help 2>&1 | grep -q -- "--esp"; then
    if refind-install --help 2>&1 | grep -q -- "--yes"; then
      run "refind-install --esp '$ESP_MOUNTPOINT' --alldrivers --yes"
    else
      run "refind-install --esp '$ESP_MOUNTPOINT' --alldrivers"
    fi
  else
    warn "Your refind-install lacks --esp; attempting standard install then verify."
    run "refind-install --alldrivers || true"
    if [[ ! -f "$REFIND_EFI" ]]; then
      SRC_EFI="$(find /usr/share -type f -name 'refind_x64.efi' 2>/dev/null | head -n1 || true)"
      [[ -n "$SRC_EFI" ]] || err "Could not locate refind_x64.efi to copy manually."
      run "mkdir -p '$REFIND_DIR'"
      run "cp -a '$(dirname "$SRC_EFI")/'* '$REFIND_DIR/'"
    fi
  fi
else
  err "User declined rEFInd installation. Nothing to do."
fi

[[ -f "$REFIND_EFI" ]] || err "rEFInd EFI binary not found at $REFIND_EFI after install."

# --------- Minimal rEFInd config ----------
REFIND_CONF="$REFIND_DIR/refind.conf"
if [[ -f "$REFIND_CONF" ]]; then
  log "Existing $REFIND_CONF found."
  if ask_yes_no "Backup and write a minimal validated refind.conf (keeps auto-scan)?" "Y"; then
    run "cp -a '$REFIND_CONF' '${REFIND_CONF}.bak.$(date +%s)'"
    cat >"$REFIND_CONF" <<'EOF_CONF'
timeout 10
textonly false
scanfor manual,internal,external,optical
dont_scan_dirs
menuentry "Windows Boot Manager" {
    loader \EFI\Microsoft\Boot\bootmgfw.efi
    icon   \EFI\refind\icons\os_win.png
}
EOF_CONF
    log "Wrote minimal $REFIND_CONF"
  fi
else
  if ask_yes_no "Create a minimal $REFIND_CONF to ensure Windows shows?" "Y"; then
    cat >"$REFIND_CONF" <<'EOF_CONF'
timeout 10
textonly false
scanfor manual,internal,optical,external
dont_scan_dirs
menuentry "Windows Boot Manager" {
    loader \EFI\Microsoft\Boot\bootmgfw.efi
    icon   \EFI\refind\icons\os_win.png
}
EOF_CONF
    log "Created $REFIND_CONF"
  fi
fi

# --------- NVRAM boot entry ----------
ESP_PKNAME="$(lsblk -no PKNAME "$ESP_DEV" | head -n1)"
ESP_PARTNO="$(lsblk -no PARTNO "$ESP_DEV" | head -n1)"
[[ -n "${ESP_PKNAME:-}" && -n "${ESP_PARTNO:-}" ]] || err "Failed to derive disk/partition numbers for $ESP_DEV."
ESP_DISK="/dev/$ESP_PKNAME"
log "ESP disk: $ESP_DISK  part: $ESP_PARTNO"

if efibootmgr -v | grep -qi "rEFInd"; then
  log "An existing rEFInd NVRAM entry is present."
else
  if ask_yes_no "Create a new NVRAM entry for rEFInd via efibootmgr?" "Y"; then
    run "efibootmgr --create --disk '$ESP_DISK' --part '$ESP_PARTNO' --label 'rEFInd Boot Manager' --loader '\\EFI\\refind\\refind_x64.efi'"
    sleep 1
    efibootmgr -v | tee -a "$LOG_FILE"
  else
    warn "Skipping NVRAM entry creation by request."
  fi
fi

if efibootmgr -v | grep -qi "rEFInd"; then
  REFIND_BOOTNUM="$(efibootmgr -v | awk '/rEFInd/ {print $1}' | head -n1 | sed 's/Boot\([0-9A-Fa-f]\{4\}\).*/\1/')"
  if [[ -n "${REFIND_BOOTNUM:-}" ]]; then
    if ask_yes_no "Set rEFInd (Boot$REFIND_BOOTNUM) as first in BootOrder?" "Y"; then
      CURRENT_ORDER="$(efibootmgr | awk -F': ' '/BootOrder/ {print $2}')"
      NEW_ORDER="Boot${REFIND_BOOTNUM}"
      IFS=',' read -ra ORDER_ARR <<< "$CURRENT_ORDER"
      for ent in "${ORDER_ARR[@]}"; do
        ent="${ent// /}"
        [[ "$ent" =~ ^${REFIND_BOOTNUM}$ ]] && continue
        [[ "$ent" =~ ^[0-9A-Fa-f]{4}$ ]] && NEW_ORDER="${NEW_ORDER},$ent"
      done
      run "efibootmgr -o ${NEW_ORDER//Boot/}"
      efibootmgr | tee -a "$LOG_FILE"
    fi
  fi
fi

# --------- Fallback BOOTX64.EFI (optional) ----------
FALLBACK_PATH="$ESP_MOUNTPOINT/EFI/BOOT/BOOTX64.EFI"
if ask_yes_no "Also copy rEFInd as UEFI fallback at $FALLBACK_PATH ?" "N"; then
  run "mkdir -p '$ESP_MOUNTPOINT/EFI/BOOT'"
  run "cp -a '$REFIND_EFI' '$FALLBACK_PATH'"
  log "Fallback BOOTX64.EFI created."
fi

# --------- Final validation ----------
PASS=1
[[ -f "$REFIND_EFI" ]] && log "OK: rEFInd binary present: $REFIND_EFI" || { warn "Missing: $REFIND_EFI"; PASS=0; }
[[ -f "$WIN_BOOT_EFI" ]] && log "OK: Windows Boot Manager present: $WIN_BOOT_EFI" || warn "Windows Boot Manager not found on this ESP."
if efibootmgr -v | grep -qi "rEFInd"; then log "OK: rEFInd NVRAM entry exists."; else warn "No rEFInd NVRAM entry detected."; PASS=0; fi
if [[ "$SECURE_BOOT_STATE" == "enabled" && $FORCE_UNSIGNED -ne 1 ]]; then warn "Secure Boot enabled; unsigned rEFInd may be blocked."; PASS=0; fi

echo "--------------------------------------------------"
echo "Summary:"
echo "  Linux root     : ${LINUX_ROOT_SRC:-unknown}"
echo "  ESP device     : $ESP_DEV"
echo "  ESP mountpoint : $ESP_MOUNTPOINT"
echo "  rEFInd path    : $REFIND_EFI (exists: $( [[ -f "$REFIND_EFI" ]] && echo yes || echo no ))"
echo "  Windows path   : $WIN_BOOT_EFI (exists: $( [[ -f "$WIN_BOOT_EFI" ]] && echo yes || echo no ))"
echo "  Secure Boot    : $SECURE_BOOT_STATE"
echo "  Log file       : $LOG_FILE"
echo "--------------------------------------------------"

if (( PASS )); then
  log "Validation passed. You should be able to reboot and see rEFInd."
  if [[ -n "${REFIND_BOOTNUM:-}" ]] && ask_yes_no "Set rEFInd for the very next boot only (BootNext)?" "N"; then
    run "efibootmgr -n ${REFIND_BOOTNUM}"
    efibootmgr | tee -a "$LOG_FILE"
    log "BootNext set to rEFInd."
  fi
  log "All done."
else
  warn "Validation encountered issues. Review the warnings above and $LOG_FILE."
  exit 1
fi
