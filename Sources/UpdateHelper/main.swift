import AppKit
import CryptoKit
import Darwin

enum UpdateFailure: Error { case invalidInput, commandFailed, hostDidNotExit, launchFailed }

func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.standardError
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw UpdateFailure.commandFailed }
}

@MainActor
func launch(_ url: URL) async throws -> NSRunningApplication {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    return try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
}

@MainActor
func install() async throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 4, let pid = pid_t(arguments[1]), pid == getppid(),
          let parent = NSRunningApplication(processIdentifier: pid) else { throw UpdateFailure.invalidInput }

    let live = URL(fileURLWithPath: arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard live.pathExtension == "app",
          parent.bundleURL?.resolvingSymlinksInPath() == live,
          let bundle = Bundle(url: live),
          let identifier = bundle.bundleIdentifier,
          let current = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
          let encoded = bundle.object(forInfoDictionaryKey: "UpdatePublicKey") as? String,
          let key = Data(base64Encoded: encoded) else { throw UpdateFailure.invalidInput }

    let fm = FileManager.default
    let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                          appropriateFor: live, create: true)
    var keepBackup = false
    defer { if !keepBackup { try? fm.removeItem(at: work) } }
    let envelope = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
    guard let manifest = try UpdateManifest.verify(envelope, publicKey: key, bundleIdentifier: identifier,
                                                   currentVersion: current,
                                                   operatingSystem: ProcessInfo.processInfo.operatingSystemVersion)
    else { throw UpdateFailure.invalidInput }

    // Copy into our private workspace so the bytes verified are the bytes mounted.
    let dmg = work.appendingPathComponent("update.dmg")
    try fm.copyItem(at: URL(fileURLWithPath: arguments[3]), to: dmg)
    let file = try FileHandle(forReadingFrom: dmg)
    defer { try? file.close() }
    var hash = SHA256()
    var length: Int64 = 0
    while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
        length += Int64(bytes.count)
        guard length <= manifest.size else { throw UpdateFailure.invalidInput }
        hash.update(data: bytes)
    }
    guard length == manifest.size,
          hash.finalize().map({ String(format: "%02x", $0) }).joined() == manifest.sha256
    else { throw UpdateFailure.invalidInput }

    let mount = work.appendingPathComponent("mount")
    try fm.createDirectory(at: mount, withIntermediateDirectories: false)
    let staged = work.appendingPathComponent("HoldToDictate.app")
    try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, dmg.path])
    do {
        defer { try? run("/usr/bin/hdiutil", ["detach", mount.path]) }
        let source = mount.appendingPathComponent("HoldToDictate.app")
        guard try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw UpdateFailure.invalidInput }
        try run("/usr/bin/ditto", [source.path, staged.path])
    }

    guard let next = Bundle(url: staged), next.bundleIdentifier == identifier,
          next.object(forInfoDictionaryKey: "CFBundleVersion") as? String == manifest.version,
          next.object(forInfoDictionaryKey: "UpdatePublicKey") as? String == encoded,
          fm.isWritableFile(atPath: live.deletingLastPathComponent().path)
    else { throw UpdateFailure.invalidInput }
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])

    FileHandle.standardOutput.write(Data("ready\n".utf8))
    for _ in 0..<100 where getppid() == pid {
        try await Task.sleep(for: .milliseconds(100))
    }
    guard getppid() != pid else { throw UpdateFailure.hostDidNotExit }

    func exchange() -> Bool {
        renameatx_np(AT_FDCWD, live.path, AT_FDCWD, staged.path, UInt32(RENAME_SWAP)) == 0
    }
    guard exchange() else {
        _ = try? await launch(live)
        throw UpdateFailure.commandFailed
    }
    keepBackup = true
    do {
        let launched = try await launch(live)
        try await Task.sleep(for: .seconds(2))
        guard kill(launched.processIdentifier, 0) == 0 || errno != ESRCH else {
            throw UpdateFailure.launchFailed
        }
        keepBackup = false
    } catch {
        // LaunchServices rejected the launch or the process exited early.
        if exchange() {
            keepBackup = false
            _ = try? await launch(live)
        }
        throw error
    }
}

do {
    try await install()
} catch {
    FileHandle.standardError.write(Data("Update failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
