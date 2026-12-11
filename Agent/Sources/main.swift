import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
import os
import UndoIPC
import UndoKit

// AgentUndoAgent: launched by launchd (registered by the app with SMAppService.agent). Runs the engine
// and serves the XPC Mach service. Only code matching the client requirement may connect.

// First, before any other thread exists: never download iCloud placeholders, in any thread.
let policyProblem: String?
do {
    try ProcessPolicy.disableDatalessMaterialization()
    policyProblem = nil
} catch {
    policyProblem = "the iCloud placeholder policy could not be set (\(error))"
}

let logger = Logger(subsystem: RuntimeInfo.string("CFBundleIdentifier") ?? "agentundo.agent", category: "main")

/// Used when the configuration is unusable: accepts nothing, so a broken build fails closed.
final class RejectAllDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        false
    }
}

guard let machServiceName = RuntimeInfo.string(AgentInfoKey.machServiceName) else {
    logger.fault("No Mach service name in Info.plist; exiting")
    exit(EXIT_FAILURE)
}
guard let locations = EngineLocations.production() else {
    logger.fault("No Application Support folder; exiting")
    exit(EXIT_FAILURE)
}

let engine = AgentEngine(configuration: AgentEngine.Configuration(locations: locations, refusal: policyProblem))

let listener = NSXPCListener(machServiceName: machServiceName)
let delegate: NSXPCListenerDelegate
switch ClientRequirement.validate(RuntimeInfo.string(AgentInfoKey.clientRequirement)) {
case .success(let requirement):
    listener.setConnectionCodeSigningRequirement(requirement)
    delegate = AgentListenerDelegate(service: AgentService(engine: engine))
    logger.info("Agent \(UndoKitInfo.version, privacy: .public) listening")
case .failure(let problem):
    delegate = RejectAllDelegate()
    logger.fault("Client code-signing requirement unusable (\(String(describing: problem), privacy: .public)); rejecting all connections")
}
listener.delegate = delegate
listener.resume()

// SIGTERM (logout, shutdown, launchctl bootout): record pending changes and a clean stop. launchd
// sends SIGKILL after ExitTimeOut (20 s); the watchdog exits first if the stop hangs. The source uses
// the main queue: closures in top-level code are main-actor isolated, and Swift checks it at run time.
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler {
    logger.notice("SIGTERM: stopping")
    DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
        logger.fault("stop did not finish within 15 s; exiting")
        exit(EXIT_FAILURE)
    }
    Task {
        await engine.stop()
        exit(EXIT_SUCCESS)
    }
}
termination.resume()

// Sleep and wake. Sleep is never a gap: the process stays alive and FSEvents catches up after wake.
// Before sleep, pending changes are recorded (capped at 5 s by the engine), then sleep is allowed.
// IOMessage.h macros, which Swift does not import: iokit_common_msg(n) = sys_iokit (0x38 << 26) | n.
let messageCanSystemSleep: UInt32 = 0xE000_0270
let messageSystemWillSleep: UInt32 = 0xE000_0280
let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

@MainActor final class PowerWatch {
    static var rootPort: io_connect_t = 0
    static var asleepSince: Date?
}
var notifier: io_object_t = 0
let powerCallback: IOServiceInterestCallback = { _, _, messageType, argument in
    MainActor.assumeIsolated {  // delivered on the main queue (IONotificationPortSetDispatchQueue below)
        let notificationID = Int(bitPattern: argument)
        switch messageType {
        case messageCanSystemSleep:
            IOAllowPowerChange(PowerWatch.rootPort, notificationID)
        case messageSystemWillSleep:
            PowerWatch.asleepSince = Date()
            Task { @MainActor in
                await engine.willSleep()
                IOAllowPowerChange(PowerWatch.rootPort, notificationID)
            }
        case messageSystemHasPoweredOn:
            let asleep = PowerWatch.asleepSince.map { Date().timeIntervalSince($0) } ?? 0
            PowerWatch.asleepSince = nil
            Task { await engine.didWake(asleepFor: asleep) }
        default:
            break
        }
    }
}
var powerPort: IONotificationPortRef?
PowerWatch.rootPort = IORegisterForSystemPower(nil, &powerPort, powerCallback, &notifier)
if PowerWatch.rootPort != 0, let powerPort {
    IONotificationPortSetDispatchQueue(powerPort, .main)
} else {
    logger.error("sleep notifications unavailable; pending changes are not recorded before sleep")
}

Task { await engine.start() }
dispatchMain()
