```mermaid
flowchart LR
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
