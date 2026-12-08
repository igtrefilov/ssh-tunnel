import AppKit
import Security
import SwiftUI
import TunnelCore
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let tunnel = TunnelController()

    func applicationWillTerminate(_ notification: Notification) { tunnel.stop() }
}

@main
struct SSHTunnelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("SSH Tunnel", id: "main") {
            TunnelWindow(tunnel: delegate.tunnel)
        }
        .defaultSize(width: 720, height: 670)
        MenuBarExtra("SSH Tunnel", systemImage: delegate.tunnel.connected ? "lock.shield.fill" : "lock.shield") {
            TunnelMenu(tunnel: delegate.tunnel)
        }
    }
}

private struct TunnelMenu: View {
    @ObservedObject var tunnel: TunnelController
    @Environment(\.openWindow) var openWindow

    var body: some View {
        Text(tunnel.status)
        Button("Open SSH Tunnel") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        if tunnel.running { Button("Disconnect") { tunnel.stop() } }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }
}

@MainActor
private struct TunnelWindow: View {
    @ObservedObject var tunnel: TunnelController
    @AppStorage("sshTunnelProfilesV1") private var saved = Data()
    @AppStorage("sshTunnelActiveProfileV1") private var savedSelection = ""
    @State private var profiles = [Profile]()
    @State private var draft = Profile()
    @State private var selected: UUID?
    @State private var tab = 0
    @State private var appIdentifier = ""
    @State private var message: String?
    @State private var deleteConfirmation = false
    @State private var loaded = false

