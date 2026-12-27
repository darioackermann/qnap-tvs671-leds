#!/bin/bash
# nas-leds.sh — drive the front-panel LEDs of a QNAP TVS-671 running TrueNAS SCALE
# from ZFS pool health.
#
# LED map from QNAP's own QTS firmware (/etc/model_QW560_QW830_10_10.conf):
#   status green/red : Fintek F71869A GPIO35/36 -> Linux gpio 539/540, active-low
#   bay N red LED    : SMBus (i2c-i801), chip 0x33, send byte 0x80+2N on / +1 off
#   bay N green LED  : same chip, send byte 0x40+2N on / +1 off
# The same firmware file lists I2C 0x4E as per-bay DISK POWER. This script never
# addresses anything but 0x33.
#
# SPDX-License-Identifier: Apache-2.0
set -u

usage() {
  cat <<'EOF'
Usage: nas-leds.sh [update|test|off|-h]

  update   (default) set bay and status LEDs from `zpool status`; run every minute
  test     light each configured bay's red LED for 4 s and print its disk
  off      turn all bay LEDs off and set the status LED to green

Bay LEDs:   green = healthy pool disk (the backplane blinks it on I/O)
            red   = faulted / degraded / removed / has errors, or a pool disk
                    that disappeared from its slot
            off   = empty bay or disk in no pool
Status LED: red when any pool is not ONLINE, otherwise green.

Settings can be overridden in nas-leds.conf next to the script, or in the file
named by $NAS_LEDS_CONF. FORCE=1 skips the board check (at your own risk).
EOF
}

die() { echo "nas-leds: $*" >&2; exit 1; }

# ---- defaults (override in nas-leds.conf) --------------------------------
LEDCHIP=0x33          # backplane LED controller; do not change
GPIO_GREEN=539        # Fintek GPIO35, status LED green
GPIO_RED=540          # Fintek GPIO36, status LED red
BUS=""                # SMBus number; empty = auto-detect the I801 adapter
STATE=/run/nas-leds.state

# Bay number -> /dev/disk/by-path name of its slot (TVS-671 as found on one
# unit; bays 5/6 sit on two add-on SATA controllers whose PCI addresses can
# change if PCIe cards are added). Verify with `nas-leds.sh test`.
declare -A BAYS=(
  [1]="pci-0000:00:1f.2-ata-1"
  [2]="pci-0000:00:1f.2-ata-2"
  [3]="pci-0000:00:1f.2-ata-3"
  [4]="pci-0000:00:1f.2-ata-4"
  [5]="pci-0000:77:00.0-ata-2"
  [6]="pci-0000:78:00.0-ata-2"
)

CONF=${NAS_LEDS_CONF:-$(dirname "$(readlink -f "$0")")/nas-leds.conf}
# shellcheck source=/dev/null
[ -r "$CONF" ] && . "$CONF"

# ---- hardware -------------------------------------------------------------
check_board() {
  [ "${FORCE:-0}" = 1 ] && return
  local product
  product=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
  case $product in
    QW56*) ;;
    *) die "unsupported board '$product' (expected QNAP QW56*, TVS-x71). Refusing to send I2C commands; set FORCE=1 to override." ;;
  esac
}

find_bus() {
  local d
  for d in /sys/bus/i2c/devices/i2c-*; do
    if grep -q '^SMBus I801' "$d/name" 2>/dev/null; then
      echo "${d##*-}"
      return 0
    fi
  done
  return 1
}

setup() {
  [ "$(id -u)" = 0 ] || die "must run as root"
  check_board
  modprobe -a -q gpio-f7188x i2c-i801 i2c-dev || die "could not load gpio-f7188x / i2c-i801 / i2c-dev"
  command -v i2cset >/dev/null || die "i2cset not found (i2c-tools)"
  [ -n "$BUS" ] || BUS=$(find_bus) || die "no 'SMBus I801' adapter found (see i2cdetect -l)"
  local g
  for g in $GPIO_GREEN $GPIO_RED; do
    [ -e /sys/class/gpio/gpio$g ] || echo $g > /sys/class/gpio/export \
      || die "cannot export gpio $g (is gpio-f7188x bound?)"
  done
}

