#!/usr/bin/env bash
# ====================================================================
# HomeBridge WSL Tunnel Setup
# Expose the SSH server of a WSL distro (Windows 11) through the
# HomeBridge relay, with a persistent reverse tunnel (autossh + systemd).
#
# One-line install (inside WSL, Ubuntu/Debian):
#   curl -fsSL https://raw.githubusercontent.com/dravitch/homebridge/main/4-wsl/setup-wsl-tunnel.sh \
#     | bash
#
# SSH keys are handled by the script:
#   - It looks for the HomeBridge key (~/.ssh/homebridge in WSL, or
#     C:\Users\<you>\.ssh\homebridge on Windows), the one already used for
#     the relay and the Windows tunnel. It copies it into WSL if needed.
#   - That key is authorized to log into WSL: your clients that already
#     reach Windows through the relay reach WSL with the same key.
#   - A dedicated tunnel key is generated and installed on the relay
#     automatically, using the HomeBridge key.
#   - No HomeBridge key at all: one is generated, the script prints the
#     single line to add on the relay, then you run the command again.
#
# Options:
#   --relay HOST        Relay server (default: HostName of "Host relay" in ~/.ssh/config)
#   --relay-key PATH    Key already accepted by the relay (default: ~/.ssh/homebridge)
#   --relay-user USER   Account on the relay (default: tunnel)
#   --relay-port PORT   SSH port of the relay (default: 22)
#   --remote-port PORT  Port opened on the relay (default: 2223; 2222 = Windows tunnel)
#   --local-port PORT   sshd port inside WSL (default: 2022, avoids Windows OpenSSH on 22)
#   --pubkey "KEY"      Client public key to authorize in WSL (optional, repeatable)
#   --uninstall         Remove the tunnel service and sshd drop-in
# ====================================================================

main() {
set -euo pipefail

RELAY=""
RELAY_USER="tunnel"
RELAY_PORT=22
REMOTE_PORT=2223
LOCAL_PORT=2022
PUBKEYS=()
UNINSTALL=0
RELAY_KEY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --relay)       RELAY="$2"; shift 2 ;;
    --relay-key)   RELAY_KEY="$2"; shift 2 ;;
    --relay-user)  RELAY_USER="$2"; shift 2 ;;
    --relay-port)  RELAY_PORT="$2"; shift 2 ;;
    --remote-port) REMOTE_PORT="$2"; shift 2 ;;
    --local-port)  LOCAL_PORT="$2"; shift 2 ;;
    --pubkey)      PUBKEYS+=("$2"); shift 2 ;;
    --uninstall)   UNINSTALL=1; shift ;;
    -h|--help)     sed -n '2,20p' "$0" 2>/dev/null || true; exit 0 ;;
    *) echo "❌ Unknown option: $1"; exit 1 ;;
  esac
done

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
WSL_USER="${SUDO_USER:-$(id -un)}"
WSL_HOME="$(getent passwd "$WSL_USER" | cut -d: -f6)"
SERVICE=/etc/systemd/system/homebridge-wsl-tunnel.service
KEY="$WSL_HOME/.ssh/homebridge_tunnel_ed25519"

echo "========================================"
echo "HomeBridge WSL Tunnel Setup"
echo "========================================"

if ! grep -qi microsoft /proc/version; then
  echo "❌ This script must run inside WSL"; exit 1
fi

# --------------------------------------------------------------------
if [ "$UNINSTALL" -eq 1 ]; then
  $SUDO systemctl disable --now homebridge-wsl-tunnel 2>/dev/null || true
  $SUDO rm -f "$SERVICE" /etc/ssh/sshd_config.d/homebridge-wsl.conf
  $SUDO systemctl daemon-reload
  $SUDO systemctl restart ssh 2>/dev/null || true
  echo "✅ Tunnel removed (key $KEY kept)"; exit 0
fi

if [ -z "$RELAY" ] && grep -qiE '^Host +relay *$' "$WSL_HOME/.ssh/config" 2>/dev/null; then
  RELAY="$(ssh -G relay | awk '/^hostname /{print $2}')"
  echo "ℹ️  Relay read from ~/.ssh/config: $RELAY"
