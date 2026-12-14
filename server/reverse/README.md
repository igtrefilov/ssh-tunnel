# Optional reverse SSH link

Use this when the jump host has trouble opening new TCP connections to the
gateway. The gateway maintains one outbound SSH connection to the jump host.
New client connections share that connection. Clients continue to verify
the original gateway host key.

```text
Android or Linux -> jump SSH -> 127.0.0.1:12223 on jump
                                | reverse forward initiated by gateway
                                v
                         127.0.0.1:2222 on gateway -> SOCKS5
```

The jump host redirects new local TCP connections from the selected account
to the exact gateway IPv4 address and port. This includes other programs
running as that user. Existing sessions keep their original path. The
watcher checks the loopback listener and its owner every four seconds.
When the listener disappears, new connections use the original direct path.
An outage can still interrupt sessions. SSH keepalives detect a dead link,
and systemd retries four seconds after the SSH process exits.

## Install from a fresh clone

Run commands from the repository root on the indicated machine. The target
environment is Ubuntu 24.04 with Python 3, OpenSSH and systemd. The jump host
also needs iproute2, nftables with `destroy table` support, the usual
`sshd_config.d/*.conf` include and a running `ssh.service`. Use a gateway
with a stable IPv4 address visible to the jump host. The address used by
clients must match this address.

Examples use documentation addresses. Substitute the gateway IP for
`192.0.2.151`, jump IP for `192.0.2.193` and existing jump user for
`jump-user`. The identifiers `151` and `193` in service names are defaults.
Override them with `--gateway-id` and `--jump-id` for additional pairs.
Use matching `--gateway-port`, `--jump-port` and `--return-port` on both
sides if changing the defaults 2222, 22 and 12223. Reserve a distinct return
port for each link. Add `--dry-run` to preview either installation.

1. Install the [gateway](../gateway/README.md) and
   [jump host](../jump-host/README.md) as usual. For the existing Android
   release, use `server/gateway/keys/android-client.pub` on both hosts.
   For example, on a fresh gateway run

   ```bash
   sudo server/gateway/deploy.sh --public-key-file server/gateway/keys/android-client.pub
   ```

   On the jump host run

   ```bash
   sudo server/jump-host/deploy.sh --ssh-user jump-user --gateway-host 192.0.2.151 \
       --public-key-file server/gateway/keys/android-client.pub
   ```

   Add Linux public keys separately. Preserve host keys when rebuilding a
   machine with existing pinned clients. The reverse link uses an independent
   identity and requires no APK rebuild or change to the client profile.

2. On the gateway generate or reuse its service key.

   ```bash
   sudo server/reverse/deploy.py prepare
   ```

   Save the printed public line on the jump host as `/tmp/return.pub` using
   a trusted transfer. Keep the private key in `/etc/ssh-return-193/identity`
   on the gateway. Obtain the jump host's public key from
   `/etc/ssh/ssh_host_ed25519_key.pub` and copy it to the gateway as
   `/tmp/jump-host.pub`. Verify both fingerprints using `ssh-keygen -lf`
   against the originals before installation.

3. On the jump host install the restricted service account and watcher.

   ```bash
   sudo server/reverse/deploy.py jump --ssh-user jump-user \
       --gateway-host 192.0.2.151 --public-key-file /tmp/return.pub
   ```

   This installs the `revtun151` system account, a dedicated SSH drop-in
   and the `ssh-return-151-route` service. The installer checks the effective
   SSH configuration before reloading sshd. It leaves client keys intact.
   The watcher owns only the `ip ssh_return_151` nftables table.

4. On the gateway start the persistent connection.

   ```bash
   sudo server/reverse/deploy.py gateway --jump-host 192.0.2.193 \
       --public-key-file /tmp/jump-host.pub
   ```

   The service pins the jump host key and reads its credentials through
   systemd. A conflicting key stops installation. Investigate host changes
   before replacing any pin. Installing an updated unit may restart the link.

## Verify

On the gateway check `systemctl status ssh-return-193` and
`sudo journalctl -u ssh-return-193 -n 20`. During retries the process can
be active before authentication completes. On the jump host check

```bash
systemctl status ssh-return-151-route
sudo ss -lntpe 'sport = :12223'
sudo nft list table ip ssh_return_151
```

Expect a loopback listener owned by the UID of `revtun151`. Open a **new**
client SSH session and check that the redirect counter increments and the
gateway accepts the client's key from loopback. Traffic in an existing
session does not increment the counter. The listener check alone cannot
verify the SOCKS backend.

## Roll back to direct forwarding

On the jump host run `sudo systemctl disable --now ssh-return-151-route`.
The stop hook deletes the dedicated table. Confirm it is absent with
`sudo nft list tables`. After reverse sessions drain, run
`sudo systemctl disable --now ssh-return-193` on the gateway. Stopping
this service closes any remaining reverse sessions. These commands retain
the service files, restricted account and keys for later reuse.
