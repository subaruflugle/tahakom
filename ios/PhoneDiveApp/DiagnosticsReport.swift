import Darwin
import Foundation

/// Structured, user-actionable diagnostic codes (`PD-10`…`PD-52`) and redacted support reports.
/// Reports include only fixed labels, device model, iOS version, route mode, discovered port,
/// and timing milestones — never credentials, pairing secrets, screen contents, or user text.
struct DiagnosticFault: Equatable, Sendable {
    enum Fix: Equatable, Sendable {
        case retry, pair, prepareDDI, openSettings, openAppSettings, switchAssistant, typeOnly, checkControls, none
    }

    let code: Int
    let titleKey: String
    let messageKey: String
    let stepsKey: String
    let fix: Fix
    var trace: String?

    var label: String { "PD-\(code)" }

    func traced(_ detail: String) -> DiagnosticFault {
        var copy = self
        copy.trace = detail
        return copy
    }

    // MARK: 10–19 Pairing
    static let localNetwork = DiagnosticFault(
        code: 10,
        titleKey: "fault.pd10.title",
        messageKey: "fault.pd10.msg",
        stepsKey: "fault.pd10.steps",
        fix: .openAppSettings
    )
    static let pairWiFi = DiagnosticFault(
        code: 11,
        titleKey: "fault.pd11.title",
        messageKey: "fault.pd11.msg",
        stepsKey: "fault.pd11.steps",
        fix: .pair
    )
    static let pairTimeout = DiagnosticFault(
        code: 12,
        titleKey: "fault.pd12.title",
        messageKey: "fault.pd12.msg",
        stepsKey: "fault.pd12.steps",
        fix: .pair
    )
    static let pairRejected = DiagnosticFault(
        code: 13,
        titleKey: "fault.pd13.title",
        messageKey: "fault.pd13.msg",
        stepsKey: "fault.pd13.steps",
        fix: .pair
    )

    static let pairLocked = DiagnosticFault(
        code: 14,
        titleKey: "fault.pd14.title",
        messageKey: "fault.pd14.msg",
        stepsKey: "fault.pd14.steps",
        fix: .pair
    )

    /// PD-12 or PD-13 with the text for one cause. `reason` is `<cause>.<stage>` from pair-setup.rs, or
    /// `stopped.<error>.<phase>` when the attempt ended outside it.
    static func pairFailed(reason: String) -> DiagnosticFault {
        let parts = reason.split(separator: ".")
        if parts.first == "timeout" || reason.hasPrefix("stopped.pairingTimedOut") || reason.hasPrefix("pairing_listener_accept") {
            return pairTimeout.traced(reason)
        }
        let key: String
        if parts.last == "known" { key = "known" }
        else if parts.first == "auth" { key = "code" }
        else if parts.first == "closed" || parts.first == "peer" { return pairRejected.traced(reason) }
        else { key = "other" }
        return DiagnosticFault(
            code: pairRejected.code,
            titleKey: pairRejected.titleKey,
            messageKey: "fault.pd13.\(key).msg",
            stepsKey: "fault.pd13.\(key).steps",
            fix: pairRejected.fix,
            trace: reason
        )
    }

    // MARK: 20–29 Local Tunnel / VPN
    static let vpnDenied = DiagnosticFault(
        code: 20,
        titleKey: "fault.pd20.title",
        messageKey: "fault.pd20.msg",
        stepsKey: "fault.pd20.steps",
        fix: .retry
    )

    /// PD-20 when the owner refused the VPN question, and PD-21 for any other failure.
    /// The trace keeps Apple's error domain and number, never its text.
    static func tunnelFailed(domain: String, code: Int, denied: Bool) -> DiagnosticFault {
        (denied ? vpnDenied : vpnStart).traced("vpn.\(domain)-\(code)")
    }

    var isTunnel: Bool { code == Self.vpnDenied.code || code == Self.vpnStart.code }

    /// The setup is finished, and only this step is missing or lost. Any other fault of a paired iPhone,
    /// such as mobile data without Wi-Fi, passes and must not send the owner back to the setup.
    var undoesSetup: Bool { [33, 40, 41, 42].contains(code) }

