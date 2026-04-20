#!/bin/bash
#
# join_ad.sh — Join a Linux machine (Ubuntu / RHEL) to an Active Directory domain.
#
# Usage:  sudo bash join_ad.sh
#
# The script will interactively prompt for:
#   • AD domain name        (e.g. corp.example.com)
#   • Domain Controller IPs (primary + optional secondary)
#   • Service account name  (used for the realm join)
#   • Service account password (hidden input, never stored)
#
# DNS is configured persistently:
#   • Ubuntu  → systemd-resolved drop-in (/etc/systemd/resolved.conf.d/)
#   • RHEL    → NetworkManager (nmcli connection modify)
#

set -euo pipefail

# --- Helper Functions ---

log_info() {
    echo -e "\n\033[0;32m[INFO]\033[0m  $1"
}

log_step() {
    echo -e "\n\033[1;34m[STEP]\033[0m  $1"
}

log_error() {
    echo -e "\n\033[0;31m[ERROR]\033[0m $1" >&2
    exit 1
}

# --- Pre-checks ---

if [[ $EUID -ne 0 ]]; then
    log_error "This script must be run as root. Use: sudo bash $(basename "$0")"
fi

# --- OS Detection ---

log_step "Detecting Operating System..."
OS_TYPE=""
if grep -q "Ubuntu" /etc/os-release; then
    OS_TYPE="Ubuntu"
elif grep -q "Red Hat Enterprise Linux" /etc/os-release; then
    OS_TYPE="RHEL"
else
    log_error "Unsupported OS. This script supports Ubuntu and RHEL."
fi
log_info "Detected OS: $OS_TYPE"

# --- Interactive Prompts ---

log_step "Gathering Active Directory configuration..."

read -rp "AD domain name (e.g. corp.example.com): " AD_DOMAIN
[[ -z "$AD_DOMAIN" ]] && log_error "AD domain cannot be empty."

AD_REALM="${AD_DOMAIN^^}" # uppercase for Kerberos realm

read -rp "Primary Domain Controller IP: " DC_IP1
[[ -z "$DC_IP1" ]] && log_error "Primary DC IP cannot be empty."

read -rp "Secondary Domain Controller IP (leave blank to skip): " DC_IP2

DC_IPS=("$DC_IP1")
[[ -n "$DC_IP2" ]] && DC_IPS+=("$DC_IP2")

read -rp "Service account username for domain join: " SERVICE_ACCOUNT
[[ -z "$SERVICE_ACCOUNT" ]] && log_error "Service account cannot be empty."

read -srp "Service account password: " SERVICE_PASSWORD
echo "" # newline after hidden input
[[ -z "$SERVICE_PASSWORD" ]] && log_error "Password cannot be empty."

# --- Summary & Confirmation ---

