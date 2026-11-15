#!/usr/bin/env bash
# nic-watchdog.sh — detects the M920q Tiny I219-LM "hardware unit hang" and recovers.
#
# Failure signature (seen 2026-08-13 x3, 2026-08-20, 2026-08-31): the uplink NIC
# stops responding mid-session; pings to the gateway fail while the kernel is fine;
# the node leaves the Proxmox ring with "Failed to receive the leave message" and
# goes dark until a reboot.
#
# Recovery ladder (cheapest first):
#   1. NIC link flap                 (ip link down/up)
#   2. Driver rebind                 (unbind/bind e1000e via PCI sysfs)
#   3. Reboot                        (last resort, with loop-prevention guards)
#
# Guards against false positives:
#   - requires FAIL_THRESHOLD consecutive failures (~2 min at defaults)
#   - no action in the first BOOT_GRACE seconds after boot (network settling)
#   - no second reboot within REBOOT_COOLDOWN (prevents reboot loops)
set -uo pipefail

# ---------------- tuning (override via env in the unit file) ----------------
# On Proxmox the default-route interface is a bridge (e.g. vmbr0) over the physical
# NIC (e.g. nic0). The link-flap / driver-rebind ladder must act on the PHYSICAL NIC,
# so resolve it (bridge -> underlying NIC). Gateway probing itself is iface-agnostic.
resolve_physical_iface() {
  local n cand carrier
  n="${1:-}"
  if [ -n "$n" ] && [ ! -e "/sys/class/net/$n/device" ]; then
    # bridge or virtual iface: find a physical member that is up and has carrier
    for cand in $(ls /sys/class/net 2>/dev/null); do
      [ "$cand" = "$n" ] && continue
      [ -e "/sys/class/net/$cand/device" ] || continue
      carrier="$(cat "/sys/class/net/$cand/carrier" 2>/dev/null || echo 0)"
      if [ "$carrier" = "1" ]; then
        echo "$cand"
        return 0
      fi
    done
    echo "$n"
    return 0
  fi
  echo "${n:-}"
}

DEFAULT_IFACE="$(ip -4 route 2>/dev/null | awk '/default/ {print $5; exit}')"
IFACE="$(resolve_physical_iface "${IFACE:-$DEFAULT_IFACE}")"
IFACE="${IFACE:-}"
GATEWAY="${GATEWAY:-$(ip -4 route | awk '/default/ {print $3; exit}')}"
CHECK_EVERY="${CHECK_EVERY:-30}"          # seconds between probes
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"     # consecutive failures before acting
RESET_SETTLE="${RESET_SETTLE:-60}"        # seconds to give a reset to work
REBOOT_ON_HANG="${REBOOT_ON_HANG:-1}"     # 1 = auto-reboot last resort, 0 = alert only
BOOT_GRACE="${BOOT_GRACE:-300}"           # seconds after boot where we log only
REBOOT_COOLDOWN="${REBOOT_COOLDOWN:-900}" # no 2nd reboot within this many seconds
LOG="${LOG:-/var/log/nic-watchdog.log}"
STATE="${STATE:-/var/lib/nic-watchdog/state}"   # last-reboot timestamp
# -----------------------------------------------------------------------------

log() { echo "$(date '+%F %T') $*" | tee -a "$LOG" >&2; }

mkdir -p "$(dirname "$STATE")"

if [ -z "${IFACE:-}" ] || [ -z "${GATEWAY:-}" ]; then
  log "FATAL: could not determine IFACE/GATEWAY (iface='${IFACE:-}' gw='${GATEWAY:-}'); retrying next cycle"
  exit 1
fi

# NIC PCI address for driver rebind (may be empty on virtual NICs)
PCIID="$(readlink -f "/sys/class/net/$IFACE/device" 2>/dev/null | awk -F/ '{print $NF}')"
DRIVER="$(basename "$(readlink -f "/sys/class/net/$IFACE/device/driver" 2>/dev/null)" 2>/dev/null)"
log "start: iface=$IFACE gateway=$GATEWAY driver=${DRIVER:-?} pci=${PCIID:-?} check=${CHECK_EVERY}s threshold=$FAIL_THRESHOLD"

