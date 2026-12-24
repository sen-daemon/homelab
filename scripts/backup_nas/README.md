# nas-backup

Mirror primary NAS (`nas_a`) to backup NAS (`nas_b`) over WireGuard, with WOL,
recoverable deletions, and push notifications via ntfy.sh.

## Flow

1. Connect `nas_a` to Wireguard server on `network_b`
2. SSH into Raspberry Pi and send WOL packet to `nas_b`
3. Wait until `nas_b` is reachable and `DST_DIR` exists
4. `rsync --delete-after` (true mirror) + `--backup --backup-dir` (recoverable)
5. Prune old version dirs after 90 days
6. Shut down `nas_b`
7. Bring WireGuard down (always, via trap)

```
mermaid flowchart LR
    subgraph A["<b>Network A (on-site)</b>"]
        NASA["<b>Primary NAS</b><br/>runs nas-backup.sh"]
        KUMA["<b>Uptime Kuma</b><br/>heartbeat monitor"]
    end

    subgraph B["<b>Network B (offsite)</b>"]
        RPI["<b>Raspberry Pi</b><br/>WireGuard server<br/>wakeonlan"]
        NASB["<b>Backup NAS</b><br/>WOL-enabled<br/>off most of the time"]
    end

    subgraph P["<b>Public internet</b>"]
        NTFY["<b>ntfy.sh</b><br/>notification server"]
    end

    PHONE["<b>Phone</b><br/>ntfy app"]

    NASA -- "1. WireGuard up" --> RPI
    RPI -- "2. WOL packet" --> NASB
    NASA -- "3. rsync over SSH<br/>4. shutdown" --> NASB

    NASA -- "backup OK / status" --> NTFY
    KUMA -- "DOWN / recovered" --> NTFY
    NTFY -- "push" --> PHONE
    NASA -. "status=up/down" .-> KUMA
```

## Notifications

| Event | Who sends it | What you see on the phone |
|---|---|---|
| Backup OK (normal weekly run) | Script → direct `ntfy.sh` publish | "NAS backup OK: <timestamp>" |
| Backup fails (rsync error, probe timeout, etc.) | Script → Kuma `status=down` → Kuma notification → `ntfy.sh` | "nas-backup is DOWN" |
| Backup never runs / hung (silence) | Kuma interval expires → Down → Kuma notification → `ntfy.sh` | "nas-backup is DOWN" |
| Recovery after failure (if "Notify on Up" is on) | Script → Kuma `status=up` → Kuma notification → `ntfy.sh` | "nas-backup is UP" |

## Files

| File | Purpose |
|---|---|
| `nas-backup.sh` | The script (deploy to `/usr/local/bin/nas-backup.sh`) |
| `backup.env` | Real config with secrets (**gitignored**, `chmod 600`) |
| `~/.ssh/config` | SSH host aliases `rpi` and `nas_b` (for the root user running the script) |