    static let vpnStart = DiagnosticFault(
        code: 21,
        titleKey: "fault.pd21.title",
        messageKey: "fault.pd21.msg",
        stepsKey: "fault.pd21.steps",
        fix: .retry
    )

    // MARK: 30–39 Loopback Controls
    static let cellularOnly = DiagnosticFault(
        code: 30,
        titleKey: "fault.pd30.title",
        messageKey: "fault.pd30.msg",
        stepsKey: "fault.pd30.steps",
        fix: .retry
    )
    static let controlsNotRunning = DiagnosticFault(
        code: 31,
        titleKey: "fault.pd31.title",
        messageKey: "fault.pd31.msg",
        stepsKey: "fault.pd31.steps",
        fix: .retry
    )
    static let proxyIntercept = DiagnosticFault(
        code: 32,
        titleKey: "fault.pd32.title",
        messageKey: "fault.pd32.msg",
        stepsKey: "fault.pd32.steps",
        fix: .retry
    )
    static let pairingStale = DiagnosticFault(
        code: 33,
        titleKey: "fault.pd33.title",
        messageKey: "fault.pd33.msg",
        stepsKey: "fault.pd33.steps",
        fix: .pair
    )
    static let checkStalled = DiagnosticFault(
        code: 35,
        titleKey: "fault.pd35.title",
        messageKey: "fault.pd35.msg",
        stepsKey: "fault.pd35.steps",
        fix: .retry
    )
    static let deviceLocked = DiagnosticFault(
        code: 38,
        titleKey: "fault.pd38.title",
        messageKey: "fault.pd38.msg",
        stepsKey: "fault.pd38.steps",
        fix: .retry
    )

    // MARK: 40–49 Developer Mode & DDI
    static let devModeOff = DiagnosticFault(
        code: 40,
        titleKey: "fault.pd40.title",
        messageKey: "fault.pd40.msg",
        stepsKey: "fault.pd40.steps",
        fix: .openSettings
    )
    static let ddiMissing = DiagnosticFault(
        code: 41,
        titleKey: "fault.pd41.title",
        messageKey: "fault.pd41.msg",
        stepsKey: "fault.pd41.steps",
        fix: .prepareDDI
    )
    static let ddiFailed = DiagnosticFault(
        code: 42,
        titleKey: "fault.pd42.title",
        messageKey: "fault.pd42.msg",
        stepsKey: "fault.pd42.steps",
        fix: .prepareDDI
    )

    /// PD-42 with the text for one cause. `reason` is `<cause>.<detail>` from phone-ddi.rs, or empty when the
    /// preparation stopped without one. Then the last stage decides.
    static func ddiFailed(reason: String, stage: String) -> DiagnosticFault {
        let cause = reason.prefix { $0 != "." }
        let key: String? = switch cause {
        case "download": "download"
        case "apple-offline": "apple"
        case "apple-refused": "refused"
        case "unsupported": "unsupported"
        case "restart": "restart"
        case "no-identifiers", "install-refused", "not-installed": "install"
        case "no-space": "space"
        case "link-lost": "retry"
        default:
            switch stage {
            case "download", "verify": "download"
            case "signing": "apple"
            case "controls": "restart"
            default: nil
            }
        }
        let detail = reason.isEmpty ? "stopped.\(stage)" : reason
        guard let key else { return ddiFailed.traced(detail) }
        return DiagnosticFault(
            code: ddiFailed.code,
            titleKey: ddiFailed.titleKey,
            messageKey: "fault.pd42.\(key).msg",
            stepsKey: "fault.pd42.\(key).steps",
            fix: ddiFailed.fix,
            trace: detail
        )
    }

    /// A new full try can help only when the connection to this iPhone dropped.
    static func ddiRetryHelps(reason: String, stage: String) -> Bool {
        reason.hasPrefix("link-lost") || (reason.isEmpty && ["checking", "identifiers", "transfer"].contains(stage))
    }

