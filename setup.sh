#!/bin/bash
#
# One-shot USBGuard setup for the Omarchy OmaGuard plugin.
#
# What it does, in order:
#   1. installs usbguard (pacman)
#   2. generates a policy from the devices connected RIGHT NOW, so the hardware
#      you are using keeps working
#   3. lets your user talk to usbguard-daemon over IPC, so the bar widget needs
#      neither sudo nor a polkit prompt
#   4. blocks anything plugged in from here on until you allow it
#   5. enables and starts the daemon
#
# Everything here is idempotent: run it again after plugging in hardware you
# want in the baseline policy, and pass --regenerate-policy to rebuild it.
#
# All of that is reversible: every file this script touches is backed up first
# and what it did is recorded in $STATE_FILE, so `setup.sh --undo` can put the
# machine back the way it found it.

set -euo pipefail

# Overridable so the flow can be exercised against a scratch copy.
DAEMON_CONF="${DAEMON_CONF:-/etc/usbguard/usbguard-daemon.conf}"
RULES_FILE="${RULES_FILE:-/etc/usbguard/rules.conf}"
# What was changed and what it was before, so --undo is not guesswork.
STATE_FILE="${STATE_FILE:-/etc/usbguard/.omaguard-setup-state}"
ASSUME_YES=0
REGENERATE=0
UNDO=0

TARGET_USER="${SUDO_USER:-${USER:-$(id -un)}}"

usage() {
  cat <<'USAGE'
Usage: setup.sh [--yes] [--regenerate-policy] [--user <name>]
       setup.sh --undo [--yes]

  --yes                 skip the confirmation prompt
  --regenerate-policy   rebuild rules.conf from the currently connected devices
                        (the existing file is backed up first)
  --user <name>         the user allowed to talk to usbguard-daemon
                        (defaults to the invoking user)
  --undo                put back everything a previous run changed: the daemon
                        config, the policy file, and the service. It prints the
                        pacman line to remove the package rather than running
                        it.
USAGE
}

while (($# > 0)); do
  case "$1" in
  --yes | -y)
    ASSUME_YES=1
    shift
    ;;
  --regenerate-policy)
    REGENERATE=1
    shift
    ;;
  --undo)
    UNDO=1
    shift
    ;;
  --user)
    TARGET_USER="${2:-}"
    [[ -n $TARGET_USER ]] || {
      echo "--user needs a name" >&2
      exit 1
    }
    shift 2
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "Unknown option: $1" >&2
    usage
    exit 1
    ;;
  esac
done

if ! command -v pacman >/dev/null 2>&1; then
  echo "This installer expects an Arch-based system (Omarchy). Install usbguard by hand, then re-run with the rest of the steps done manually." >&2
  exit 1
fi

# ---------------------------------------------------------------------- state

STAMP="$(date +%Y%m%d%H%M%S)"

# Every key this run recorded, appended as it happens so an interrupted run
# still leaves --undo something true to work from.
record_state() {
  [[ -e $STATE_FILE ]] || sudo install -o root -g root -m 600 /dev/null "$STATE_FILE"
  printf '%s=%s\n' "$1" "$2" | sudo tee -a "$STATE_FILE" >/dev/null
}

# Last value wins, so re-running setup.sh keeps the newest backup for a key.
read_state() {
  sudo sed -nE "s/^$1=(.*)\$/\\1/p" "$STATE_FILE" 2>/dev/null | tail -1
}

# Copy a file aside before touching it, and remember where it went. Prints
# nothing when the file does not exist yet -- there is nothing to restore to.
backup_file() {
  local path="$1" key="$2" backup

  [[ -e $path ]] || return 0
  [[ -n $(read_state "$key") ]] && return 0 # first run's copy is the pristine one

  backup="${path}.omaguard-${STAMP}.bak"
  echo "    Backing up $path to $backup"
  sudo cp -a "$path" "$backup"
  record_state "$key" "$backup"
}

# ----------------------------------------------------------------------- undo

