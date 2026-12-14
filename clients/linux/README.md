# Linux client

The Linux client keeps one user-systemd service per profile. It creates an SSH
local forward and exposes the gateway as `socks5h://127.0.0.1:30808`.

## Direct route

```bash
./install.sh --prepare-only --server SERVER
# Add the printed public key to the gateway.
./install.sh --server SERVER --host-key-fingerprint SHA256:...
```

Run one application through the selected profile:

```bash
ssh-tunnel-exec main -- curl https://example.com
```

The wrapper starts a localhost HTTP CONNECT bridge (by default on port 30809)
and exports upper- and lower-case `ALL_PROXY`, `HTTP_PROXY` and `HTTPS_PROXY`
variables with its HTTP URL. The bridge sends hostname requests through the
SOCKS tunnel with remote DNS resolution. This also supports clients such as
Codex whose HTTP library does not include SOCKS proxy support.

Use `--http-bridge-port PORT` when the default local SOCKS port + 1 is already
occupied.

## Jump route

```bash
./install.sh \
  --server GATEWAY \
  --jump-host JUMP_HOST \
  --jump-user jump-user \
  --host-key-fingerprint SHA256:GATEWAY... \
  --jump-host-key-fingerprint SHA256:JUMP...
```

Use `--jump-identity-file` when the jump and gateway use different client
keys. Both identities and both host keys are stored independently.

## Standalone installer

`install-standalone.sh` contains the installer, runner, HTTP bridge and systemd
unit. Rebuild it after changing Linux client sources:

```bash
../../tools/build-linux-standalone.sh
```

Profiles live under `~/.config/ssh-tunnel`, executables under `~/.local`, and
services are named `ssh-tunnel-client@PROFILE.service`.

## Optional LAN gateway for a television

`ssh-tunnel-lan` adapts one LAN device to an already running profile. It reuses
the existing SOCKS implementation and SSH connection, including jump routes.
It does not use Xray, install a VPN, or change the remote servers.

Example for a TV on the same Wi-Fi subnet as the Linux computer:

```bash
ssh-tunnel-lan check russia151
sudo "$HOME/.local/bin/ssh-tunnel-lan" start russia151 --client 192.168.0.172
sudo "$HOME/.local/bin/ssh-tunnel-lan" status
```

Wait for `READY` before changing the TV. Preserve its original network settings,
then keep its current IPv4 address and netmask, and use the printed computer
address for both gateway and DNS. Disable IPv6 on that device for this IPv4-only
test. The computer and its SSH profile must remain running on the same LAN.
After verifying video playback, reserve both addresses in the router's DHCP
settings before depending on this setup long-term.

TCP traffic and DNS queries cross the existing SOCKS/SSH connection. DNS UDP
requests are converted to TCP, because OpenSSH local forwarding carries TCP.
UDP port 443 is rejected only for this client so YouTube can fall back from
QUIC to TCP. Other UDP, including NTP, and ICMP use the ordinary connection;
this mode does not promise to tunnel every protocol. LAN destinations remain
directly accessible. Existing Firefox/Codex proxy settings are unchanged.

The controller requires `sudo` for four dedicated `STLAN_*` iptables chains,
IPv4 forwarding on the selected interface, and a temporary systemd service
whose adapter runs as the desktop user. It preserves the original forwarding/ICMP-redirect settings,
refuses conflicting chains/ports/services, and rolls back on startup failure.
It never flushes existing firewall chains or modifies the computer's default
route, system DNS, SSH profile, or router. The new listeners accept requests
only from the selected client and the computer's own IPv4 address.

To undo the test, return the TV's network configuration to automatic (DHCP),
then run:

```bash
sudo "$HOME/.local/bin/ssh-tunnel-lan" stop
```

This first version is deliberately temporary: it is not enabled at boot.
After reboot, run `start` again or restore the TV's automatic settings.
`check` verifies the active profile owns the SOCKS port, YouTube HTTPS responds,
and DNS-over-TCP works through that endpoint. Tests cover the unprivileged
adapter, source restrictions, and mocked startup rollback. An optional kernel
test verifies real TCP/DNS REDIRECT in a disposable network namespace, without
changing host network rules (run from the repository root):

```bash
sudo unshare --net env SSH_TUNNEL_TEST_NETNS=1 \
    python3 -B tests/integration/test_lan_bridge.py
```

A real TV playback test is still necessary after firewall setup.

## Uninstall

Remove a profile with:

```bash
./uninstall.sh --profile main --yes
```
