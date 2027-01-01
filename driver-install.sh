#!/usr/bin/env bash
#
# driver-install.sh — Install the NVIDIA proprietary driver from an
# upstream .run installer, with DKMS, with Secure Boot module signing using
# a custom Machine Owner Key (MOK).
#
# Reference: https://github.com/NVIDIA/open-gpu-kernel-modules
#
# Notable differences vs. the typical copy-paste recipe:
#   * Auto-detects the .run file in the current directory, or accepts one as
#     an argument. No hard-coded version.
#   * Verifies the MOK key/cert exist, and (optionally) generates them if
#     missing.
#   * Checks whether the MOK is actually enrolled in shim before signing,
#     and walks the user through `mokutil --import` if it isn't. Signing
#     without enrolling produces modules the kernel refuses to load under
#     Secure Boot.
#   * Detects GPU generation and warns before passing
#     --kernel-module-type=open on hardware that does not support it
#     (Maxwell, Pascal — i.e. GTX 9xx / GTX 10xx).
#   * Checks the installer, and test-builds its kernel modules, before the
#     driver you have now is removed.
#   * TTY-safe prompts, no `set -e` foot-gun with `read`.
#   * Tells the user how to boot to terminal-only mode (the equivalent of
#     old runlevel 3) via GRUB *and* via `systemctl set-default`, so they
#     can install the driver with X stopped.
#
# Usage:
#   sudo ./driver-install.sh                       # auto-detect .run
#   sudo ./driver-install.sh /path/to/NVIDIA.run   # explicit installer
#   sudo ./driver-install.sh --proprietary         # force closed-source modules
#   sudo ./driver-install.sh --open                # force open kernel modules
#   sudo ./driver-install.sh --setup-mok           # only generate MOK and enroll
#   sudo ./driver-install.sh --skip-isolate        # don't switch runlevels
#
set -uo pipefail

#To cause more confusion during install...
#Nvidia installer calls the MOK.key to "key",
#and the MOK.der certificate to "public key"

MOK_DIR=/root/module-signing
MOK_KEY="$MOK_DIR/MOK.key"
MOK_CRT="$MOK_DIR/MOK.der"
RUN_FILE=""
MODULE_TYPE=""       # "open" or "proprietary" (auto-detected if empty)
SKIP_ISOLATE=0
SETUP_MOK_ONLY=0

# ---------- helpers ---------------------------------------------------------

log()  { printf '\e[1;34m[INFO]\e[0m %s\n'  "$*"; }
warn() { printf '\e[1;33m[WARN]\e[0m %s\n'  "$*" >&2; }
err()  { printf '\e[1;31m[ERROR]\e[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# TTY-safe prompt. Returns 0 if the user typed something matching ^[Yy], else 1.
ask_yn() {
  local prompt="$1" default="${2:-n}" reply=""
  if [ ! -t 0 ] && [ ! -r /dev/tty ]; then
    log "$prompt [no TTY, defaulting to $default]"
    [ "$default" = "y" ]; return $?
  fi
  if [ -r /dev/tty ]; then
    read -r -p "$prompt " reply < /dev/tty || reply="$default"
  else
    read -r -p "$prompt " reply || reply="$default"
  fi
  [[ "${reply:-$default}" =~ ^[Yy]$ ]]
}

# Same idea but plain "press enter" gate.
pause() {
  local prompt="${1:-Press Enter to continue...}"
  if [ ! -t 0 ] && [ ! -r /dev/tty ]; then
    log "(no TTY; not waiting)"; return 0
  fi
  if [ -r /dev/tty ]; then
    # shellcheck disable=SC2162
    read -p "$prompt" _ < /dev/tty || true
  else
    # shellcheck disable=SC2162
    read -p "$prompt" _ || true
  fi
}

# ---------- argument parsing -----------------------------------------------

for arg in "$@"; do
  case "$arg" in
    --open)         MODULE_TYPE=open ;;
    --proprietary)  MODULE_TYPE=proprietary ;;
    --skip-isolate) SKIP_ISOLATE=1 ;;
    --setup-mok)    SETUP_MOK_ONLY=1 ;;
    -h|--help)
      sed -n '2,34p' "$0"; exit 0 ;;
    -*)
      die "Unknown flag: $arg" ;;
    *)
      RUN_FILE="$arg" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Please run with sudo or as root."

