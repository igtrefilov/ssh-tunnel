# SSH Tunnel for macOS

Native macOS client for the repository's existing SSH/SOCKS gateway. It has a
SwiftUI window and menu-bar controls. It uses macOS Network Extension to route
TCP and UDP from selected applications without configuring a proxy in each
application. This is a per-app transparent proxy, not a packet VPN for the
entire machine.

## Using the app

1. Put the signed SSH Tunnel app in `/Applications` and open it.
2. Enter the gateway address, SSH user and port (typically `ssh-tun:2222`),
   and the SOCKS port on the gateway (normally `1080`, bound to loopback).
3. Choose an authorized SSH private key file. Obtain the gateway's public
   *host* key from a trusted source, and paste its type and base64 fields, for
   example the first two fields of the gateway's `ssh_host_ed25519_key.pub`.
   A client public key, bare fingerprint, or unverified scan is not a host key.
   A passphrase-protected client key must already be unlocked in the SSH agent.
4. Optionally add more gateway addresses or configure a jump host with its own
   trusted host key and client identity. Save distinct configurations as profiles.
5. Under Applications, select one or more app bundles. You can also enter the
   signing ID of a helper explicitly. Connect and approve the system extension
   when prompted by macOS. Leave SSH Tunnel running while connected.

The app monitors the SSH forward and retries transient failures. It does not
automatically accept changed SSH host keys. SSH opens a private Unix-domain
socket in a user-owned directory with mode 0700. The socket is mode 0600, so no
unauthenticated TCP proxy is exposed to other local users. The extension gets
only the socket path and app selection. The private key is not embedded in the
app and is never passed to the extension.

### Differences from Android

- Profile behavior and the gateway protocols are carried over, but Android
  system features such as boot receivers, notifications and APK updates are not.
  The Mac version uses a menu-bar status and a bounded in-app event log.
- macOS may run DNS resolution for an app outside the transparent proxy, even
  if that app's resulting TCP connection is forwarded by hostname. This version
  does not promise to hide or enforce DNS routing. [Apple's transparent proxy
  documentation](https://developer.apple.com/documentation/networkextension/netransparentproxyprovider)
  explains that transparent-proxy flows use the system DNS settings.
- Matching uses the source signing ID and dotted helper IDs. Unrelated helper
  IDs must be selected explicitly. This is not a security boundary between
  mutually untrusted local applications, nor a system-wide kill switch.
- The extension rejects a selected flow if the active tunnel can't forward it,
  rather than forwarding the flow directly. When the extension itself is
  stopped or unavailable, macOS resumes ordinary networking. This is not an
  always-on or fail-closed VPN.

## Build and verification

Requires macOS 13 or later for runtime, and Xcode with the macOS SDK and XcodeGen
for building. From this directory:

```sh
swift test
xcodegen generate
xcodebuild -project SSHTunnel.xcodeproj -scheme SSHTunnel -configuration Debug \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
```

The unsigned build is for CI and compilation checks only. The macOS workflow
builds the app and embedded extension on Apple Silicon and Intel, and runs an
integration probe through the same SSH configuration and SOCKS stream as the app,
with temporary test keys. It tests TCP, HEV UDP-in-TCP, direct and jump routes,
and rejection of wrong host keys. It does not activate the system extension.

### Signing and end-to-end acceptance

For distribution outside the Mac App Store, enable Network Extension for
Developer ID in the Apple developer account, configure the app and system
extension bundle identifiers and their matching profiles, and sign both with
Developer ID Application. Give the app the system extension installation
entitlement, and use the developer team's System Extension Network Extension
entitlement in the corresponding profiles. Set the development team and the
profile per target in Xcode. For direct distribution, notarize and staple the
signed app. Do not commit credentials, private SSH keys, or signing profiles.
See [Apple's provider deployment guide](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment).

On an interactive Mac with the signed app installed, verify these scenarios
before treating the app as production-ready:

1. Approve both the system extension and the proxy configuration. Confirm the
   app reports Connected only once the gateway SOCKS service responds.
2. With two apps talking to the same test endpoint, choose one app and verify
   on the server that only its connection exits through the gateway. Repeat
   with a browser that uses a helper process. Check a TCP request, UDP traffic,
   and record DNS separately.
3. Repeat with a jump profile. Replace each SSH host key in turn with an
   incorrect key and verify the corresponding handshake is rejected.
4. Drop SSH during traffic, then restore it. Check reconnection and confirm a
   selected flow does not fall back to the direct connection while the proxy
   remains active. Repeat with sleep/wake and a switch between networks.
5. Disconnect, then quit the app. Check that normal routing is restored, no SSH
   subprocess remains, and a second connection can be started cleanly.
