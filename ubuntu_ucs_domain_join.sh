#!/bin/bash

# ==============================================================================
# UCS DOMAIN JOIN SCRIPT WITH DNS REGISTRATION
# ==============================================================================

DEFAULT_ADMIN="Administrator"

REGISTER_DNS=true
SUDO_GROUPS=("linux-admins")
SUDOERS_FILE="/etc/sudoers.d/ucs-domain-groups"

# ==============================================================================
# ROOT CHECK
# ==============================================================================

if [ "$EUID" -ne 0 ]; then
  echo "❌ Please run as root or with sudo."
  exit 1
fi

echo "=================================================================="
echo " Starting UCS Domain Join Script"
echo "=================================================================="

# ==============================================================================
# USER INPUTS
# ==============================================================================

while true; do
  read -p "Enter UCS Domain Name: " DOMAIN_NAME

  if [ -z "$DOMAIN_NAME" ]; then
    echo "❌ Domain name cannot be empty."
    continue
  fi

  DOMAIN_NAME=$(echo "$DOMAIN_NAME" | tr '[:upper:]' '[:lower:]')
  break
done

read -p "Enter UCS Administrator Username [${DEFAULT_ADMIN}]: " ADMIN_USER
ADMIN_USER=${ADMIN_USER:-$DEFAULT_ADMIN}

read -p "Register DNS record in UCS? [Y/n]: " DNS_CHOICE

case "$DNS_CHOICE" in
  n|N)
    REGISTER_DNS=false
    ;;
  *)
    REGISTER_DNS=true
    ;;
esac

while true; do
  read -s -p "Enter UCS Administrator Password: " ADMIN_PASS
  echo

  if [ -z "$ADMIN_PASS" ]; then
    echo "❌ Password cannot be empty."
    continue
  fi

  read -s -p "Confirm UCS Administrator Password: " ADMIN_PASS_CONFIRM
  echo

  if [ "$ADMIN_PASS" = "$ADMIN_PASS_CONFIRM" ]; then
    break
  fi

  echo "❌ Passwords do not match. Try again."
done

echo
echo "Using:"
echo "  Domain      : ${DOMAIN_NAME}"
echo "  Admin User  : ${ADMIN_USER}"
echo "  Register DNS: ${REGISTER_DNS}"
echo

# ==============================================================================
# HOSTNAME NORMALIZATION
# ==============================================================================

HOSTNAME_SHORT=$(hostname -s | tr '[:upper:]' '[:lower:]')
HOSTNAME_SHORT=${HOSTNAME_SHORT%%.*}
HOSTNAME_FQDN="${HOSTNAME_SHORT}.${DOMAIN_NAME}"

echo -e "\n🖥️  Setting hostname to ${HOSTNAME_FQDN}..."
hostnamectl set-hostname "${HOSTNAME_FQDN}"

CLIENT_IP=$(hostname -I | awk '{print $1}')

if [ -n "$CLIENT_IP" ] && ! grep -q "${HOSTNAME_FQDN}" /etc/hosts; then
  echo "${CLIENT_IP} ${HOSTNAME_FQDN} ${HOSTNAME_SHORT}" >> /etc/hosts
fi

# ==============================================================================
# DOMAIN MEMBERSHIP CHECK
# ==============================================================================

echo -e "\n🔍 Checking domain membership status..."

SHOULD_JOIN=true

if command -v realm >/dev/null 2>&1; then
  if realm list | grep -qi "domain-name: ${DOMAIN_NAME}"; then
    echo "ℹ️  This machine is already joined to ${DOMAIN_NAME}."
    SHOULD_JOIN=false
  fi
fi

if [ "$SHOULD_JOIN" = true ] && [ -f /etc/sssd/sssd.conf ]; then
  if grep -qi "domains = .*${DOMAIN_NAME}" /etc/sssd/sssd.conf; then
    echo "ℹ️  Existing SSSD config found for ${DOMAIN_NAME}."
    SHOULD_JOIN=false
  fi
fi

# ==============================================================================
# RESOLVE UCS DOMAIN CONTROLLER
# ==============================================================================

echo -e "\n🔮 Resolving UCS domain controller..."

DC_IP=""

if command -v host >/dev/null 2>&1; then
  DC_IP=$(host "${DOMAIN_NAME}" | awk '/has address/ {print $4; exit}')