    // MARK: 50–59 Session setup
    static let busyController = DiagnosticFault(
        code: 50,
        titleKey: "fault.pd50.title",
        messageKey: "fault.pd50.msg",
        stepsKey: "fault.pd50.steps",
        fix: .retry
    )

    // MARK: 60–65 Live & Planner Session Faults
    static let sessionAccount = DiagnosticFault(
        code: 60,
        titleKey: "fault.pd60.title",
        messageKey: "fault.pd60.msg",
        stepsKey: "fault.pd60.steps",
        fix: .switchAssistant
    )
    static let sessionSharing = DiagnosticFault(
        code: 61,
        titleKey: "fault.pd61.title",
        messageKey: "fault.pd61.msg",
        stepsKey: "fault.pd61.steps",
        fix: .retry
    )
    static let sessionMicrophone = DiagnosticFault(
        code: 62,
        titleKey: "fault.pd62.title",
        messageKey: "fault.pd62.msg",
        stepsKey: "fault.pd62.steps",
        fix: .typeOnly
    )
    static let sessionControls = DiagnosticFault(
        code: 63,
        titleKey: "fault.pd63.title",
        messageKey: "fault.pd63.msg",
        stepsKey: "fault.pd63.steps",
        fix: .checkControls
    )
    static let sessionService = DiagnosticFault(
        code: 64,
        titleKey: "fault.pd64.title",
        messageKey: "fault.pd64.msg",
        stepsKey: "fault.pd64.steps",
        fix: .retry
    )
    static let sessionUsageLimit = DiagnosticFault(
        code: 65,
        titleKey: "fault.pd65.title",
        messageKey: "fault.pd65.msg",
        stepsKey: "fault.pd65.steps",
        fix: .switchAssistant
    )

    /// Only transient connection faults may auto-retry; denied permissions, unconfirmed taps, and account refusals never auto-retry.
    var isTransient: Bool {
        code == 21 || code == 31 || code == 50 || code == 64
    }

    static func classifySession(provider: String, message: String) -> DiagnosticFault {
        let lower = message.lowercased()
        if lower.contains("usage limit") || lower.contains("rate limit") || lower.contains("429") ||
            lower.contains("quota") || lower.contains("credit") || lower.contains("402") {
            return sessionUsageLimit.traced(provider)
        }
        if lower.contains("microphone") || lower.contains("record permission") || lower.contains("no microphone") || lower.contains("الميكروفون") {
            return sessionMicrophone.traced(provider)
        }
        if lower.contains("screen sharing") || lower.contains("share entire screen") || lower.contains("locked") ||
            lower.contains("مشاركة الشاشة") {
            return sessionSharing.traced(provider)
        }
        if lower.contains("control") || lower.contains("pair") || lower.contains("tunnel") || lower.contains("home") ||
            lower.contains("التحكم") {
            return sessionControls.traced(provider)
        }
        if lower.contains("401") || lower.contains("403") || lower.contains("api key") ||
            lower.contains("sign in") || lower.contains("account") || lower.contains("declined") ||
            lower.contains("skydive access") || lower.contains("unauthorized") {
            return sessionAccount.traced(provider)
        }
        return sessionService.traced(provider)
    }
}

enum DiagnosticsReport {
    private static let ddiCauses: Set<String> = [
        "download", "apple-offline", "apple-refused", "no-identifiers", "unsupported", "restart",
        "install-refused", "not-installed", "no-space", "link-lost", "not-started", "stopped"
    ]
    private static let pairCauses: Set<String> = [
        "timeout", "closed", "socket", "auth", "peer", "storage", "response", "record", "saveDeadline",
        "provisionalBridge", "commitBridge", "failed", "stopped"
    ]