gpio() { echo "$2" > /sys/class/gpio/gpio$1/value; }

i2c_send() { i2cset -y "$BUS" "$LEDCHIP" "$(printf '0x%02x' "$1")"; }

bay_led() { # bay red|green|off
  local red=$(( 0x80 + 2 * $1 )) green=$(( 0x40 + 2 * $1 ))
  case $2 in
    red)   i2c_send $(( green + 1 )); i2c_send $red ;;
    green) i2c_send $(( red + 1 ));   i2c_send $green ;;
    *)     i2c_send $(( red + 1 ));   i2c_send $(( green + 1 )) ;;
  esac
}

status_led() { # green|red  (active-low)
  if [ "$1" = red ]; then gpio $GPIO_GREEN 1; gpio $GPIO_RED 0
  else gpio $GPIO_RED 1; gpio $GPIO_GREEN 0; fi
}

# ---- ZFS health -----------------------------------------------------------
# "bad" if /dev/<dev> (or a partition of it) is a pool member that is not
# ONLINE or has read/write/checksum errors, "ok" if healthy, "none" if unused.
disk_health() {
  awk -v d="$1" '
    $1 ~ "^"d"(p?[0-9]+)?$" {
      found = 1
      if ($2 != "ONLINE" || $3 != "0" || $4 != "0" || $5 != "0") bad = 1
    }
    END { print (bad ? "bad" : (found ? "ok" : "none")) }' <<<"$ZS"
}

update() {
  ZS=$(zpool status -LP 2>/dev/null)
  declare -A prev=() want=()
  local k v bay link dev h
  if [ -r "$STATE" ]; then
    while read -r k v; do prev[$k]=$v; done < "$STATE"
  fi

  for bay in "${!BAYS[@]}"; do
    link=/dev/disk/by-path/${BAYS[$bay]}
    if [ -e "$link" ]; then
      dev=$(readlink -f "$link")
      h=$(disk_health "$dev")
      want[member$bay]=$([ "$h" = none ] && echo 0 || echo 1)
      case $h in
        bad) want[bay$bay]=red ;;
        ok)  want[bay$bay]=green ;;
        *)   want[bay$bay]=off ;;
      esac
    else
      # Slot empty now: red if a pool disk was here on an earlier run.
      want[member$bay]=${prev[member$bay]:-0}
      want[bay$bay]=$([ "${want[member$bay]}" = 1 ] && echo red || echo off)
    fi
  done

  if zpool list -H -o health | grep -qv '^ONLINE$'; then
    want[status]=red
  else
    want[status]=green
  fi

  # Re-apply every run so manual changes or glitches self-heal.
  for bay in "${!BAYS[@]}"; do
    bay_led "$bay" "${want[bay$bay]}"
  done
  status_led "${want[status]}"

  for k in "${!want[@]}"; do echo "$k ${want[$k]}"; done > "$STATE.tmp" \
    && mv "$STATE.tmp" "$STATE"
}

# ---- main -----------------------------------------------------------------
case "${1:-update}" in
  -h|--help|help) usage; exit 0 ;;
  update|test|off) ;;
  *) usage >&2; exit 2 ;;
esac

setup
case "${1:-update}" in
  update) update ;;
  test)
    for bay in $(printf '%s\n' "${!BAYS[@]}" | sort -n); do
      link=/dev/disk/by-path/${BAYS[$bay]}
      if [ -e "$link" ]; then
        dev=$(readlink -f "$link")
        echo "bay $bay: $dev $(lsblk -dno MODEL,SERIAL "$dev")  <- red LED on for 4s"
        bay_led "$bay" red; sleep 4; bay_led "$bay" off
      else
        echo "bay $bay: ${BAYS[$bay]} not present"
      fi
    done ;;
  off)
    for bay in "${!BAYS[@]}"; do bay_led "$bay" off; done
    status_led green
    rm -f "$STATE" ;;
esac
