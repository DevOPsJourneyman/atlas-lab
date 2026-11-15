# atlas01 NIC watchdog + mitigation

**Why this exists:** atlas01 (M920q Tiny, i5-8500T) has dropped from the Proxmox
cluster repeatedly — Aug 13 (×3), Aug 20, and Aug 31 03:12. Each hard drop had the
same signature: NIC link down → token timeout → **"Failed to receive the leave
message"** → node unreachable at L2/L3 → recovers only after a reboot.

That is the well-documented **Intel I219-LM (e1000e) "hardware unit hang"** bug on
Lenovo M920q Tiny units. The NIC hardware stops responding; the kernel's own e1000e
reset can't always save it; the node goes dark.

This package does two things, in priority order:

1. **Root-cause mitigation** (`nic-mitigation.*`) — disable TX offloads on the NIC,
   the fix most M920q owners report kills the hang.
2. **NIC watchdog backstop** (`nic-watchdog.*`) — detects the hang while it happens,
   resets the NIC, and reboots as a last resort. So even if a hang slips through the
   mitigation, the node self-recovers instead of sitting dark until you get home.

> A generic *hardware* watchdog (iTCO_wdt) was considered and **rejected as primary**:
> the i5-8500T is Coffee Lake, where Intel's TCO watchdog is commonly unavailable or
> unreliable, and the M920q Tiny exposes no UEFI watchdog option. A software watchdog
> (systemd) can't help either, because the failure is the *NIC* dying while the kernel
> is fine — only a NIC-aware watcher (layer 2) or a power cut (smart plug) addresses it.
> See `hardware-watchdog.md` if you still want to probe for one.

---

## Files

| File | Purpose |
|------|---------|
| `nic-mitigation.sh` | Disables TX offloads (tso/gso/lro) on the uplink NIC. The root-cause fix. |
| `nic-mitigation.service` | Runs the mitigation at boot, after the network is up. |
| `nic-watchdog.sh` | Periodic health probe. Detects a hung NIC, resets it, reboots as last resort. |
| `nic-watchdog.service` | Keeps the watchdog running (restart=always). |
| `hardware-watchdog.md` | How to probe for a hardware TCO watchdog (optional, likely absent). |

---

## Apply (once atlas01 is back up)

```bash
# 1. Copy the package to the node
scp -r watchdog/ root@192.168.0.10:/opt/atlas/watchdog/
ssh root@192.168.0.10 'chmod +x /opt/atlas/watchdog/*.sh'

# 2. Apply the root-cause mitigation now (the script auto-resolves the PHYSICAL NIC —
#    on Proxmox the default-route iface is the vmbr0 bridge, so never ethtool that).
ssh root@192.168.0.10 'bash /opt/atlas/watchdog/nic-mitigation.sh'

# 3. Enable both services
ssh root@192.168.0.10 '
  cp /opt/atlas/watchdog/*.service /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable --now nic-mitigation
  systemctl enable --now nic-watchdog
  systemctl status nic-mitigation nic-watchdog --no-pager'
```

> **Why the physical NIC matters:** on this node the uplink is `vmbr0` (a Linux
> bridge, `driver: bridge`) over the physical `nic0` (e1000e). `ethtool -K` and the
> PCI driver-rebind only work on `nic0`. Both scripts resolve the bridge -> physical
> NIC automatically; `IFACE` still overrides if the NIC name ever changes.

## Verify it's actually protecting you

```bash
# Watchdog log — should show a clean start line with the detected iface + gateway
ssh root@192.168.0.10 'tail -5 /var/log/nic-watchdog.log'

# Optional: simulate a hang to prove the recovery ladder works (do this on a quiet
# window — it will flap the link and may reboot the node):
ssh root@192.168.0.10 '
  IFACE=$(ip -4 route | awk "/default/ {print \$5; exit}")
  ip link set $IFACE down; sleep 5; ip link set $IFACE up; echo "link flapped, check log"'
ssh root@192.168.0.10 'sleep 90; tail -20 /var/log/nic-watchdog.log'
```

---

## Also do: update the NIC firmware / BIOS

The I219-LM hang has firmware-level fixes. On the next clean boot of atlas01, check and
update:

```bash
# Current NIC firmware
ethtool -i $(ip -4 route | awk '/default/ {print $5; exit}')
# BIOS: apply the latest Lenovo ThinkCentre M920q Tiny BIOS (includes NIC FW updates)
```

If offload-disabling + firmware update do **not** stop the hangs, the community
fallback is a cheap **USB NIC** for the management uplink — it bypasses the I219-LM
entirely (small latency penalty, acceptable for a management link).

---

## Tuning

Both scripts read env vars / have in-script constants:

- `CHECK_EVERY` (default 30 s) — probe interval
- `FAIL_THRESHOLD` (default 3) — consecutive failures before acting
- `REBOOT_ON_HANG` (default 1) — set `0` to alert-only (no auto-reboot) if you'd
  rather have a smart-plug / human do the final reset
- `IFACE` — override the auto-detected uplink if the node's NIC name ever changes