    /// The trace of `fault` when it has only our own fixed words. Any other trace stays out of the report.
    private static func safeTrace(_ fault: DiagnosticFault?, codes: [Int], isKnown: (String) -> Bool) -> String? {
        guard let fault, codes.contains(fault.code), let trace = fault.trace, trace.count <= 80,
              isKnown(String(trace.prefix { $0 != "." })),
              trace.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) })
        else { return nil }
        return trace
    }

    /// `connected-loopback:49152`, `connected-loopback-sweep:50000` or `connected-retry-49152`.
    private static func isConnected(_ event: Substring) -> Bool {
        ["connected-loopback:", "connected-loopback-sweep:", "connected-retry-"].contains { prefix in
            event.hasPrefix(prefix) && UInt16(event.dropFirst(prefix.count)) != nil
        }
    }

    static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, (1..<256).contains(size) else {
            return "unknown"
        }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "unknown" }
        let trimmed = bytes.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    static var deviceLine: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(sysctlString("hw.machine")) · iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion) (\(sysctlString("kern.osversion")))"
    }

    static func build(
        fault: DiagnosticFault?,
        routeMode: String,
        network: NetworkKind,
        port: UInt16?,
        devMode: Bool?,
        transport: String,
        steps: [String],
        probes: String = ""
    ) -> String {
        var lines: [String] = []
        let head = "PhoneDive \(appVersion)" + (fault.map { " · \($0.label)" } ?? "")
        lines.append(head)
        lines.append("Device: \(deviceLine)")
        lines.append("Network: \(network.rawValue)")
        lines.append(routeMode.hasPrefix("PhoneDive Tunnel") ? "Route: PhoneDive Tunnel" : "Route: Shared VPN")
        lines.append("Developer Mode: \(devMode.map { $0 ? "on" : "off" } ?? "unknown")")
        if let port {
            lines.append("Port: \(port == LoopbackPortFinder.usual ? "49152 (default)" : "\(port) (moved)")")
        }
        if let trace = safeTrace(fault, codes: [DiagnosticFault.ddiFailed.code], isKnown: ddiCauses.contains) {
            lines.append("Preparation: \(trace)")
        }
        if let trace = safeTrace(fault, codes: [DiagnosticFault.vpnDenied.code, DiagnosticFault.vpnStart.code], isKnown: { $0 == "vpn" }) {
            lines.append("VPN: \(trace)")
        }
        // Only `<name>=<milliseconds>` pairs.
        let timings = probes.split(separator: " ").filter { item in
            let pair = item.split(separator: "=", omittingEmptySubsequences: false)
            return pair.count == 2 && pair[0].allSatisfy { $0.isASCII && $0.isLowercase } && Int(pair[1]) != nil
        }
        if !timings.isEmpty { lines.append("iOS checks (ms): \(timings.joined(separator: " "))") }
        let pairCodes = [DiagnosticFault.pairTimeout.code, DiagnosticFault.pairRejected.code]
        if let trace = safeTrace(fault, codes: pairCodes, isKnown: { pairCauses.contains($0) || $0.hasPrefix("pairing_listener_") }) {
            lines.append("Pairing: \(trace)")
        }
        let known = Set(["pair-start", "pair-listed", "pair-saved", "pair-err", "connect-start", "tunnel-start",
                         "tunnel-up", "tunnel-err", "tunnel-denied", "route=shared-vpn", "loopback-refused", "connect-renew",
                         "cellular-guide-start", "cellular-joined-wifi", "cellular-live-ok", "devmode-off", "ddi-missing", "proxy-intercept",
                         "loopback-fallback", "connected-bonjour", "bonjour-err", "retry-err", "session-start-err",
                         "ddi-prepare-start", "ddi-staged-pre-vpn", "ddi-pre-vpn-fallback", "ddi-checking",
                         "ddi-download", "ddi-verify", "ddi-identifiers", "ddi-signing", "ddi-transfer",
                         "ddi-confirm", "ddi-controls", "ddi-recheck", "ddi-retry", "ddi-ready", "ddi-failed"])
        let events = steps.suffix(24).filter { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 2, known.contains(String(fields[1])) || isConnected(fields[1]), fields[0].last == "s",
                  let time = Double(fields[0].dropLast()), (0...10000).contains(time) else { return false }
            return fields[0].count <= 9
        }
        if !events.isEmpty {
            lines.append("Timeline:")
            lines.append(contentsOf: events)
        }
        return lines.joined(separator: "\n")
    }
}
