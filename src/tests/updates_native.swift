import AppKit

final class UpdateFixtureProtocol: URLProtocol {
    static var envelope = Data(), package = Data(), offline = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if Self.offline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
        }
        let data = request.url!.lastPathComponent == "latest.json" ? Self.envelope : Self.package
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct UpdateChecks {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        let cert = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let release = try UpdateVerification.release(data, certificate: cert)
        try UpdateVerification.package(URL(fileURLWithPath: args[3]), release: release)
        var forged = try JSONSerialization.jsonObject(with: data) as! [String: String]
        forged["payload"] = Data("{}".utf8).base64EncodedString()
        do {
            _ = try UpdateVerification.release(JSONSerialization.data(withJSONObject: forged), certificate: cert)
            fatalError("Bad signature accepted")
        } catch {}
        do {
            _ = try UpdateVerification.release(Data(repeating: 32, count: 16385), certificate: cert)
            fatalError("Oversized feed accepted")
        } catch {}
        let invalid = AgentRelease(version: "0.8.19", build: 32, url: "https://foreign.invalid/update.pkg", size: 1,
                                   sha256: String(repeating: "a", count: 64), minimum_macos: 13)
        do { try invalid.validate(); fatalError("Foreign URL accepted") } catch {}
        let now = Date()
        precondition(UpdateVerification.due(last: nil, now: now))
        precondition(!UpdateVerification.due(last: now.addingTimeInterval(-21599), now: now))
        precondition(UpdateVerification.due(last: now.addingTimeInterval(-21600), now: now))
        precondition(UpdateVerification.due(last: now.addingTimeInterval(1), now: now))
        let defaults = UserDefaults(suiteName: "@@namespace@@.@@lower@@-update-fixture")!
        defaults.removePersistentDomain(forName: "@@namespace@@.@@lower@@-update-fixture")
        defer { defaults.removePersistentDomain(forName: "@@namespace@@.@@lower@@-update-fixture") }
        let updater = AgentUpdater(certificate: cert, currentBuild: release.build, defaults: defaults)
        precondition(updater.installItem.isHidden && updater.noteItem.isHidden)
        precondition(updater.checkItem.title == "Проверить обновления…")
        updater.checking = true
        updater.check(manual: true)
        precondition(defaults.object(forKey: "updateLastAttempt") == nil, "Single flight must not start another check")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFixtureProtocol.self]
        UpdateFixtureProtocol.envelope = data
        UpdateFixtureProtocol.package = try Data(contentsOf: URL(fileURLWithPath: args[3]))
        let active = AgentUpdater(certificate: cert, currentBuild: release.build - 1, defaults: defaults)
        active.network.session = URLSession(configuration: config)
        var badge = false
        active.changed = { badge = $0 }
        active.check(manual: false)
        await active.operation?.value
        precondition(active.release == release && badge && !active.installItem.isHidden)
        precondition(active.noteItem.isHidden, "Background check must not show a message")
        UpdateFixtureProtocol.offline = true
        active.check(manual: false)
        await active.operation?.value
        precondition(active.noteItem.isHidden && active.release == release && badge)
        active.check(manual: true)
        await active.operation?.value
        precondition(active.noteItem.title == "Сейчас не удалось проверить обновления")
        UpdateFixtureProtocol.offline = false
        var reserved = 0
        active.reserveInstallation = { reserved += 1; return false }
        active.install()
        await active.operation?.value
        precondition(reserved == 1 && !active.installerOpen, "Busy must not open Installer")
        precondition(active.noteItem.title.hasPrefix("Завершите текущие команды"))
        if let package = active.cachedPackage { try? FileManager.default.removeItem(at: package.deletingLastPathComponent()) }
        active.stop()
        print("PASS: native signature/hash/size, tamper refusal, feed/URL bounds, six-hour scheduling, clock correction, menu/single-flight, update badge state, quiet offline, manual offline, busy install refusal; no Installer or production client launched")
        if args.contains("--live") {
            let network = UpdateNetwork()
            let live = try UpdateVerification.release(try await network.manifest(), certificate: cert)
            let file = try await network.download(live)
            try UpdateVerification.package(file, release: live)
            try FileManager.default.removeItem(at: file.deletingLastPathComponent())
            network.session.invalidateAndCancel()
            print("PASS: public VDSina HTTPS manifest + package downloaded and signature/hash verified by production updater; version \(live.version) build \(live.build)")
        }
    }
}