log_info "Configuration summary:"
echo "  Domain:           $AD_DOMAIN"
echo "  Kerberos realm:   $AD_REALM"
echo "  DC IPs:           ${DC_IPS[*]}"
echo "  Service account:  $SERVICE_ACCOUNT"
echo "  Password:         ********"
echo ""
read -rp "Proceed? [y/N]: " CONFIRM
[[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }

# --- Persistent DNS Configuration ---

log_step "Configuring persistent DNS for AD Domain Controllers..."

if [[ "$OS_TYPE" == "Ubuntu" ]]; then
    # ---------------------------------------------------------------------------
    # Ubuntu: systemd-resolved drop-in — survives reboots.
    # ---------------------------------------------------------------------------
    RESOLVED_DROPIN_DIR="/etc/systemd/resolved.conf.d"
    RESOLVED_DROPIN_FILE="${RESOLVED_DROPIN_DIR}/ad-dns.conf"

    DNS_LINE="${DC_IPS[*]}"

    if [ -f "$RESOLVED_DROPIN_FILE" ] && grep -q "${DC_IPS[0]}" "$RESOLVED_DROPIN_FILE"; then
        log_info "DNS already configured in '$RESOLVED_DROPIN_FILE'. No changes needed."
    else
        mkdir -p "$RESOLVED_DROPIN_DIR"
        cat > "$RESOLVED_DROPIN_FILE" <<EOF
[Resolve]
DNS=${DNS_LINE}
Domains=${AD_DOMAIN}
EOF
        systemctl restart systemd-resolved || log_error "Failed to restart systemd-resolved."
        log_info "Created/updated '$RESOLVED_DROPIN_FILE' and restarted systemd-resolved."
    fi

    # Ensure the stub symlink is in place
    if [ ! -L /etc/resolv.conf ] || [ "$(readlink /etc/resolv.conf)" != "/run/systemd/resolve/stub-resolv.conf" ]; then
        log_info "Fixing /etc/resolv.conf symlink -> systemd-resolved stub."
        ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
    fi

    resolvectl status 2>/dev/null || systemd-resolve --status 2>/dev/null || true

elif [[ "$OS_TYPE" == "RHEL" ]]; then
    # ---------------------------------------------------------------------------
    # RHEL: NetworkManager (nmcli) — persists in connection profile.
    # ---------------------------------------------------------------------------
    ACTIVE_CONN=$(nmcli -t -f NAME,DEVICE connection show --active | head -n1 | cut -d: -f1)
    [[ -z "$ACTIVE_CONN" ]] && log_error "No active NetworkManager connection found."
    log_info "Active connection: '$ACTIVE_CONN'"

    CURRENT_DNS=$(nmcli -g ipv4.dns connection show "$ACTIVE_CONN" 2>/dev/null)
    if echo "$CURRENT_DNS" | grep -q "${DC_IPS[0]}"; then
        log_info "DNS ${DC_IPS[0]} already configured on '$ACTIVE_CONN'. No changes needed."
    else
        for ip in "${DC_IPS[@]}"; do
            nmcli connection modify "$ACTIVE_CONN" +ipv4.dns "$ip"
        done
        nmcli connection modify "$ACTIVE_CONN" +ipv4.dns-search "${AD_DOMAIN}"
        nmcli connection up "$ACTIVE_CONN" || log_error "Failed to reactivate connection after DNS change."
        log_info "DNS configured via NetworkManager."
    fi
fi

# --- Verify DNS Resolution ---

log_step "Verifying DNS resolution for '$AD_DOMAIN'..."
if ! dig +short SRV _ldap._tcp."$AD_DOMAIN" | grep -q .; then
    log_error "DNS resolution for '$AD_DOMAIN' failed. Check connectivity to DCs (${DC_IPS[*]})."
fi
log_info "DNS resolution successful."

# --- Install Required Packages ---

log_step "Installing required packages..."
if [[ "$OS_TYPE" == "Ubuntu" ]]; then
    echo "krb5-config krb5-config/default_realm string $AD_REALM" | debconf-set-selections
    echo "krb5-config krb5-config/admin_server string ${DC_IPS[0]}" | debconf-set-selections
    echo "krb5-config krb5-config/kdc_servers string ${DC_IPS[0]}" | debconf-set-selections

    apt-get update -qq || log_error "apt update failed."
    apt-get install -y sssd-ad sssd-tools realmd adcli samba-common krb5-user oddjob oddjob-mkhomedir || \
        log_error "Package installation failed."
elif [[ "$OS_TYPE" == "RHEL" ]]; then
    update-crypto-policies --set DEFAULT:AD-SUPPORT || log_error "Failed to update crypto policies."
    dnf install -y sssd realmd oddjob oddjob-mkhomedir adcli krb5-workstation samba-common-tools || \
        log_error "Package installation failed."
fi
log_info "All packages installed."

# --- Check if Already Joined ---

log_step "Checking current AD join status..."
REALM_DISCOVER_OUTPUT=$(realm discover "$AD_DOMAIN" 2>&1)
log_info "realm discover output:\n$REALM_DISCOVER_OUTPUT"

if echo "$REALM_DISCOVER_OUTPUT" | grep -q "configured: \(yes\|kerberos-member\)"; then
    log_info "Already joined to '$AD_DOMAIN'. Nothing to do."
    exit 0
fi

# --- Join Active Directory ---

log_step "Joining '$AD_DOMAIN' as '$SERVICE_ACCOUNT'..."
log_info "Hostname:  $(hostname)"
log_info "FQDN:      $(hostname -f 2>/dev/null || echo 'N/A')"

printf "%s" "$SERVICE_PASSWORD" | realm join --verbose "$AD_DOMAIN" -U "$SERVICE_ACCOUNT" || \
    log_error "Domain join failed. Check credentials, network, and AD permissions."

# Clear password from memory
unset SERVICE_PASSWORD

# --- Final Verification ---

if realm list | grep -q "configured: kerberos-member"; then
    log_info "Domain join successful! Member of '$AD_DOMAIN'."
    realm list
else
    log_error "Domain join verification failed. Check logs."
fi

log_info "Active Directory integration complete."