fi
[ -n "$RELAY" ] || { echo "❌ No relay found: use --relay RELAY_IP"; exit 1; }

# --------------------------------------------------------------------
echo ""; echo "[1/6] Checking systemd..."
if [ "$(ps -p 1 -o comm=)" != "systemd" ]; then
  if ! grep -q '^systemd *= *true' /etc/wsl.conf 2>/dev/null; then
    printf '[boot]\nsystemd=true\n' | $SUDO tee -a /etc/wsl.conf >/dev/null
  fi
  echo "⚠️  systemd has just been enabled in /etc/wsl.conf."
  echo "   In PowerShell run:  wsl --shutdown"
  echo "   Then reopen WSL and run the same curl command again."
  exit 2
fi
echo "✅ systemd active"

# --------------------------------------------------------------------
echo ""; echo "[2/6] Installing packages..."
$SUDO apt-get update -qq
$SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server autossh >/dev/null
echo "✅ openssh-server and autossh installed"

# --------------------------------------------------------------------
echo ""; echo "[3/6] Configuring sshd on port $LOCAL_PORT (keys only)..."
$SUDO mkdir -p /etc/ssh/sshd_config.d
$SUDO tee /etc/ssh/sshd_config.d/homebridge-wsl.conf >/dev/null <<EOF
# HomeBridge WSL
Port $LOCAL_PORT
ListenAddress 127.0.0.1
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
EOF
grep -q '^Include /etc/ssh/sshd_config.d/\*.conf' /etc/ssh/sshd_config \
  || echo 'Include /etc/ssh/sshd_config.d/*.conf' | $SUDO tee -a /etc/ssh/sshd_config >/dev/null
$SUDO ssh-keygen -A >/dev/null
# Ubuntu 22.10+ uses socket activation, which ignores Port: use the classic service
$SUDO systemctl disable --now ssh.socket 2>/dev/null || true
$SUDO sshd -t
$SUDO systemctl enable --now ssh >/dev/null 2>&1 || $SUDO systemctl enable --now sshd
$SUDO systemctl restart ssh 2>/dev/null || $SUDO systemctl restart sshd
echo "✅ sshd listening on 127.0.0.1:$LOCAL_PORT"

# --------------------------------------------------------------------
echo ""; echo "[4/6] HomeBridge key and client access..."
mkdir -p "$WSL_HOME/.ssh"; chmod 700 "$WSL_HOME/.ssh"
touch "$WSL_HOME/.ssh/authorized_keys"; chmod 600 "$WSL_HOME/.ssh/authorized_keys"
if [ -z "$RELAY_KEY" ]; then
  RELAY_KEY="$WSL_HOME/.ssh/homebridge"
  if [ ! -f "$RELAY_KEY" ]; then
    WIN_KEY="$(ls /mnt/c/Users/*/.ssh/homebridge 2>/dev/null | head -1 || true)"
    if [ -n "$WIN_KEY" ]; then
      # /mnt/c files are 0777: copy them so ssh accepts the permissions
      cp "$WIN_KEY" "$RELAY_KEY"; chmod 600 "$RELAY_KEY"
      [ -f "$WIN_KEY.pub" ] && cp "$WIN_KEY.pub" "$RELAY_KEY.pub"
      echo "ℹ️  HomeBridge key copied from Windows: $WIN_KEY"
    fi
  fi
fi
if [ ! -f "$RELAY_KEY" ]; then
  ssh-keygen -t ed25519 -N "" -C "homebridge@$(hostname)" -f "$RELAY_KEY" >/dev/null
  chown "$WSL_USER:" "$RELAY_KEY" "$RELAY_KEY.pub"
  echo ""
  echo "🔑 New HomeBridge key created. One time only, add it on the relay"
  echo "   (from a machine that already reaches it, or the VPS console):"
  echo ""
  echo "   echo '$(cat "$RELAY_KEY.pub")' | sudo tee -a /home/$RELAY_USER/.ssh/authorized_keys"
  echo ""
  echo "   Copy $RELAY_KEY to your client as ~/.ssh/homebridge, then run this command again."
  exit 3