fail_streak=0
reset_in_progress=0
reset_done_at=0

uptime_s() { awk '{print int($1)}' /proc/uptime; }

probe() { ping -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1; }

link_flap() {
  log "ACTION: link flap on $IFACE"
  ip link set "$IFACE" down 2>&1 | tee -a "$LOG"
  sleep 2
  ip link set "$IFACE" up 2>&1 | tee -a "$LOG"
}

driver_rebind() {
  if [ -n "${PCIID:-}" ] && [ -n "${DRIVER:-}" ] && [ -d "/sys/bus/pci/drivers/$DRIVER" ]; then
    log "ACTION: driver rebind $DRIVER @$PCIID"
    echo "$PCIID" > "/sys/bus/pci/drivers/$DRIVER/unbind" 2>&1 | tee -a "$LOG" || true
    sleep 2
    echo "$PCIID" > "/sys/bus/pci/drivers/$DRIVER/bind" 2>&1 | tee -a "$LOG" || true
    sleep 5
  else
    log "ACTION: rebind not possible (no PCI id/driver); falling back to link flap"
    link_flap
  fi
}

reboot() {
  local now last
  now="$(date +%s)"
  last="$(cat "$STATE" 2>/dev/null || echo 0)"
  if [ $((now - last)) -lt "$REBOOT_COOLDOWN" ]; then
    log "ALERT: NIC still dead $((now - reset_done_at))s after reset, but reboot cooldown active (last reboot $((now - last))s ago). NOT rebooting — check the box."
    return
  fi
  echo "$now" > "$STATE"
  log "ACTION: REBOOT (NIC unrecoverable after reset ladder). Rebooting in 10s. Ctrl-C / 'systemctl stop nic-watchdog' to cancel."
  sleep 10
  systemctl reboot || { echo b > /proc/sysrq-trigger; }
}

while :; do
  if probe; then
    if [ "$fail_streak" -gt 0 ]; then
      if [ "$reset_in_progress" -eq 1 ]; then
        log "RECOVERED: NIC healthy again after reset (took ~$((fail_streak * CHECK_EVERY))s). Back to normal."
      else
        log "RECOVERED: transient failure cleared after $fail_streak failure(s), no action needed."
      fi
    fi
    fail_streak=0; reset_in_progress=0; reset_done_at=0
  else
    fail_streak=$((fail_streak + 1))
    case "$fail_streak" in
      1) log "WARN: gateway $GATEWAY unreachable (1/$FAIL_THRESHOLD)" ;;
      *) log "WARN: gateway $GATEWAY unreachable ($fail_streak/$FAIL_THRESHOLD)" ;;
    esac

    if [ "$fail_streak" -ge "$FAIL_THRESHOLD" ] && [ "$reset_in_progress" -eq 0 ]; then
      if [ "$(uptime_s)" -lt "$BOOT_GRACE" ]; then
        log "WARN: failing but only $(uptime_s)s since boot — inside grace period, log-only."
        # keep counting; if it persists past grace the next cycle will act
      else
        log "FAULT: $fail_streak consecutive failures — NIC likely hung (I219-LM signature). Starting recovery ladder."
        reset_in_progress=1
        reset_done_at="$(date +%s)"
        link_flap
        sleep "$RESET_SETTLE"
        if probe; then
          log "RECOVERED: link flap fixed it. No further action."
          reset_in_progress=0; reset_done_at=0
        else
          driver_rebind
          sleep "$RESET_SETTLE"
          if probe; then
            log "RECOVERED: driver rebind fixed it. No further action."
            reset_in_progress=0; reset_done_at=0
          elif [ "$REBOOT_ON_HANG" = "1" ]; then
            reboot
          else
            log "ALERT: NIC still dead after full ladder; REBOOT_ON_HANG=0 so not rebooting. Needs manual reset (smart plug)."
            reset_in_progress=0   # stop re-acting; alert fires each cycle thereafter
          fi
        fi
      fi
    elif [ "$fail_streak" -ge $((FAIL_THRESHOLD + 2)) ] && [ "$reset_in_progress" -eq 1 ]; then
      # reset is in progress but still failing beyond its settle window
      :
    fi
  fi
  sleep "$CHECK_EVERY"
done
