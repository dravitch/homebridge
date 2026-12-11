#!/usr/bin/env bash
# ====================================================================
# HomeBridge: rename the WSL user, keep SSH keys and the tunnel service
#
# Run as root, from PowerShell on the Windows host:
#   wsl -u root -- bash -c "curl -fsSL https://raw.githubusercontent.com/dravitch/homebridge/main/4-wsl/rename-wsl-user.sh | bash -s -- OLD NEW"
#   wsl --shutdown
# ====================================================================

main() {
set -euo pipefail
OLD="${1:-}"; NEW="${2:-}"
SERVICE=/etc/systemd/system/homebridge-wsl-tunnel.service

[ "$(id -u)" -eq 0 ] || { echo "❌ Run as root: wsl -u root -- ..."; exit 1; }
[ -n "$OLD" ] && [ -n "$NEW" ] || { echo "❌ Usage: rename-wsl-user.sh OLD NEW"; exit 1; }
id "$OLD" >/dev/null 2>&1 || { echo "❌ User $OLD not found in this distro (wrong default distro? use wsl -d NAME -u root)"; exit 1; }
id "$NEW" >/dev/null 2>&1 && { echo "❌ User $NEW already exists"; exit 1; }
echo "$NEW" | grep -qE '^[a-z_][a-z0-9_-]{0,31}$' || { echo "❌ Invalid name: $NEW"; exit 1; }

echo "[1/5] Stopping $OLD processes and the tunnel..."
systemctl stop homebridge-wsl-tunnel 2>/dev/null || true
loginctl terminate-user "$OLD" 2>/dev/null || true
pkill -KILL -u "$OLD" 2>/dev/null || true
sleep 2

echo "[2/5] Renaming $OLD -> $NEW..."
usermod -l "$NEW" -d "/home/$NEW" -m "$OLD"
getent group "$OLD" >/dev/null && groupmod -n "$NEW" "$OLD"
[ -f "/etc/sudoers.d/$OLD" ] && sed -i "s/\b$OLD\b/$NEW/g" "/etc/sudoers.d/$OLD" && mv "/etc/sudoers.d/$OLD" "/etc/sudoers.d/$NEW"

echo "[3/5] Updating the tunnel service..."
if [ -f "$SERVICE" ]; then
  sed -i "s|^User=$OLD\$|User=$NEW|; s|/home/$OLD/|/home/$NEW/|g" "$SERVICE"
  systemctl daemon-reload
fi

echo "[4/5] Default WSL user..."
touch /etc/wsl.conf
sed -i '/^\[user\]/,/^\[/{/^default *=/d}' /etc/wsl.conf
if grep -q '^\[user\]' /etc/wsl.conf; then
  sed -i "/^\[user\]/a default=$NEW" /etc/wsl.conf
else
  printf '\n[user]\ndefault=%s\n' "$NEW" >> /etc/wsl.conf
fi

echo "[5/5] Restarting the tunnel..."
[ -f "$SERVICE" ] && systemctl start homebridge-wsl-tunnel
sleep 3
echo ""
echo "✅ $(id "$NEW")"
[ -f "$SERVICE" ] && echo "   tunnel: $(systemctl is-active homebridge-wsl-tunnel)"
echo "   Now run in PowerShell: wsl --shutdown   (applies the default user)"
echo "   Clients: replace 'User $OLD' with 'User $NEW' in ~/.ssh/config"
}

main "$@"