fi
[ -f "$RELAY_KEY.pub" ] || ssh-keygen -y -f "$RELAY_KEY" > "$RELAY_KEY.pub"
PUBKEYS+=("$(cat "$RELAY_KEY.pub")")
for k in "${PUBKEYS[@]}"; do
  grep -qxF "$k" "$WSL_HOME/.ssh/authorized_keys" || echo "$k" >> "$WSL_HOME/.ssh/authorized_keys"
done
echo "✅ $(grep -c . "$WSL_HOME/.ssh/authorized_keys" || true) key(s) in authorized_keys"

# --------------------------------------------------------------------
echo ""; echo "[5/6] Tunnel key..."
[ -f "$KEY" ] || ssh-keygen -t ed25519 -N "" -C "homebridge-wsl@$(hostname)" -f "$KEY" >/dev/null
chown -R "$WSL_USER:" "$WSL_HOME/.ssh"
TUNNEL_PUB="$(cat "$KEY.pub")"
if ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
     -o IdentitiesOnly=yes -i "$RELAY_KEY" -p "$RELAY_PORT" "$RELAY_USER@$RELAY" \
     "mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && grep -qxF '$TUNNEL_PUB' ~/.ssh/authorized_keys || echo '$TUNNEL_PUB' >> ~/.ssh/authorized_keys"; then
  echo "✅ Tunnel key installed on the relay"
else
  echo "❌ $RELAY_KEY is not accepted by $RELAY_USER@$RELAY. Add this line on the relay:"
  echo "   echo '$(cat "$RELAY_KEY.pub")' | sudo tee -a /home/$RELAY_USER/.ssh/authorized_keys"
  echo "   then run the command again."
  exit 3
fi

# --------------------------------------------------------------------
echo ""; echo "[6/6] Creating tunnel service..."
$SUDO tee "$SERVICE" >/dev/null <<EOF
[Unit]
Description=HomeBridge WSL reverse tunnel to $RELAY:$REMOTE_PORT
After=network-online.target ssh.service
Wants=network-online.target

[Service]
User=$WSL_USER
Environment=AUTOSSH_GATETIME=0
ExecStart=/usr/bin/autossh -M 0 -N \\
  -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \\
  -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new \\
  -o BatchMode=yes -i $KEY -p $RELAY_PORT \\
  -R $REMOTE_PORT:localhost:$LOCAL_PORT $RELAY_USER@$RELAY
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
$SUDO systemctl daemon-reload
$SUDO systemctl enable homebridge-wsl-tunnel >/dev/null 2>&1
$SUDO systemctl restart homebridge-wsl-tunnel
sleep 5

echo ""
echo "========================================"
if systemctl is-active --quiet homebridge-wsl-tunnel \
   && sudo -u "$WSL_USER" ssh -o BatchMode=yes -o ConnectTimeout=5 -i "$KEY" -p "$RELAY_PORT" \
        "$RELAY_USER@$RELAY" true 2>/dev/null; then
  echo "✅ Tunnel up: $RELAY:$REMOTE_PORT -> WSL:$LOCAL_PORT"
else
  echo "⚠️  Tunnel not up yet. Add this key on the relay:"
  echo ""
  echo "   echo '$(cat "$KEY.pub")' | sudo tee -a /home/$RELAY_USER/.ssh/authorized_keys"
  echo ""
  echo "   It restarts on its own every 10 s. Logs: journalctl -u homebridge-wsl-tunnel -f"
fi
cat <<EOF

From the Linux client (~/.ssh/config):

  Host $(hostname -s)
      HostName localhost
      Port $REMOTE_PORT
      User $WSL_USER
      ProxyJump $RELAY_USER@$RELAY:$RELAY_PORT
      IdentityFile ~/.ssh/homebridge
      IdentitiesOnly yes
      HostKeyAlias $(hostname -s)

Keep WSL running after Windows boot (PowerShell, as the Windows user):

  schtasks /Create /TN "HomeBridge WSL" /SC ONLOGON /RL LIMITED /F /TR "wsl.exe -d ${WSL_DISTRO_NAME:-Ubuntu} --exec sleep infinity"

And in %UserProfile%\\.wslconfig:  [wsl2]  vmIdleTimeout=-1
========================================
EOF
}

main "$@"
