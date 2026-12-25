//
//  main.swift — Devstia launcher (macOS, Apple Silicon only, vfkit backend)
//
//  Flow:
//    launch -> if ~/Library/Application Support/Devstia/disk.img is missing,
//              decompress Resources/disk.img.gz into it (progress bar) and grow
//              the sparse file to 1TiB -> boot vfkit -> wait for HestiaCP ->
//              start the 127.0.0.1 forwarder -> open https://cp.dev.pw:8083
//    close window / quit -> graceful `sudo systemctl poweroff` over ssh,
//              wait for vfkit to exit, then SIGTERM/SIGKILL.
//
//  Networking: vfkit `nat` (VZ NAT) gives the guest outbound internet and a
//  host-reachable 192.168.64.x address (read from /var/db/dhcpd_leases).
//  VZ has no port forwarding, so Forwarder binds 127.0.0.1:80/443/8083/8022
//  and relays bytes to the guest. cp.dev.pw and *.dev.pw are public DNS
//  records pointing at 127.0.0.1, so no local resolver is needed.
//
//  Build: ./build-all.sh (build-app.sh compiles this, build-vm.sh embeds the
//  disk image and re-signs).
//

import AppKit
import Foundation
import Network
import Darwin

let kMAC = "52:54:00:12:34:56"
let kReadyTimeout: TimeInterval = 300
let kPanelHost = "cp.dev.pw"
let kPanelPort: UInt16 = 8083
let kDiskSparseBytes: Int64 = Int64(1) << 40      // 1 TiB virtual disk

// host loopback port -> guest port
let kForwards: [(UInt16, UInt16)] = [(80, 80), (443, 443), (8083, 8083), (8022, 22)]

// MARK: - Forwarder

/// Relays 127.0.0.1:<port> to <guestIP>:<port>.
final class Forwarder {
    private var listeners: [NWListener] = []
    private let queue = DispatchQueue(label: "devstia.forwarder", attributes: .concurrent)
    private let guestIP: String

    init(guestIP: String) { self.guestIP = guestIP }