undo() {
  local daemon_backup rules_backup rules_created package_installed
  local daemon_plan rules_plan

  if [[ ! -e $STATE_FILE ]]; then
    echo "Nothing to undo: no $STATE_FILE, so this script has not run here." >&2
    exit 1
  fi

  daemon_backup="$(read_state daemon_conf_backup)"
  rules_backup="$(read_state rules_backup)"
  rules_created="$(read_state rules_created)"
  package_installed="$(read_state package_installed)"

  if [[ -n $daemon_backup ]]; then
    daemon_plan="restore $DAEMON_CONF from $daemon_backup"
  else
    daemon_plan="leave $DAEMON_CONF alone (no backup was recorded)"
  fi

  if [[ -n $rules_backup ]]; then
    rules_plan="restore $RULES_FILE from $rules_backup"
  elif [[ -n $rules_created ]]; then
    rules_plan="remove $RULES_FILE, which this script generated"
  else
    rules_plan="leave $RULES_FILE alone"
  fi

  cat <<UNDO

  Undo USBGuard setup
  ===================

  This will:
    - stop and disable usbguard.service
    - $daemon_plan
    - $rules_plan

  It does NOT remove the usbguard package; the line to do that is printed at
  the end.

UNDO

  if ((ASSUME_YES == 0)); then
    read -r -p "  Continue? [y/N] " reply
    [[ $reply == [yY]* ]] || {
      echo "Aborted."
      exit 0
    }
  fi

  echo
  echo "==> Stopping usbguard.service"
  sudo systemctl disable --now usbguard.service || true

  echo "==> Restoring $DAEMON_CONF"
  if [[ -n $daemon_backup && -e $daemon_backup ]]; then
    sudo cp -a "$daemon_backup" "$DAEMON_CONF"
    echo "    Restored from $daemon_backup"
  else
    echo "    No backup recorded; leaving it as it is." >&2
    echo "    Check IPCAllowedUsers, ImplicitPolicyTarget, InsertedDevicePolicy," >&2
    echo "    PresentDevicePolicy and PresentControllerPolicy by hand." >&2
  fi

  echo "==> Restoring $RULES_FILE"
  if [[ -n $rules_backup && -e $rules_backup ]]; then
    sudo cp -a "$rules_backup" "$RULES_FILE"
    echo "    Restored from $rules_backup"
  elif [[ -n $rules_created ]]; then
    sudo rm -f "$RULES_FILE"
    echo "    Removed the policy this script generated."
  else
    echo "    Not written by this script; leaving it alone."
  fi

  sudo rm -f "$STATE_FILE"

  cat <<DONE

  Done. usbguard-daemon is stopped and its configuration is back to what it
  was before setup.sh ran. The backups above are kept, delete them when you
  are happy.
DONE

  if [[ -n $package_installed ]]; then
    cat <<PACKAGE

  setup.sh installed the package. To remove it too:
    sudo pacman -Rns usbguard
PACKAGE
  fi

  echo
  exit 0
}

if ((UNDO == 1)); then
  undo
fi

if ! id "$TARGET_USER" >/dev/null 2>&1; then
  echo "No such user: $TARGET_USER" >&2
  exit 1
fi

cat <<BANNER

  USBGuard setup
  ==============

  USBGuard stops the kernel from authorizing USB devices that your policy does
  not cover. Set up badly, that includes your keyboard.

  This script generates the initial policy from the devices connected right
  now, so plug in everything you rely on (keyboard, mouse, dock, webcam)
  BEFORE continuing. Keep a wired keyboard attached while you test.

  User allowed to control the daemon: $TARGET_USER
  Policy file:                        $RULES_FILE
  Daemon config:                      $DAEMON_CONF

BANNER

if ((ASSUME_YES == 0)); then
  read -r -p "  Continue? [y/N] " reply
  [[ $reply == [yY]* ]] || {
    echo "Aborted."
    exit 0
  }
fi

echo
echo "==> Installing usbguard"
# Whether the package was already here decides whether --undo may offer to
# remove it, so ask before installing rather than after.
if pacman -Qq usbguard >/dev/null 2>&1; then
  echo "    Already installed."
else
  sudo pacman -S --needed --noconfirm usbguard
  record_state package_installed 1
fi

# --------------------------------------------------------------------- policy

# Overridable alongside RULES_FILE, so a scratch run never reaches /etc.
sudo install -d -m 755 "$(dirname "$RULES_FILE")"

echo "==> Generating the baseline policy"
if [[ -s $RULES_FILE && $REGENERATE -eq 0 ]]; then
  echo "    $RULES_FILE already has rules; keeping it (pass --regenerate-policy to rebuild)."
