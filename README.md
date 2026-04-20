# JoinAD

A Bash script to join a Linux machine (Ubuntu / RHEL) to an Active Directory domain.  
It interactively prompts for the AD domain, Domain Controller IPs, and service account credentials, then configures DNS persistently and performs the domain join via `realm`.

## Run directly (no cloning required)

```bash
sudo bash <(curl -fsSL https://raw.githubusercontent.com/0xPacman/JoinAD/main/Join.sh)
```

## What it does

1. Detects the OS (Ubuntu or RHEL).
2. Prompts for:
   - AD domain name (e.g. `corp.example.com`)
   - Primary (and optional secondary) Domain Controller IP
   - Service account username and password
3. Configures persistent DNS:
   - **Ubuntu** → `systemd-resolved` drop-in (`/etc/systemd/resolved.conf.d/`)
   - **RHEL** → NetworkManager (`nmcli connection modify`)
4. Installs required packages (`sssd`, `realmd`, `adcli`, `krb5`, …).
5. Joins the domain with `realm join`.
6. Verifies the join was successful.

## Requirements

- Root / `sudo` privileges
- Network access to the Domain Controllers
- Supported OS: **Ubuntu** or **RHEL**