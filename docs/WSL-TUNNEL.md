# WSL over the HomeBridge relay: full procedure

Reach a Linux distro running in WSL on a Windows 11 machine, from anywhere, through the HomeBridge relay.
This page is the procedure as it was actually run on a lab machine (`laboext`), including the steps that were not obvious.

```
Client (nixos)  ──ssh──>  Relay (VPS, port 22)  <──reverse tunnel──  WSL on Windows 11
                          127.0.0.1:2223  ──────────────────────────>  sshd 127.0.0.1:2022
```

---

## 1. The keys: who holds what

There are three different keys. Mixing them up is the main source of `Permission denied`.

| Key | Lives on | Authorized on | Purpose |
|---|---|---|---|
| Client key (e.g. `~/.ssh/homebridge` on nixos) | Client | **WSL** `~/.ssh/authorized_keys` | Log into WSL |
| Client relay key (e.g. `nixos-to-linode`) | Client | **Relay** `/home/tunnel/.ssh/authorized_keys` | Jump through the relay |
| Tunnel key (`homebridge_tunnel_ed25519`, comment `homebridge-wsl@<host>`) | WSL | **Relay** | Keep the reverse tunnel open |
| Bootstrap key (`~/.ssh/homebridge` in WSL, comment `homebridge@<host>`) | WSL | Relay, **only during setup** | Lets the script install the tunnel key on the relay. Can be removed from the relay afterwards |

Two host keys must also be checked once: the relay's, and the WSL sshd's.

---

## 2. Choose the distro

- **Debian** (lightest with systemd, very stable) or **Ubuntu 24.04 LTS**.
- Not Alpine: no systemd, the tunnel service cannot run.
- Pick a lab or personal machine. Do not run a reverse tunnel from a corporate managed endpoint.

```powershell
wsl --install -d Debian
```

## 3. Give the machine a clean name first

The hostname ends up in key comments and in the client config. Set it before installing anything (inside WSL):

```bash
printf '[network]\nhostname=laboext\n' | sudo tee -a /etc/wsl.conf
```

Then `wsl --shutdown` in PowerShell and reopen WSL. Check with `hostname`.

To rename the WSL user later, see section 9.

## 4. Run the setup script (three passes)

Inside WSL:

```bash
curl -fsSL https://raw.githubusercontent.com/dravitch/homebridge/main/4-wsl/setup-wsl-tunnel.sh \
  | bash -s -- --relay RELAY_IP --pubkey "ssh-ed25519 AAAA... client"
```

`--pubkey` takes the **client's** public key (content of `~/.ssh/homebridge.pub` on nixos). Forgetting it is what causes `Permission denied (publickey)` later.

| Pass | What happens | What you do |
|---|---|---|
| 1 | systemd is not active: the script enables it and stops | `wsl --shutdown`, reopen WSL, run again |
| 2 | No bootstrap key: the script creates `~/.ssh/homebridge` and prints one `echo '...' \| sudo tee -a ...` line | Add that line on the relay (or ask someone with relay access), then **check the relay fingerprint** (section 5), run again |
| 3 | Installs the tunnel key on the relay, starts `homebridge-wsl-tunnel` | Nothing. Note the client config block it prints |

## 5. Verify the relay's host key (once, before pass 3)

The script accepts an unknown relay key automatically, so check it yourself first. On the relay, someone with access reads:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

Then in WSL:

```bash
ssh -i ~/.ssh/homebridge -o IdentitiesOnly=yes tunnel@RELAY_IP true
```

Type `yes` only if the ED25519 fingerprint shown is identical.

## 6. Keep WSL alive after Windows boots

Without this the tunnel drops when WSL goes idle or after `wsl --shutdown`. PowerShell on the Windows machine:

```powershell
schtasks /Create /TN "HomeBridge WSL" /SC ONLOGON /RL LIMITED /F /TR "wsl.exe --exec sleep infinity"
schtasks /Run /TN "HomeBridge WSL"
Add-Content $env:USERPROFILE\.wslconfig "`n[wsl2]`nvmIdleTimeout=-1"
```

If `.wslconfig` already has a `[wsl2]` section, add `vmIdleTimeout=-1` under it instead.

## 7. Client configuration

On the client (`~/.ssh/config`), not on Windows:

```
Host laboext
    HostName localhost
    Port 2223
    User labo
    ProxyJump tunnel@RELAY_IP
    IdentityFile ~/.ssh/homebridge
    IdentitiesOnly yes
    HostKeyAlias laboext
```

`HostKeyAlias` matters: every WSL machine is reached as `localhost` on the relay. Without an alias, all of them share the `known_hosts` entry `[localhost]:PORT`, and the next machine on that port triggers `REMOTE HOST IDENTIFICATION HAS CHANGED`.

First connection: compare the WSL host fingerprint with the one shown in WSL by

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

## 8. Relay settings

- `GatewayPorts no` in `/etc/ssh/sshd_config`. With `yes`, tunnel ports listen on `0.0.0.0` and are open to the whole Internet. With `no`, they listen on `127.0.0.1` and are only reachable through `ProxyJump`.
- One port per machine. Check what is taken: `ss -tln | grep 127.0.0.1:22`. Here: `2222` Windows tunnel, `2223` laboext WSL, `2224` dakar.
- After changing `GatewayPorts`: `sudo sshd -t && sudo systemctl restart ssh`, then force tunnels to reconnect with `sudo fuser -k 2223/tcp`. They come back on their own within seconds.

## 9. Rename the WSL user

The user cannot be renamed while it has running processes, including the tunnel. The script does it as root. PowerShell:

```powershell
wsl -u root -- bash -c "curl -fsSL https://raw.githubusercontent.com/dravitch/homebridge/main/4-wsl/rename-wsl-user.sh | bash -s -- OLD NEW"
wsl --shutdown
schtasks /Run /TN "HomeBridge WSL"
```

It stops the tunnel, renames user, home and group, updates the service and the default WSL user, and restarts the tunnel. Keys and host fingerprint are unchanged. On the client, replace `User OLD` with `User NEW`.

## 10. Clean up the relay

After setup, the relay only needs the **tunnel key** of each machine, plus the keys clients use to jump. Remove the bootstrap key (`homebridge@<host>`) and anything unused. To see which keys are actually used:

```bash
sudo journalctl -u ssh --since -30d | grep "Accepted publickey" | grep -oE "SHA256:[^ ]+" | sort | uniq -c
ssh-keygen -lf ~/.ssh/authorized_keys
```

Always back up first: `cp ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-$(date +%Y%m%d)`.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `Could not resolve hostname laboext` | No `Host laboext` block in the client's `~/.ssh/config` | Section 7 |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` for `[localhost]:2223` | Another machine used that port before | Check fingerprint, `ssh-keygen -R "[localhost]:2223"`, add `HostKeyAlias` |
| `user@localhost: Permission denied (publickey)` | Relay passed, **WSL** refused: client key not in WSL `authorized_keys` | Append the client's `.pub` to `~/.ssh/authorized_keys` in WSL |
| Port missing in `ss -tln` on the relay | WSL is off | `schtasks /Run /TN "HomeBridge WSL"`, section 6 |
| `ERROR: The system cannot find the file specified` from `schtasks` | The task was never created | `schtasks /Create ...`, section 6 |
| Tunnel logs | | In WSL: `journalctl -u homebridge-wsl-tunnel -f` |