else
  if [[ -e $RULES_FILE ]]; then
    backup_file "$RULES_FILE" rules_backup
  else
    # Nothing to restore to, so --undo takes the file away instead.
    record_state rules_created 1
  fi

  # generate-policy reads sysfs, so it has to run as root, and the redirect has
  # to happen inside the privileged shell for the same reason. It writes to a
  # temporary file first: a generate-policy that fails halfway must not leave a
  # truncated policy where the daemon can read it.
  staged="$(sudo mktemp "${RULES_FILE}.omaguard-staged.XXXXXX")"
  if ! sudo bash -c 'umask 077; usbguard generate-policy > "$0"' "$staged"; then
    sudo rm -f "$staged"
    echo "    usbguard generate-policy failed; $RULES_FILE is untouched." >&2
    exit 1
  fi

  sudo install -o root -g root -m 600 "$staged" "$RULES_FILE"
  sudo rm -f "$staged"
  echo "    Wrote $(sudo grep -c . "$RULES_FILE") rules for the devices connected now."
fi

# --------------------------------------------------------------------- config

# `&` and the `|` delimiter mean something to sed's replacement text, and one
# of these values is a username list read back out of the file. Escape it
# rather than trusting what is already in there.
sed_replacement() {
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

set_conf() {
  local key="$1" value="$2"

  if sudo grep -qE "^[#[:space:]]*${key}=" "$DAEMON_CONF"; then
    sudo sed -i -E "s|^[#[:space:]]*${key}=.*|${key}=$(sed_replacement "$value")|" "$DAEMON_CONF"
  else
    echo "${key}=${value}" | sudo tee -a "$DAEMON_CONF" >/dev/null
  fi
}

echo "==> Configuring $DAEMON_CONF"

# Before the first edit, and only once: every later run finds the key already
# recorded and keeps this pristine copy as the one --undo restores.
backup_file "$DAEMON_CONF" daemon_conf_backup

# Merge the target user into whatever IPCAllowedUsers already lists, so running
# this twice (or for a second user) never drops an existing entry.
current_users="$(sudo sed -nE 's/^IPCAllowedUsers=(.*)$/\1/p' "$DAEMON_CONF" | tail -1 || true)"
declare -a allowed=()
for existing in root $current_users "$TARGET_USER"; do
  [[ -n $existing ]] || continue
  for seen in ${allowed[@]+"${allowed[@]}"}; do
    if [[ $seen == "$existing" ]]; then continue 2; fi
  done
  allowed+=("$existing")
done

set_conf "IPCAllowedUsers" "${allowed[*]}"

# Anything not covered by the policy is blocked...
set_conf "ImplicitPolicyTarget" "block"
# ...but only from the next insertion onwards. `keep` leaves the devices that
# are already plugged in exactly as the kernel authorized them, which is what
# keeps a policy generated at the wrong moment from taking your keyboard away
# at daemon start. Switch either of these to apply-policy once you trust your
# rule file.
set_conf "PresentDevicePolicy" "keep"
set_conf "PresentControllerPolicy" "keep"
set_conf "InsertedDevicePolicy" "apply-policy"

sudo chown root:root "$DAEMON_CONF"
sudo chmod 600 "$DAEMON_CONF"

echo "    IPCAllowedUsers=${allowed[*]}"

# --------------------------------------------------------------------- daemon

echo "==> Enabling usbguard.service"
sudo systemctl enable --now usbguard.service
sudo systemctl restart usbguard.service

echo "==> Checking IPC access as $TARGET_USER"
sleep 1
if sudo -u "$TARGET_USER" usbguard list-devices >/dev/null 2>&1; then
  echo "    OK — $TARGET_USER can talk to usbguard-daemon."
else
  echo "    Could not reach the daemon as $TARGET_USER yet." >&2
  echo "    Check: systemctl status usbguard.service" >&2
fi

cat <<'DONE'

  Done.

  Next:
    omarchy plugin enable io.github.fcsonline.omaguard   # if the widget is not on the bar yet
    omarchy bar move io.github.fcsonline.omaguard        # to place it

  Try it: plug in a USB stick. It should be blocked, the shield in the bar
  should turn urgent, and the panel should offer Allow / Block / Reject.

  Undo everything this changed -- the daemon config, the policy file, and the
  service -- from backups it took first:
    ./setup.sh --undo

DONE