fi

if [ -z "$DC_IP" ] && command -v dig >/dev/null 2>&1; then
  DC_IP=$(dig +short "${DOMAIN_NAME}" | tail -n1)
fi

if [ -z "$DC_IP" ]; then
  DC_IP=$(getent hosts "${DOMAIN_NAME}" | awk '{print $1; exit}')
fi

if [ -z "$DC_IP" ]; then
  echo "❌ Cannot resolve ${DOMAIN_NAME}."
  echo "Ensure this machine uses UCS DNS."
  unset ADMIN_PASS ADMIN_PASS_CONFIRM
  exit 1
fi

echo "✅ UCS DC resolved to: ${DC_IP}"

# ==============================================================================
# DOMAIN JOIN
# ==============================================================================

if [ "$SHOULD_JOIN" = true ]; then

  echo -e "\n📦 Installing required packages..."

  if ! grep -Rq "univention-dev/ppa" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
    apt-get update -y
    apt-get install -y software-properties-common
    add-apt-repository -y ppa:univention-dev/ppa
  fi

  apt-get update -y

  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    univention-domain-join-cli \
    realmd \
    sssd \
    sssd-tools \
    oddjob \
    oddjob-mkhomedir \
    dnsutils \
    sshpass

  echo -e "\n🧹 Cleaning old SSSD state..."

  systemctl stop sssd 2>/dev/null
  systemctl stop sssd-pam.socket 2>/dev/null
  systemctl stop sssd-nss.socket 2>/dev/null
  systemctl stop sssd-pam-priv.socket 2>/dev/null

  rm -f /var/lib/sss/db/*
  rm -f /var/lib/sss/mc/*
  rm -f /var/lib/sss/pipes/* 2>/dev/null
  rm -f /var/lib/sss/pubconf/* 2>/dev/null

  echo -e "\n🔐 Joining UCS domain..."

  if univention-domain-join-cli \
      --username "${ADMIN_USER}" \
      --password "${ADMIN_PASS}" \
      --dc-ip "${DC_IP}" \
      --skip-login-manager; then
    echo "✅ Successfully joined ${DOMAIN_NAME}"
  else
    echo "❌ Domain join failed."
    unset ADMIN_PASS ADMIN_PASS_CONFIRM
    exit 1
  fi

else
  echo "⏭️  Skipping join because machine already appears joined."
fi

# ==============================================================================
# UCS DNS REGISTRATION
# ==============================================================================

echo -e "\n🌐 Registering DNS record in UCS..."

if [ "$REGISTER_DNS" = true ]; then

  CLIENT_IP=$(hostname -I | awk '{print $1}')
  HOSTNAME_SHORT=$(hostname -s | tr '[:upper:]' '[:lower:]')
  HOSTNAME_SHORT=${HOSTNAME_SHORT%%.*}
  HOSTNAME_FQDN="${HOSTNAME_SHORT}.${DOMAIN_NAME}"

  BASE_DN="dc=$(echo "${DOMAIN_NAME}" | sed 's/\./,dc=/g')"
  DNS_ZONE_DN="zoneName=${DOMAIN_NAME},cn=dns,${BASE_DN}"

  echo "Hostname: ${HOSTNAME_FQDN}"
  echo "IP Address: ${CLIENT_IP}"
  echo "UCS DNS Zone: ${DNS_ZONE_DN}"

  if [ -z "$CLIENT_IP" ]; then
    echo "⚠️  Could not detect client IP. Skipping DNS registration."
  else
    echo "🔐 Opening SSH session to UCS DC and creating/updating DNS A record..."

    sshpass -p "${ADMIN_PASS}" ssh \
      -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null \
      "${ADMIN_USER}@${DC_IP}" "bash -s" <<EOF
set -e

UDM="/usr/sbin/udm"

if [ ! -x "\$UDM" ]; then
  UDM=\$(command -v udm || true)
fi

if [ -z "\$UDM" ]; then
  echo "❌ udm command not available on this UCS server."
  exit 1
fi

EXISTING_DN=\$("\$UDM" dns/host_record list \
  --filter "name=${HOSTNAME_SHORT}" | awk -F': ' '/^DN:/ {print \$2; exit}')

if [ -n "\$EXISTING_DN" ]; then
  echo "Existing DNS record found:"
  echo "\$EXISTING_DN"

  "\$UDM" dns/host_record modify \
    --dn "\$EXISTING_DN" \
    --set a="${CLIENT_IP}"

  echo "✅ DNS A record updated."
else
  echo "No existing DNS record found. Creating new record..."

  "\$UDM" dns/host_record create \
    --position "${DNS_ZONE_DN}" \
    --set name="${HOSTNAME_SHORT}" \
    --set a="${CLIENT_IP}"

  echo "✅ DNS A record created."
fi
EOF

    if [ $? -eq 0 ]; then
      echo "✅ UCS DNS update completed."

      sleep 3

      if host "${HOSTNAME_FQDN}" >/dev/null 2>&1; then
        host "${HOSTNAME_FQDN}"
        echo "✅ DNS lookup successful."
      else
        echo "⚠️  DNS update completed, but lookup is not resolving yet."
        echo "Try:"
        echo "host ${HOSTNAME_FQDN} ${DC_IP}"
      fi
    else
      echo "⚠️  DNS registration failed."
    fi
  fi
else
  echo "⏭️  DNS registration disabled."
fi

unset ADMIN_PASS ADMIN_PASS_CONFIRM

# ==============================================================================
# SSSD RESTART AND VALIDATION
# ==============================================================================

echo -e "\n🛡️  Restarting and validating SSSD..."

if [ -f /etc/sssd/sssd.conf ]; then
  chown root:root /etc/sssd/sssd.conf
  chmod 600 /etc/sssd/sssd.conf
else
  echo "❌ /etc/sssd/sssd.conf not found."
  exit 1
fi

systemctl daemon-reload
systemctl enable sssd
systemctl restart sssd

sleep 5

if systemctl is-active --quiet sssd; then
  echo "✅ SSSD service is active."
else
  echo "❌ SSSD failed to start."
  journalctl -u sssd -n 80 --no-pager
  exit 1
fi

if systemctl --failed --no-legend | grep -qi "sssd"; then
  echo "⚠️  SSSD-related failed units detected:"
  systemctl --failed | grep -i sssd
  journalctl -u sssd -n 80 --no-pager
else
  echo "✅ No failed SSSD units detected."
fi

# ==============================================================================
# POST-JOIN CONFIG
# ==============================================================================

echo -e "\n🏠 Enabling automatic home directory creation..."

if command -v pam-auth-update >/dev/null 2>&1; then
  pam-auth-update --enable mkhomedir
  echo "✅ PAM mkhomedir enabled."
fi

echo -e "\n🛠️  Configuring passwordless sudo for domain groups..."

echo "# Auto-generated by UCS Join Script on $(date)" > "${SUDOERS_FILE}"

for GROUP in "${SUDO_GROUPS[@]}"; do
  LOWER_GROUP=$(echo "${GROUP}" | tr '[:upper:]' '[:lower:]')

  echo "%${LOWER_GROUP} ALL=(ALL:ALL) NOPASSWD: ALL" >> "${SUDOERS_FILE}"
  echo "%${LOWER_GROUP}\\@${DOMAIN_NAME} ALL=(ALL:ALL) NOPASSWD: ALL" >> "${SUDOERS_FILE}"

  echo "➕ Added sudo privileges for group: ${LOWER_GROUP}"
done

chmod 0440 "${SUDOERS_FILE}"

if visudo -c -f "${SUDOERS_FILE}" >/dev/null 2>&1; then
  echo "✅ Sudoers configuration is valid."
else
  echo "❌ Sudoers validation failed. Removing broken file."
  rm -f "${SUDOERS_FILE}"
  exit 1
fi

echo -e "\n🔍 Testing domain identity lookup..."

if id "${ADMIN_USER}@${DOMAIN_NAME}" >/dev/null 2>&1; then
  echo "✅ Domain identity lookup successful."
else
  echo "⚠️  Domain joined, but identity lookup failed."
  echo "Try after reboot:"
  echo "id '${ADMIN_USER}@${DOMAIN_NAME}'"
fi

echo -e "\n=================================================================="
echo " 🎉 UCS Domain Join Script Complete"
echo " Recommended: reboot before testing domain login."
echo "=================================================================="
