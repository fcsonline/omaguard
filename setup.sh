#!/bin/bash
#
# One-shot USBGuard setup for the Omarchy USB Guard plugin.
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

set -euo pipefail

# Overridable so the flow can be exercised against a scratch copy.
DAEMON_CONF="${DAEMON_CONF:-/etc/usbguard/usbguard-daemon.conf}"
RULES_FILE="${RULES_FILE:-/etc/usbguard/rules.conf}"
ASSUME_YES=0
REGENERATE=0

TARGET_USER="${SUDO_USER:-${USER:-$(id -un)}}"

usage() {
  cat <<'USAGE'
Usage: setup.sh [--yes] [--regenerate-policy] [--user <name>]

  --yes                 skip the confirmation prompt
  --regenerate-policy   rebuild rules.conf from the currently connected devices
                        (the existing file is backed up first)
  --user <name>         the user allowed to talk to usbguard-daemon
                        (defaults to the invoking user)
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
sudo pacman -S --needed --noconfirm usbguard

# --------------------------------------------------------------------- policy

echo "==> Generating the baseline policy"
if [[ -s $RULES_FILE && $REGENERATE -eq 0 ]]; then
  echo "    $RULES_FILE already has rules; keeping it (pass --regenerate-policy to rebuild)."
else
  if [[ -s $RULES_FILE ]]; then
    backup="${RULES_FILE}.$(date +%Y%m%d%H%M%S).bak"
    echo "    Backing up the current policy to $backup"
    sudo cp -a "$RULES_FILE" "$backup"
  fi

  # generate-policy reads sysfs, so it has to run as root, and the redirect has
  # to happen inside the privileged shell for the same reason.
  sudo install -d -m 755 /etc/usbguard
  sudo bash -c 'umask 077; usbguard generate-policy > "$0"' "$RULES_FILE"
  sudo chown root:root "$RULES_FILE"
  sudo chmod 600 "$RULES_FILE"
  echo "    Wrote $(sudo grep -c . "$RULES_FILE") rules for the devices connected now."
fi

# --------------------------------------------------------------------- config

set_conf() {
  local key="$1" value="$2"

  if sudo grep -qE "^[#[:space:]]*${key}=" "$DAEMON_CONF"; then
    sudo sed -i -E "s|^[#[:space:]]*${key}=.*|${key}=${value}|" "$DAEMON_CONF"
  else
    echo "${key}=${value}" | sudo tee -a "$DAEMON_CONF" >/dev/null
  fi
}

echo "==> Configuring $DAEMON_CONF"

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
    omarchy plugin enable io.github.fcsonline.usbguard   # if the widget is not on the bar yet
    omarchy bar move io.github.fcsonline.usbguard        # to place it

  Try it: plug in a USB stick. It should be blocked, the shield in the bar
  should turn urgent, and the panel should offer Allow / Block / Reject.

  Undo everything:
    sudo systemctl disable --now usbguard.service

DONE