    private var dirty: Bool { draft != profiles.first(where: { $0.id == selected }) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: tunnel.connected ? "lock.shield.fill" : "lock.shield")
                    .font(.largeTitle).foregroundStyle(tunnel.connected ? Color.green : Color.accentColor)
                VStack(alignment: .leading) {
                    Text("SSH Tunnel").font(.title2.bold())
                    Text(tunnel.status).foregroundStyle(.secondary)
                }
                Spacer()
                Button(tunnel.running ? "Disconnect" : "Connect") {
                    if tunnel.running { tunnel.stop() }
                    else { connect() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(tunnel.activating)
            }
            .padding(18)
            if !tunnel.detail.isEmpty {
                Text(tunnel.detail).font(.caption).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], 16)
            }
            Divider()
            HStack {
                Picker("Profile", selection: Binding(get: { selected }, set: select)) {
                    ForEach(profiles) { profile in Text(profile.name).tag(Optional(profile.id)) }
                }
                .frame(maxWidth: 350)
                .disabled(dirty || tunnel.activating)
                Button("New") { newProfile(copy: false) }.disabled(dirty || tunnel.activating)
                Button("Duplicate") { newProfile(copy: true) }.disabled(dirty || tunnel.activating)
                Button("Delete", role: .destructive) { deleteConfirmation = true }
                    .disabled(dirty || tunnel.activating || selected == nil)
                Spacer()
                if dirty {
                    Button("Revert") {
                        if let profile = profiles.first(where: { $0.id == selected }) { draft = profile }
                    }
                    Button("Save") { _ = save(reconnect: true) }.keyboardShortcut("s")
                }
            }
            .padding(12)

            TabView(selection: $tab) {
                connection.tabItem { Label("Connection", systemImage: "network") }.tag(0)
                applications.tabItem { Label("Applications", systemImage: "square.grid.2x2") }.tag(1)
                diagnostics.tabItem { Label("Diagnostics", systemImage: "list.bullet.rectangle") }.tag(2)
            }
            .padding([.horizontal, .bottom], 12)
        }
        .frame(minWidth: 655, minHeight: 575)
        .onAppear(perform: load)
        .alert("SSH Tunnel", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
        .confirmationDialog("Delete this profile?", isPresented: $deleteConfirmation) {
            Button("Delete", role: .destructive, action: deleteProfile)
        }
    }

    private var connection: some View {
        ScrollView {
            Form {
                Section("Profile") {
                    TextField("Name", text: $draft.name)
                    TextField("Gateway SOCKS port", text: $draft.socksPort)
                }
                Section("Gateway") {
                    HStack {
                        Picker("Active address", selection: $draft.activeGateway) {
                            ForEach(draft.gateways) { host in
                                Text(host.host.isEmpty ? "New address" : host.host).tag(Optional(host.id))
                            }
                        }
                        Button("Add address") {
                            let host = SSHHost()
                            draft.gateways.append(host)
                            draft.activeGateway = host.id
                        }
                        Button("Remove") {
                            let activeGateway = draft.activeGateway
                            draft.gateways.removeAll { $0.id == activeGateway }
                            draft.activeGateway = draft.gateways.first?.id
                        }
                        .disabled(draft.gateways.count <= 1)
                    }
                    if let index = draft.gateways.firstIndex(where: { $0.id == draft.activeGateway }) {
                        HostFields(host: $draft.gateways[index])
                            .id(draft.gateways[index].id)
                    }
                }
                Section("Jump host") {
                    Toggle("Connect through a jump host", isOn: $draft.useJump)
                    if draft.useJump { HostFields(host: $draft.jump) }
                }
            }
            .formStyle(.grouped)
        }
    }

    private var applications: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Only selected applications are sent through the tunnel.")
                .font(.headline)
            Text("macOS may resolve DNS outside the tunnel. Keep SSH Tunnel open while connected.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Choose applications…", action: chooseApps)
                Spacer()
                TextField("Signing identifier", text: $appIdentifier).onSubmit(addIdentifier)
                Button("Add", action: addIdentifier)
            }
            List {
                ForEach(draft.applications, id: \.self) { identifier in
                    HStack {
                        Label(identifier, systemImage: "app.dashed")
                            .textSelection(.enabled)
                        Spacer()
                        Button(role: .destructive) {
                            draft.applications.removeAll { $0 == identifier }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(identifier)")
                    }
                }
            }
        }
        .padding()
    }

    private var diagnostics: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Connection events").font(.headline)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tunnel.events.joined(separator: "\n"), forType: .string)
                }
            }
            ScrollView {
                Text(tunnel.events.isEmpty ? "No events yet." : tunnel.events.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let decoded = try? JSONDecoder().decode([Profile].self, from: saved), !decoded.isEmpty {
            profiles = decoded
        } else {
            profiles = [Profile()]
        }
        select(UUID(uuidString: savedSelection) ?? profiles.first?.id)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(profiles) { saved = data }
        savedSelection = selected?.uuidString ?? ""
    }

    private func select(_ id: UUID?) {
        guard let profile = profiles.first(where: { $0.id == id }) ?? profiles.first else { return }
        let reconnect = selected != nil && selected != profile.id && tunnel.running
        selected = profile.id
        draft = profile
        persist()
        if reconnect { tunnel.start(profile) }
    }

    private func newProfile(copy: Bool) {
        var entry = copy ? draft : Profile()
        let base = copy ? draft.name + " Copy" : "New profile"
        var name = base
        var ordinal = 2
        while profiles.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            name = "\(base) \(ordinal)"
            ordinal += 1
        }
        entry.id = UUID()
        entry.name = name
        profiles.append(entry)
        if tunnel.running { tunnel.stop() }
        select(entry.id)
    }

    private func deleteProfile() {
        if tunnel.running { tunnel.stop() }
        profiles.removeAll { $0.id == selected }
        if profiles.isEmpty { profiles = [Profile()] }
        select(profiles.first?.id)
    }

    private func save(reconnect: Bool) -> Bool {
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.name.isEmpty, !profiles.contains(where: {
            $0.id != draft.id && $0.name.caseInsensitiveCompare(draft.name) == .orderedSame
        }), let index = profiles.firstIndex(where: { $0.id == draft.id }) else {
            message = "Choose a unique, nonempty profile name."
            return false
        }
        profiles[index] = draft
        persist()
        if reconnect && tunnel.running { tunnel.start(draft) }
        return true
    }

    private func connect() {
        do { try draft.validate() }
        catch { message = error.localizedDescription; return }
        if save(reconnect: false) { tunnel.start(draft) }
    }

    private func chooseApps() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK {
            for url in panel.urls {
                var code: SecStaticCode?
                var info: CFDictionary?
                if SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
                   let code, SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
                   let identifier = (info as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String {
                    insert(identifier)
                } else if let identifier = Bundle(url: url)?.bundleIdentifier {
                    insert(identifier)
                } else {
                    message = "Could not read the signing identifier for \(url.lastPathComponent)."
                }
            }
        }
    }

    private func insert(_ identifier: String) {
        guard RoutePolicy.validIdentifier(identifier) else {
            message = "The application signing identifier is invalid."
            return
        }
        if !draft.applications.contains(identifier) {
            draft.applications.append(identifier)
            draft.applications.sort()
        }
    }

    private func addIdentifier() {
        insert(appIdentifier.trimmingCharacters(in: .whitespacesAndNewlines))
        appIdentifier = ""
    }
}

private struct HostFields: View {
    @Binding var host: SSHHost

    var body: some View {
        TextField("Address", text: $host.host, prompt: Text("vpn.example.com"))
        TextField("SSH port", text: $host.port)
        TextField("User", text: $host.user)
        HStack {
            TextField("Private key file", text: $host.identity)
            Button("Choose…") {
                let file = NSOpenPanel()
                file.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
                file.showsHiddenFiles = true
                if file.runModal() == .OK, let url = file.url { host.identity = url.path }
            }
        }
        TextField("Trusted SSH host key", text: $host.hostKey, prompt: Text("ssh-ed25519 AAAA…"))
        Text("Paste the public host key from a trusted source, without the hostname or comment.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
