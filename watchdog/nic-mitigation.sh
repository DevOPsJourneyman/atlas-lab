#!/usr/bin/env bash
# nic-mitigation.sh — root-cause fix for the M920q Tiny I219-LM "hardware unit hang".
# Disables TX offloads (tso/gso/lro) on the physical uplink NIC. Reported by multiple
# M920q owners to eliminate the recurring NIC hangs entirely.
#
# On Proxmox the default-route interface is a bridge (e.g. vmbr0); the offload knobs
# only exist on the physical NIC underneath it (e.g. nic0). This script resolves the
# real physical NIC so it does not silently no-op against the bridge.
# Runs at boot (nic-mitigation.service). Idempotent.
set -uo pipefail

is_virtual() {
  local n="$1"
  case "$n" in
    lo|veth*|tap*|fwbr*|fwln*|fwpr*|docker*|virbr*|lxd*|br-*) return 0 ;;
    vmbr*)
      # A Proxmox bridge is virtual UNLESS ethtool reports a non-bridge driver.
      ethtool -i "$n" 2>/dev/null | awk -F': ' '/driver/{print $2}' | grep -qx 'bridge' && return 0
      return 1 ;;
  esac
  return 1
}

# At boot the physical NIC may not have carrier yet, and a oneshot service that exits 1
# once stays failed (seen on atlas01, 2026-11-10: mitigation never applied). So retry
# for ~2 minutes before giving up.
IFACE_OVERRIDE="${IFACE:-}"
for attempt in $(seq 1 60); do
  # 1) Explicit override wins.
  IFACE="$IFACE_OVERRIDE"
  if [ -n "$IFACE" ] && is_virtual "$IFACE"; then
    echo "nic-mitigation: IFACE=$IFACE is a bridge; resolving underlying physical NIC" >&2
    IFACE=""
  fi

  # 2) Default-route interface, if it is a physical NIC.
  if [ -z "$IFACE" ]; then
    IFACE="$(ip -4 route 2>/dev/null | awk '/default/ {print $5; exit}')"
    if [ -n "$IFACE" ] && is_virtual "$IFACE"; then
      echo "nic-mitigation: default-route iface $IFACE is a bridge; finding physical member" >&2
      IFACE=""
    fi
  fi

  # 3) Otherwise pick the physical NIC that is up and has carrier.
  if [ -z "$IFACE" ]; then
    for cand in $(ls /sys/class/net 2>/dev/null); do
      is_virtual "$cand" && continue
      [ -r "/sys/class/net/$cand/carrier" ] || continue
      carrier="$(cat "/sys/class/net/$cand/carrier" 2>/dev/null || echo 0)"
      if [ "$carrier" = "1" ]; then
        IFACE="$cand"
        break
      fi
    done
  fi

  [ -n "$IFACE" ] && break
  echo "nic-mitigation: no physical uplink NIC yet (attempt $attempt/60); retrying in 2s" >&2
  sleep 2
done

if [ -z "$IFACE" ]; then
  echo "nic-mitigation: no physical uplink NIC found after 60 attempts" >&2
  exit 1
fi

echo "nic-mitigation: applying to physical NIC $IFACE"
ethtool -K "$IFACE" tso off 2>&1 | sed 's/^/  /' || true
ethtool -K "$IFACE" gso off 2>&1 | sed 's/^/  /' || true
ethtool -K "$IFACE" lro off 2>&1 | sed 's/^/  /' || true

echo "nic-mitigation: resulting offload state:"
ethtool -k "$IFACE" 2>/dev/null | grep -E '^(tcp-segmentation-offload|generic-segmentation-offload|large-receive-offload):' | sed 's/^/  /'
exit 0
