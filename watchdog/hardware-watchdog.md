# Optional: probing for a hardware (TCO) watchdog on atlas01

The primary backstop here is the NIC-aware software watcher. A *hardware* watchdog
would reset the box on a total kernel lockup too — but on this hardware it's a
long shot. Probe it on the next clean boot, before relying on it:

```bash
# 1. Is a TCO watchdog device present at all?
modprobe iTCO_wdt 2>&1
ls -l /dev/watchdog* 2>&1
wdctl list 2>&1                      # if watchdog-tools is installed
dmesg | grep -iE 'tco|watchdog'

# 2. Is it usable? (Coffee Lake i5-8500T: frequently "device not found" or
#    "watchdog did not stop" — iTCO_wdt support on client parts is inconsistent)
```

**If `/dev/watchdog0` appears and `wdctl` shows it running**, you can enable the
systemd hardware watchdog as an *additional* layer:

```bash
# /etc/systemd/system/systemd-hardware-watchdog.service.d/override.conf
[Service]
TimeoutSec=600        # OS must ping the HW watchdog every <600s or it resets

# enable
systemctl enable systemd-hardware-watchdog
systemctl restart systemd-hardware-watchdog
```

Caveats (from the PVE forum threads): some Intel boards log
`watchdog0: watchdog did not stop!` during *normal* reboots and then hang on the
reset path. If you see that on the next planned reboot, disable it
(`systemctl disable systemd-hardware-watchdog`) — it's doing more harm than good.

**BIOS check:** on the M920q Tiny there is no UEFI watchdog option (unlike Lenovo
XClarity servers). The `iTCO_wdt` path is the only hardware option, and it's the
one that commonly fails on this CPU family — hence "probe, don't assume".