    func start() {
        for (hostPort, guestPort) in kForwards {
            guard let local = NWEndpoint.Port(rawValue: hostPort),
                  let remote = NWEndpoint.Port(rawValue: guestPort) else { continue }

            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: local)

            do {
                let l = try NWListener(using: params)
                l.newConnectionHandler = { [weak self] inbound in
                    guard let self = self else { return }
                    self.accept(inbound,
                                to: NWEndpoint.hostPort(host: NWEndpoint.Host(self.guestIP), port: remote))
                }
                l.stateUpdateHandler = { state in
                    if case .failed(let err) = state {
                        NSLog("forwarder \(hostPort) failed: \(err)")
                    }
                }
                l.start(queue: queue)
                listeners.append(l)
            } catch {
                NSLog("forwarder \(hostPort) could not start: \(error)")
            }
        }
    }

    func stop() {
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
    }

    private func accept(_ inbound: NWConnection, to dest: NWEndpoint) {
        let outbound = NWConnection(to: dest, using: .tcp)
        inbound.start(queue: queue)
        outbound.start(queue: queue)
        pump(inbound, outbound)
        pump(outbound, inbound)
    }

    /// Copy bytes one way until the source is done, then half-close the destination.
    private func pump(_ src: NWConnection, _ dst: NWConnection) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let data = data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr == nil && !isComplete {
                        self.pump(src, dst)
                    } else if isComplete {
                        dst.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { _ in dst.cancel() })
                    }
                })
            } else if isComplete || error != nil {
                dst.send(content: nil, contentContext: .finalMessage, isComplete: true,
                         completion: .contentProcessed { _ in dst.cancel() })
            } else {
                self.pump(src, dst)
            }
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var statusLabel: NSTextField!
    var openButton: NSButton!
    var progressBar: NSProgressIndicator!
    var vm: Process?
    var forwarder: Forwarder?
    var panelURL: URL?
    var guestIP: String?
    var bootTimer: Timer?
    var bootStart: Date?
    var aboutWindow: NSWindow?

    let fm = FileManager.default

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.regular)          // stays in the Dock
        setupMenu()
        buildWindow()
        installKey()
        prepareAndBoot()
    }

    // MARK: menu

    /// Devstia menu: About <name>, separator, Quit <name>.
    func setupMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu

        let about = NSMenuItem(title: "About",
                               action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        appMenu.addItem(.separator())
        let addTrust = NSMenuItem(title: "Add certificate trust",
                                  action: #selector(menuAddTrust), keyEquivalent: "")
        addTrust.target = self
        appMenu.addItem(addTrust)
        let removeTrust = NSMenuItem(title: "Remove certificate trust",
                                     action: #selector(menuRemoveTrust), keyEquivalent: "")
        removeTrust.target = self
        appMenu.addItem(removeTrust)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit",
                                   action: #selector(NSApplication.terminate(_:)),
                                   keyEquivalent: "q"))

        NSApp.mainMenu = main
    }

    // MARK: certificate trust menu

    /// Re-install the guest's Devstia Local CA: drop any existing copy, fetch
    /// the current CA from the guest if it is running, then trust it again.
    @objc func menuAddTrust() {
        status("Adding certificate trust…")
        DispatchQueue.global(qos: .userInitiated).async {
            let caURL = self.trustCAPath()
            if let ip = self.guestIP {
                let ca = self.sshCapture(ip, "sudo -n cat /etc/hcpp-devpw/ca.crt")
                if ca.0 == 0, ca.1.contains("BEGIN CERTIFICATE") {
                    try? ca.1.write(to: caURL, atomically: true, encoding: .utf8)
                }
            }
            self.removeTrustInternal()
            let haveCA = ((try? String(contentsOf: caURL, encoding: .utf8)) ?? "").contains("BEGIN CERTIFICATE")
            if haveCA {
                self.installTrust(caURL)
                self.installFirefoxEnterpriseRoots()
                let ok = self.caIsTrusted(caURL)
                DispatchQueue.main.async {
                    self.status(ok ? "Certificate trust added" : "Could not add certificate trust")
                    self.alert(ok ? "The Devstia wildcard certificate is trusted."
                                  : "Could not add the Devstia certificate trust.")
                }
            } else {
                DispatchQueue.main.async {
                    self.status("No certificate available — start the VM first")
                    self.alert("No dev-pw certificate found. Start the VM so the guest can issue it, then try again.")
                }
            }
        }
    }

    /// Remove the CA from the System keychain and stop Firefox using the
    /// macOS enterprise roots.
    @objc func menuRemoveTrust() {
        status("Removing certificate trust…")
        DispatchQueue.global(qos: .userInitiated).async {
            self.removeTrustInternal()
            self.removeFirefoxEnterpriseRoots()
            DispatchQueue.main.async {
                self.status("Certificate trust removed")
                self.alert("The Devstia certificate trust was removed from the System keychain.")
            }
        }
    }

    /// Ask for admin (one osascript prompt) and delete "Devstia Local CA"
    /// from the System keychain. Silent when it is not there.
    func removeTrustInternal() {
        let shell = "/usr/bin/security delete-certificate -c 'Devstia Local CA' " +
            "/Library/Keychains/System.keychain >/dev/null 2>&1 || true"
        _ = runCapture("/usr/bin/osascript", [
            "-e", "do shell script \"\(shell)\" with administrator privileges"])
    }

    func removeFirefoxEnterpriseRoots() {
        let base = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Firefox/Profiles")
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return }
        for d in dirs {
            let userjs = d.appendingPathComponent("user.js")
            guard let existing = try? String(contentsOf: userjs, encoding: .utf8) else { continue }
            let kept = existing.components(separatedBy: .newlines)
                .filter { !$0.contains("security.enterprise_roots.enabled") }
            try? (kept.joined(separator: "\n") + "\n").write(to: userjs, atomically: true, encoding: .utf8)
        }
    }

    func trustCAPath() -> URL {
        supportDir().appendingPathComponent("devpw-ca.crt")
    }

    func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = "Devstia Personal Web"
        a.informativeText = text
        a.addButton(withTitle: "OK")
        a.runModal()
    }

    /// Small title-less About window: icon, bold name, version, copyright.
    @objc func showAbout() {
        if aboutWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 210),
                             styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false

            let icon = NSImageView(frame: NSRect(x: 118, y: 122, width: 64, height: 64))
            if let u = Bundle.main.url(forResource: "dev_pw", withExtension: "icns") {
                icon.image = NSImage(contentsOf: u)
            }
            if icon.image == nil { icon.image = NSApp.applicationIconImage }
            icon.imageScaling = .scaleProportionallyUpOrDown

            let name = NSTextField(labelWithString: "Devstia Personal Web")
            name.font = NSFont.boldSystemFont(ofSize: 15)
            name.alignment = .center
            name.frame = NSRect(x: 16, y: 92, width: 268, height: 22)

            let version = NSTextField(labelWithString: "Version 2.0.0")
            version.font = NSFont.systemFont(ofSize: 12)
            version.alignment = .center
            version.frame = NSRect(x: 16, y: 70, width: 268, height: 18)

            let copyright = NSTextField(wrappingLabelWithString:
                "Copyright © 2026 Virtuosoft - All rights reserved.")
            copyright.font = NSFont.systemFont(ofSize: 11)
            copyright.alignment = .center
            copyright.frame = NSRect(x: 16, y: 34, width: 268, height: 32)

            for v in [icon, name, version, copyright] {
                w.contentView?.addSubview(v)
            }
            w.center()
            aboutWindow = w
        }
        aboutWindow?.center()
        aboutWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Closing the window only hides it; the VM keeps running in the Dock.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Clicking the Dock icon brings the hidden window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func applicationWillTerminate(_ note: Notification) { stopVM() }

    // MARK: window

    func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 190),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "Devstia Personal Web"
        window.center()
        window.delegate = self

        // Layout (460x190 content view), all centred horizontally:
        //   icon 64x64 at y=112, status label y=84, progress y=60, buttons y=20.
        let iconView = NSImageView(frame: NSRect(x: 198, y: 112, width: 64, height: 64))
        if let iconURL = Bundle.main.url(forResource: "dev_pw", withExtension: "icns") {
            iconView.image = NSImage(contentsOf: iconURL)
        }
        if iconView.image == nil { iconView.image = NSApp.applicationIconImage }
        iconView.imageScaling = .scaleProportionallyUpOrDown

        statusLabel = NSTextField(labelWithString: "Starting…")
        statusLabel.frame = NSRect(x: 20, y: 84, width: 420, height: 20)
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byTruncatingTail

        progressBar = NSProgressIndicator(frame: NSRect(x: 20, y: 60, width: 420, height: 16))
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.isHidden = true

        // Two 150pt buttons, 10pt apart, centred in the 460pt content view:
        // (460 - 310) / 2 = 75.
        openButton = NSButton(title: "Open HestiaCP", target: self, action: #selector(openPanel))
        openButton.frame = NSRect(x: 75, y: 20, width: 150, height: 32)
        openButton.isEnabled = false

        let quitButton = NSButton(title: "Stop VM & Quit", target: self, action: #selector(quit))
        quitButton.frame = NSRect(x: 235, y: 20, width: 150, height: 32)

        for v in [iconView, statusLabel!, progressBar!, openButton!, quitButton] {
            window.contentView?.addSubview(v)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openPanel() {
        if let u = panelURL { NSWorkspace.shared.open(u) }
    }

    @objc func quit() { NSApp.terminate(nil) }

    // MARK: graceful shutdown (30s countdown with progress)

    var shuttingDown = false
    let shutdownSeconds = 30

    // Cmd-Q / Quit menu / "Stop VM & Quit" button all come through here.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if vm?.isRunning == true && !shuttingDown {
            // Make sure the shutdown countdown is visible (window may be hidden).
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            startShutdown()
            return .terminateLater
        }
        return .terminateNow
    }

    // Red close button: hide the window (app stays in the Dock, VM keeps
    // running). Quitting still goes through applicationShouldTerminate.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        window.orderOut(nil)
        return false
    }

    func startShutdown() {
        shuttingDown = true
        bootTimer?.invalidate(); bootTimer = nil
        openButton.isEnabled = false
        progressBar.isHidden = false
        progressBar.doubleValue = 100
        status("Shutting down the VM… \(shutdownSeconds)s")
        DispatchQueue.global(qos: .userInitiated).async { self.shutdownSequence() }
    }

    func shutdownSequence() {
        if let ip = guestIP, fm.fileExists(atPath: keyURL().path) {
            runSSH(ip, "sudo -n systemctl poweroff")
        }

        var remaining = shutdownSeconds
        while remaining > 0 && vm?.isRunning == true {
            let pct = Double(remaining) / Double(shutdownSeconds) * 100
            DispatchQueue.main.async {
                self.progressBar.doubleValue = pct
                self.status("Shutting down the VM… \(remaining)s")
            }
            Thread.sleep(forTimeInterval: 1)
            remaining -= 1
        }

        // if the VM ended early, show zero for a beat before the window goes away
        DispatchQueue.main.async {
            self.progressBar.doubleValue = 0
            self.status("Shutting down the VM… 0s")
        }
        Thread.sleep(forTimeInterval: 1)

        // still alive after 30s: SIGTERM, wait, SIGKILL
        if let p = vm, p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(8)
            while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        vm = nil
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    // MARK: paths

    func res(_ name: String) -> URL {
        Bundle.main.resourceURL!.appendingPathComponent(name)
    }

    func supportDir() -> URL {
        let d = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Devstia", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func diskURL() -> URL { supportDir().appendingPathComponent("disk.img") }
    func keyURL() -> URL { supportDir().appendingPathComponent("devstia_key") }

    /// Copy the bundled deploy key next to the disk so `ssh -i` can use it.
    func installKey() {
        let src = res("devstia_key")
        let dst = keyURL()
        if fm.fileExists(atPath: src.path) {
            try? fm.removeItem(at: dst)
            try? fm.copyItem(at: src, to: dst)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        }
    }

    // MARK: first run (decompress embedded disk)

    func prepareAndBoot() {
        let disk = diskURL()
        if fm.fileExists(atPath: disk.path) {
            boot()
            return
        }

        let gz = res("disk.img.gz")
        guard fm.fileExists(atPath: gz.path) else {
            status("disk.img.gz missing from the app bundle")
            return
        }
        let sizeText = (try? String(contentsOf: res("disk.img.size"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let total = Int64(sizeText) ?? 0

        status("Preparing VM disk (first run)…")
        showProgress(0)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.decompress(gz, to: disk, total: total)
            } catch {
                DispatchQueue.main.async {
                    self.hideProgress()
                    self.status("Could not prepare disk: \(error.localizedDescription)")
                }
                return
            }
            // grow the sparse file to a 1TiB virtual disk; the guest grows the
            // partition/filesystem with devstia-growroot.service on boot
            let fd = Darwin.open(disk.path, O_WRONLY)
            if fd >= 0 {
                _ = ftruncate(fd, kDiskSparseBytes)
                Darwin.close(fd)
            }
            DispatchQueue.main.async {
                self.hideProgress()
                self.boot()
            }
        }
    }

    /// Stream `gzip -dc` into the destination file, reporting progress.
    func decompress(_ src: URL, to dst: URL, total: Int64) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-dc", src.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice

        fm.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }

        try p.run()
        let h = pipe.fileHandleForReading
        var written: Int64 = 0
        while true {
            let data = h.availableData
            if data.isEmpty { break }
            try out.write(contentsOf: data)
            written += Int64(data.count)
            let pct = total > 0 ? min(100.0, Double(written) / Double(total) * 100.0) : 0.0
            DispatchQueue.main.async { self.progressBar.doubleValue = pct }
        }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "devstia", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "gzip failed (\(p.terminationStatus))"])
        }
    }

    func showProgress(_ pct: Double) {
        progressBar.doubleValue = pct
        progressBar.isHidden = false
    }

    func hideProgress() {
        progressBar.isHidden = true
    }

    // MARK: boot

    func boot() {
        let vfkit = res("vfkit")
        let disk  = diskURL()
        let vars  = supportDir().appendingPathComponent("efivars.fd")
        let log   = supportDir().appendingPathComponent("console.log")

        guard fm.isExecutableFile(atPath: vfkit.path) else {
            status("vfkit missing from the app bundle")
            return
        }

        let hostMB = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
        let memMB  = min(8192, max(2048, hostMB / 2))
        let cpus   = 4

        let args = [
            "--cpus", "\(cpus)",
            "--memory", "\(memMB)",
            "--bootloader", "efi,variable-store=\(vars.path),create",
            "--device", "virtio-blk,path=\(disk.path)",
            "--device", "virtio-net,nat,mac=\(kMAC)",
            "--device", "virtio-rng",
            "--device", "virtio-serial,logFilePath=\(log.path)"
        ]

        let p = Process()
        p.executableURL = vfkit
        p.arguments = args
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                if self.vm === proc {
                    self.bootTimer?.invalidate(); self.bootTimer = nil
                    self.status("VM exited (\(proc.terminationStatus))")
                    self.vm = nil
                }
            }
        }
        do {
            try p.run()
            vm = p
            status("Booting VM…")
            startBootProgress()
            waitUntilReady()
        } catch {
            status("Could not start vfkit: \(error.localizedDescription)")
        }
    }

    // MARK: readiness

    /// Boot progress: 0 -> 100% over 30s while waiting for the panel port.
    func startBootProgress() {
        bootStart = Date()
        showProgress(0)
        bootTimer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, let s = self.bootStart else { return }
            let pct = min(100.0, Date().timeIntervalSince(s) / 30.0 * 100.0)
            self.progressBar.doubleValue = pct
        }
        RunLoop.main.add(t, forMode: .common)
        bootTimer = t
    }

    /// Guest is ready: jump the bar to 100%, hold 1s, then open the browser.
    func finishBootProgress(_ ip: String) {
        bootTimer?.invalidate(); bootTimer = nil
        progressBar.doubleValue = 100
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.ready(ip)
        }
    }

    func waitUntilReady() {
        let deadline = Date().addingTimeInterval(kReadyTimeout)
        DispatchQueue.global(qos: .userInitiated).async {
            while Date() < deadline {
                for ip in self.candidateIPs() {
                    if self.tcpUp(ip, kPanelPort) {
                        DispatchQueue.main.async { self.finishBootProgress(ip) }
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 1)
            }
            DispatchQueue.main.async {
                self.bootTimer?.invalidate(); self.bootTimer = nil
                self.status("VM did not come up in time — see console.log")
            }
        }
    }

    func ready(_ ip: String) {
        guestIP = ip
        forwarder?.stop()
        forwarder = Forwarder(guestIP: ip)
        forwarder?.start()
        panelURL = URL(string: "https://\(kPanelHost):\(kPanelPort)/")
        status("Securing *.dev.pw…")
        DispatchQueue.global(qos: .userInitiated).async {
            self.ensureLocalTrust(ip)
            DispatchQueue.main.async {
                self.status("Running at https://\(kPanelHost):\(kPanelPort)/")
                self.openButton.isEnabled = true
                NSWorkspace.shared.open(self.panelURL!)
            }
        }
    }

    // MARK: *.dev.pw certificate trust

    /// Ask the guest to renew its leaf if near expiry, pull the CA, trust it
    /// in the System keychain if it isn't already (one admin prompt, only the
    /// first time), and tell Firefox to use the macOS enterprise roots.
    func ensureLocalTrust(_ ip: String) {
        _ = sshCapture(ip, "sudo -n devpw-cert renew >/dev/null 2>&1 || true")
        let ca = sshCapture(ip, "sudo -n cat /etc/hcpp-devpw/ca.crt")
        guard ca.0 == 0, ca.1.contains("BEGIN CERTIFICATE") else { return }
        let caURL = supportDir().appendingPathComponent("devpw-ca.crt")
        try? ca.1.write(to: caURL, atomically: true, encoding: .utf8)
        if !caIsTrusted(caURL) {
            installTrust(caURL)
        }
        installFirefoxEnterpriseRoots()
    }

    /// Compare the CA's SHA-1 fingerprint with the Devstia certs already in the
    /// System keychain. An admin-installed root there carries our trust setting,
    /// so a matching fingerprint means no prompt is needed.
    func caIsTrusted(_ caURL: URL) -> Bool {
        guard let fp = caFingerprint(caURL) else { return false }
        let r = runCapture("/usr/bin/security", [
            "find-certificate", "-a", "-Z", "-c", "Devstia Local CA",
            "/Library/Keychains/System.keychain"])
        return r.0 == 0 && r.1.uppercased().replacingOccurrences(of: ":", with: "").contains(fp)
    }

    func caFingerprint(_ caURL: URL) -> String? {
        let r = runCapture("/usr/bin/openssl", [
            "x509", "-in", caURL.path, "-noout", "-fingerprint", "-sha1"])
        guard r.0 == 0, let eq = r.1.firstIndex(of: "=") else { return nil }
        return String(r.1[r.1.index(after: eq)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased().replacingOccurrences(of: ":", with: "")
    }

    /// One-time admin prompt via osascript; adds the CA as a trusted root.
    func installTrust(_ caURL: URL) {
        let shell = "/usr/bin/security add-trusted-cert -d -r trustRoot " +
            "-k /Library/Keychains/System.keychain '\(caURL.path)'"
        let escaped = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        _ = runCapture("/usr/bin/osascript", [
            "-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }

    /// Firefox ignores the macOS keychain unless enterprise roots are enabled;
    /// write the pref into every existing profile's user.js.
    func installFirefoxEnterpriseRoots() {
        let base = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Firefox/Profiles")
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return }
        for d in dirs {
            let hasProfile = fm.fileExists(atPath: d.appendingPathComponent("prefs.js").path)
                || fm.fileExists(atPath: d.appendingPathComponent("times.json").path)
            guard hasProfile else { continue }
            let userjs = d.appendingPathComponent("user.js")
            let existing = (try? String(contentsOf: userjs, encoding: .utf8)) ?? ""
            if existing.contains("security.enterprise_roots.enabled") { continue }
            let sep = (existing.isEmpty || existing.hasSuffix("\n")) ? "" : "\n"
            let line = "user_pref(\"security.enterprise_roots.enabled\", true);\n"
            try? (existing + sep + line).write(to: userjs, atomically: true, encoding: .utf8)
        }
    }

    func sshCapture(_ ip: String, _ command: String) -> (Int32, String) {
        return runCapture("/usr/bin/ssh", [
            "-i", keyURL().path,
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=5",
            "-o", "LogLevel=ERROR",
            "debian@\(ip)", command
        ])
    }

    func runCapture(_ path: String, _ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// VZ NAT leases; prefer blocks whose hw_address carries our MAC, then any
    /// other leased address (the live entry can record a client-id instead).
    func candidateIPs() -> [String] {
        guard let text = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)
        else { return [] }
        var leased: [(ip: String, hw: String)] = []
        var ip = "", hw = ""
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("{") { ip = ""; hw = "" }
            else if t.hasPrefix("ip_address=") { ip = String(t.dropFirst("ip_address=".count)) }
            else if t.hasPrefix("hw_address=") { hw = String(t.dropFirst("hw_address=".count)).lowercased() }
            else if t.hasPrefix("}") { if !ip.isEmpty { leased.append((ip, hw)) } }
        }
        var out: [String] = []
        for e in leased where e.hw.contains("52:54:0:12:34:56") {
            if !out.contains(e.ip) { out.append(e.ip) }
        }
        for e in leased where !out.contains(e.ip) { out.append(e.ip) }
        return out
    }

    func tcpUp(_ host: String, _ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        if errno != EINPROGRESS { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if poll(&pfd, 1, 1000) <= 0 { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0
    }

    // MARK: stop (graceful)

    /// Final safety net: by the time this runs, shutdownSequence has normally
    /// already stopped the VM, so this is a no-op.
    func stopVM() {
        forwarder?.stop()
        forwarder = nil
        guard let p = vm, p.isRunning else { return }

        if let ip = guestIP, fm.fileExists(atPath: keyURL().path) {
            status("Shutting down the VM…")
            runSSH(ip, "sudo -n systemctl poweroff")
            let deadline = Date().addingTimeInterval(30)
            while p.isRunning && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
        }
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(8)
        while p.isRunning && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        vm = nil
    }

    /// Run a command in the guest as debian, key auth, no prompts.
    func runSSH(_ ip: String, _ command: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = [
            "-i", keyURL().path,
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=3",
            "-o", "LogLevel=ERROR",
            "debian@\(ip)", command
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    func status(_ s: String) {
        statusLabel.stringValue = s
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