# ---------- locate the .run installer --------------------------------------

if [ -z "$RUN_FILE" ] && [ "$SETUP_MOK_ONLY" -eq 0 ]; then
  shopt -s nullglob
  candidates=( ./NVIDIA-Linux-*.run )
  shopt -u nullglob
  if [ ${#candidates[@]} -eq 1 ]; then
    RUN_FILE="${candidates[0]}"
  elif [ ${#candidates[@]} -eq 0 ]; then
    die "No NVIDIA-Linux-*.run file in current directory. Pass one as argument."
  else
    err "Multiple .run files found; pick one and pass it explicitly:"
    printf '  %s\n' "${candidates[@]}" >&2
    exit 1
  fi
fi

if [ -n "$RUN_FILE" ]; then
  [ -f "$RUN_FILE" ] || die ".run file not found: $RUN_FILE"
  log "Using installer: $RUN_FILE"
fi

# ---------- MOK key setup --------------------------------------------------

ensure_mok_keys() {
  if [ -f "$MOK_KEY" ] && [ -f "$MOK_CRT" ]; then
    log "Found existing MOK keypair under $MOK_DIR"
    return 0
  fi

  warn "MOK keypair not found at $MOK_KEY / $MOK_CRT"
  if ! ask_yn "Generate a fresh MOK keypair now? [y/N]:" n; then
    die "Aborting. Create the keypair manually and rerun, or use --setup-mok."
  fi

  mkdir -p "$MOK_DIR"
  chmod 700 "$MOK_DIR"
  log "Generating MOK keypair (RSA-2048, 100-year validity)..."
  openssl req -new -x509 \
    -newkey rsa:2048 \
    -keyout "$MOK_KEY" \
    -outform DER \
    -out "$MOK_CRT" \
    -nodes \
    -days 36500 \
    -subj "/CN=Local NVIDIA module signing key/" \
    || die "openssl failed to generate MOK keypair."
  chmod 600 "$MOK_KEY"
  chmod 644 "$MOK_CRT"
  log "Wrote $MOK_KEY and $MOK_CRT"
}

ensure_mok_enrolled() {
  # If mokutil isn't installed there's no shim, so we're either on a
  # legacy-BIOS box or in a container — nothing to enrol.
  if ! command -v mokutil >/dev/null 2>&1; then
    warn "mokutil not installed; cannot verify MOK enrolment. Skipping."
    return 0
  fi

  # Not a Secure Boot system at all → nothing to do.
  if ! mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
    log "Secure Boot is not enabled — MOK enrolment not required."
    return 0
  fi

  if mokutil --test-key "$MOK_CRT" 2>&1 | grep -qi 'is already enrolled'; then
    log "MOK is already enrolled in shim — good."
    return 0
  fi

  warn "Secure Boot is ON and your MOK is NOT yet enrolled."
  warn "If you proceed without enrolling, the kernel will refuse to load"
  warn "your freshly signed nvidia modules and nvidia-smi will fail."
  echo
  echo "  To enrol now:"
  echo "    sudo mokutil --import $MOK_CRT"
  echo "  Pick a one-time password when prompted, then reboot. At the"
  echo "  blue MokManager screen choose 'Enroll MOK' → 'Continue' →"
  echo "  enter the same password → reboot."
  echo

  if ask_yn "Run 'mokutil --import' now? [y/N]:" n; then
    if ! mokutil --import "$MOK_CRT" 2>&1 | tee /tmp/mokutil.import.log; then
      :  # tee absorbs the exit status; check the log instead
    fi
    if grep -qiE 'storage (is )?full|allocate variable|failed to allocate' \
         /tmp/mokutil.import.log 2>/dev/null; then
      err "mokutil --import failed with 'MOK storage full' (EFI NVRAM is exhausted)."
      err "This is NOT a too-many-MOKs problem; the EFI variable region is full."
      err "See section 10 of recovery_manual.html in this repo for the fix"
      err "(clear pstore dumps, prune stale Boot#### entries, revoke pending"
      err "MOK requests, mokutil --reset, BIOS-level NVRAM clear)."
      exit 1
    fi
    if ! grep -qiE 'reboot|input password|new password' \
            /tmp/mokutil.import.log 2>/dev/null; then
      die "mokutil --import failed. See /tmp/mokutil.import.log for the full message."
    fi
    warn "Enrolment scheduled. Reboot and complete the MOK enrolment in"
    warn "MokManager BEFORE rerunning this script to install the driver."
    exit 0
  fi

  # The user declined (or there was no TTY). Continuing into the installer
  # would build modules signed with a key the kernel does not trust; modprobe
  # would silently reject them under Secure Boot and nvidia-smi would fail.
  # Bail loudly instead of producing a half-installed driver.
  die "MOK is not enrolled and you declined enrolment. Refusing to install — \
the kernel would reject the signed modules under Secure Boot. Enrol first with:
    sudo mokutil --import $MOK_CRT
then reboot, complete enrolment in MokManager, and rerun this script."
}

ensure_mok_keys
ensure_mok_enrolled

if [ "$SETUP_MOK_ONLY" -eq 1 ]; then
  log "MOK setup complete. Rerun without --setup-mok to install the driver."
  exit 0
fi

# ---------- GPU generation check ------------------------------------------
#
# Uses PCI device IDs, not names: names come from a local database that often
# does not know new cards. IDs are from the supported-GPU list in
# https://github.com/NVIDIA/open-gpu-kernel-modules
#   below 0x1e00   Volta, Pascal and older: closed modules only
#   0x1e00-0x28ff  Turing to Ada: both work, NVIDIA recommends open
#   0x2900 and up  Blackwell (RTX 50xx) and newer: open modules only

# Prints the device ID of every NVIDIA display device, one per line.
nvidia_gpu_ids() {
  local dev
  for dev in "${1:-/sys/bus/pci/devices}"/*; do
    [ "$(cat "$dev/vendor" 2>/dev/null)" = 0x10de ] || continue
    case "$(cat "$dev/class" 2>/dev/null)" in
      0x03*) cat "$dev/device" ;;
    esac
  done
}

# Reads device IDs; prints "open", "open-only", "closed-only", "mixed" or "none".
module_support() {
  local id old=0 both=0 new=0
  while read -r id; do
    if   (( id < 0x1e00 )); then old=1
    elif (( id < 0x2900 )); then both=1
    else new=1; fi
  done
  if   (( old && (both || new) )); then echo mixed
  elif (( old ));  then echo closed-only
  elif (( new ));  then echo open-only
  elif (( both )); then echo open
  else echo none; fi
}

gpu_ids=$(nvidia_gpu_ids)
support=$(module_support < <(printf '%s' "${gpu_ids:+$gpu_ids$'\n'}"))
log "NVIDIA GPU device IDs: ${gpu_ids:-none found}"
case "$support:$MODULE_TYPE" in
  open-only:proprietary)
    die "This GPU only works with the open kernel modules. Rerun without --proprietary." ;;
  closed-only:open)
    die "This GPU is older than Turing and only works with the closed modules. Rerun without --open." ;;
  open:|open-only:) MODULE_TYPE=open ;;
  closed-only:)     MODULE_TYPE=proprietary ;;
  mixed:)
    die "Found both older and newer NVIDIA GPUs. Choose --open or --proprietary yourself." ;;
  none:)
    die "No NVIDIA GPU found, so nothing was changed. To install anyway, pass --open or --proprietary." ;;
esac
log "Kernel module type: $MODULE_TYPE"

# ---------- check the new driver before removing the old one --------------

WORK_DIR=$(mktemp -d -t nvidia_check.XXXXXX) || die "Could not create a temporary directory."
trap 'rm -rf "$WORK_DIR"' EXIT

check_new_driver() {
  local missing=() tool src
  for tool in make gcc dkms; do
    command -v "$tool" >/dev/null 2>&1 || missing+=( "$tool" )
  done
  [ -e "/lib/modules/$(uname -r)/build" ] || missing+=( "linux-headers-$(uname -r)" )
  if [ ${#missing[@]} -gt 0 ]; then
    die "Needed to build the driver but not installed. Nothing was changed. Run:
    sudo apt install ${missing[*]}"
  fi

  log "Unpacking the installer to check it..."
  sh "$RUN_FILE" --extract-only --target "$WORK_DIR/payload" >/dev/null \
    || die "The installer could not be unpacked; download it again. Nothing was changed."

  src="$WORK_DIR/payload/kernel"
  [ "$MODULE_TYPE" = open ] && src="$WORK_DIR/payload/kernel-open"
  [ -d "$src" ] || die "This installer has no $MODULE_TYPE kernel modules. Nothing was changed."

  log "Test-building the modules for kernel $(uname -r) (can take a few minutes)..."
  if make -C "$src" -j"$(nproc)" modules >"$WORK_DIR/build.log" 2>&1; then
    log "Test build succeeded."
    return 0
  fi
  cp "$WORK_DIR/build.log" /var/log/nvidia-test-build.log
  tail -n 15 "$WORK_DIR/build.log" >&2
  err "The new driver does not build for this kernel. Log: /var/log/nvidia-test-build.log"
  ask_yn "Remove the current driver and try anyway? [y/N]:" n \
    || die "Stopped. Your current driver was not touched."
}

check_new_driver

# ---------- pre-flight: clean stale DKMS modules + apt-shipped nvidia ----
#
# The .run installer's DKMS step refuses to overwrite modules at the same
# version already installed in /lib/modules/$(uname -r)/updates/dkms/. It
# prints a wall of "Module ... already installed at version X, override by
# specifying --force" errors and aborts. The .run installer does not expose
# a knob to pass --force through to dkms, so we have to remove the prior
# DKMS build ourselves before launching the installer.
#
# This also catches the common case where apt-shipped nvidia-dkms-* is
# installed alongside a .run-installed driver. Those two compete for the
# same /lib/modules slots and cause the same conflict on next reinstall.

PURGED_PKGS=""
clean_existing_dkms() {
  local removed_any=0

  # 1. Any apt-managed nvidia-dkms-* package will reinstall its modules at
  #    next boot via dkms autoinstall. Remove it before the .run install,
  #    otherwise the next kernel update will resurrect the conflict.
  if command -v dpkg >/dev/null 2>&1; then
    local apt_pkgs
    apt_pkgs=$(dpkg-query -W -f='${Package}\n' 2>/dev/null \
                 | grep -E '^(nvidia-dkms-|nvidia-kernel-source-|libnvidia-cfg1|libnvidia-extra-)' \
                 || true)
    if [ -n "$apt_pkgs" ]; then
      warn "Found apt-managed NVIDIA packages that will conflict with the .run install:"
      # shellcheck disable=SC2086
      printf '  %s\n' $apt_pkgs >&2
      if ask_yn "Purge them now? [y/N]:" n; then
        # shellcheck disable=SC2086
        PURGED_PKGS=${apt_pkgs//$'\n'/ }
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive apt-get purge -y $apt_pkgs \
          || warn "apt purge returned non-zero; continuing anyway."
        removed_any=1
      else
        warn "Continuing without purge. The .run installer will likely fail with"
        warn "'already installed at version X' from these apt packages."
      fi
    fi
  fi

  # 2. Any DKMS-tracked nvidia/* build. Iterate over what dkms knows about
  #    and remove each module/version pair.
  if command -v dkms >/dev/null 2>&1; then
    local dkms_lines
    dkms_lines=$(dkms status 2>/dev/null | grep -iE '^nvidia[^[:space:]]*' || true)
    if [ -n "$dkms_lines" ]; then
      log "DKMS reports existing nvidia builds; removing them:"
      printf '  %s\n' "$dkms_lines"
      # dkms status format varies between Debian/Ubuntu versions. Be
      # forgiving and just grab "module/version" out of each line.
      while IFS= read -r line; do
        local modver
        modver=$(echo "$line" | sed -E 's|^([^,/[:space:]]+)[/, ]+([^,[:space:]]+).*|\1/\2|')
        if [ -n "$modver" ] && [ "$modver" != "$line" ]; then
          log "  dkms remove $modver --all"
          dkms remove "$modver" --all 2>/dev/null \
            || warn "  dkms remove $modver --all failed; continuing."
          removed_any=1
        fi
      done <<<"$dkms_lines"
    fi
  fi

  # 3. Stale .ko / .ko.zst left behind in /lib/modules and /usr/lib/modules.
  #    `dkms remove` *should* delete these, but historically does not on
  #    every Ubuntu version; we sweep to be safe.
  local stale
  stale=$(find /lib/modules /usr/lib/modules -type f \
              \( -name 'nvidia.ko*' \
                 -o -name 'nvidia-uvm.ko*' \
                 -o -name 'nvidia-modeset.ko*' \
                 -o -name 'nvidia-drm.ko*' \
                 -o -name 'nvidia-peermem.ko*' \) 2>/dev/null || true)
  if [ -n "$stale" ]; then
    warn "Stale NVIDIA .ko files found under /lib/modules:"
    echo "$stale" >&2
    if ask_yn "Delete them now? [y/N]:" n; then
      echo "$stale" | xargs -r rm -f
      removed_any=1
    else
      warn "Continuing without deletion. The .run installer will probably refuse"
      warn "to overwrite them and abort."
    fi
  fi

  # 4. Refresh the module dependency tree for any kernel that had nvidia
  #    modules removed. Cheap and harmless even if nothing changed.
  if [ "$removed_any" -eq 1 ] && command -v depmod >/dev/null 2>&1; then
    for kdir in /lib/modules/*/; do
      [ -d "$kdir" ] || continue
      depmod -a "$(basename "$kdir")" 2>/dev/null || true
    done
    # And rebuild initramfs so the kernel does not try to autoload a
    # module file that no longer exists on disk.
    if command -v update-initramfs >/dev/null 2>&1; then
      log "Rebuilding initramfs after DKMS cleanup..."
      update-initramfs -u 2>&1 | tail -5 || warn "update-initramfs failed; continuing."
    fi
  fi
}

# ---------- prepare to install: stop the display server -------------------

if [ "$SKIP_ISOLATE" -eq 0 ]; then
  current_target=$(systemctl get-default 2>/dev/null || echo unknown)
  log "Current default systemd target: $current_target"
  current_state=$(systemctl is-active graphical.target 2>/dev/null || true)

  if [ "$current_state" = "active" ]; then
    cat <<'EOF'

Before installing, the display server (Xorg / Wayland) must NOT be using
the running NVIDIA modules. You have three options:

  1. One-shot: at the GRUB menu on the next boot, press 'e' to edit the
     selected entry, append the word "3" (or "systemd.unit=multi-user.target")
     to the end of the line that starts with "linux", then press Ctrl-X
     to boot. That single boot comes up in a TTY only.

  2. Permanent default = TTY:
        sudo systemctl set-default multi-user.target
        sudo reboot
     To go back to a desktop login screen:
        sudo systemctl set-default graphical.target
        sudo reboot

  3. Right now, in this session, isolate to the multi-user target. Your
     desktop closes immediately, and a script started from a terminal
     window closes with it. Nothing has been removed yet, so just log in on
     a text console (Ctrl+Alt+F3) and run this script again.

EOF
    if ask_yn "Isolate to multi-user.target now? [y/N]:" n; then
      log "Switching to multi-user.target..."
      systemctl isolate multi-user.target
    else
      log "Not switching. If you proceed and X is still running, the"
      log "installer will likely refuse to swap out the in-use kernel module."
      pause "Press Enter when you are ready to proceed anyway (or Ctrl-C to abort)..."
    fi
  fi
fi

# Only now, with the new driver checked and the desktop stopped, remove the old.
clean_existing_dkms

# ---------- run the NVIDIA installer --------------------------------------

log "Running NVIDIA installer with DKMS + MOK signing..."

# Note on flags:
#   --dkms                          : rebuild module on every kernel update
#   --module-signing-secret-key=    : MOK private key (PEM or DER, but PEM
#                                     is what `openssl req -keyout` writes
#                                     when -nodes is used)
#   --module-signing-public-key=    : MOK public cert (DER)
#   --kernel-module-type=open|prop. : pick driver flavour
#   --glvnd-egl-config-path=        : where to drop the GLVND vendor file;
#                                     on Ubuntu this is /usr/share/glvnd/egl_vendor.d
#   --silent or --no-questions      : not used here on purpose; let the
#                                     installer report any issue.
chmod +x "$RUN_FILE" 2>/dev/null || true

if ! "$RUN_FILE" \
      --dkms \
      --module-signing-secret-key="$MOK_KEY" \
      --module-signing-public-key="$MOK_CRT" \
      --glvnd-egl-config-path=/usr/share/glvnd/egl_vendor.d \
      --kernel-module-type="$MODULE_TYPE"; then
  err "NVIDIA installer reported a failure."
  err "Check /var/log/nvidia-installer.log for the cause."
  if [ -n "$PURGED_PKGS" ]; then
    err "To put back the Ubuntu packages removed earlier:"
    err "    sudo apt install $PURGED_PKGS"
  fi
  exit 1
fi

log "Installer finished."

# ---------- load the freshly built module ---------------------------------

if lsmod | awk '{print $1}' | grep -q '^nvidia'; then
  log "An NVIDIA module is already loaded; not reloading (reboot will pick"
  log "up the new build cleanly)."
else
  log "Loading nvidia module..."
  modprobe nvidia 2>&1 \
    || warn "modprobe nvidia failed; the module will load after reboot."
fi

# ---------- sanity check ---------------------------------------------------

if command -v nvidia-smi >/dev/null 2>&1; then
  if nvidia-smi >/dev/null 2>&1; then
    log "nvidia-smi reports the GPU and driver are working."
  else
    warn "nvidia-smi failed. If Secure Boot is on, double-check the MOK was"
    warn "actually enrolled (sudo mokutil --list-enrolled | grep -i 'Local NVIDIA')."
    warn "Otherwise: cat /var/log/nvidia-installer.log and dmesg | grep -i nvidia."
  fi
else
  warn "nvidia-smi not found on PATH; the install may not have completed."
fi

# ---------- reinstall nvidia-settings (optional, may be redundant) --------

cat <<'EOF'

Optional next steps:

  1. nvidia-settings GUI.
       The .run installer drops an nvidia-settings binary under
       /usr/bin/nvidia-settings already. If you prefer the Ubuntu package
       version (so it is tracked by apt), install it with:

         sudo apt-get install --reinstall -y nvidia-settings

       If your distro ships a broken nvidia-settings (the well-known
       'double free' crash on save), do NOT reinstall — see
       fix_nvidia_gui_v2.sh in this repo for the GUI-only workaround.

  2. Polkit helper.
       Ubuntu ships /usr/share/screen-resolution-extra/nvidia-polkit which
       must be executable for "save current configuration" to work from
       the GUI without sudo. The block below fixes that if it applies.

EOF

POLKIT_WRAPPER=/usr/share/screen-resolution-extra/nvidia-polkit
if [ -f "$POLKIT_WRAPPER" ] && [ ! -x "$POLKIT_WRAPPER" ]; then
  log "Marking $POLKIT_WRAPPER executable."
  chmod +x "$POLKIT_WRAPPER" || warn "chmod +x failed on $POLKIT_WRAPPER"
elif [ -f "$POLKIT_WRAPPER" ]; then
  log "$POLKIT_WRAPPER already executable."
else
  log "$POLKIT_WRAPPER not present (Ubuntu screen-resolution-extra not installed); skipping."
fi

log "All steps completed."

# Check whether the *running* default target is multi-user. `systemctl
# get-default` reads the persistent default symlink, which does NOT change
# when we did `systemctl isolate multi-user.target`. `is-active
# graphical.target` reflects the actual runtime state — if it is not active
# right now, we are sitting in a TTY and the user needs to know how to get
# the desktop back.
if [ "$SKIP_ISOLATE" -eq 0 ] \
   && ! systemctl is-active graphical.target >/dev/null 2>&1; then
  cat <<'EOF'

You are currently in multi-user (TTY) mode. To get the desktop back:
  - For this boot only:   sudo systemctl isolate graphical.target
  - Make graphical default again:
        sudo systemctl set-default graphical.target
        sudo reboot

EOF
fi

pause "Press Enter to exit..."
