// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation
import ServiceManagement

final class FanControlService: ObservableObject {
    enum AccessState: Equatable {
        case notRegistered
        case requiresApproval
        case enabled
        case unavailable
    }

    static let shared = FanControlService()

    @Published private(set) var accessState: AccessState = .notRegistered
    @Published private(set) var snapshot: FanControlSnapshot = .empty
    @Published private(set) var error: FanControlErrorCode?
    @Published private(set) var isWorking = false

    private let probeQueue = DispatchQueue(label: "com.vorssaint.fan-control.probe",
                                           qos: .utility)
    private var probeHardware: FanControlHardware?
    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var panelIsVisible = false
    private var requestInFlight = false
    private var requestGeneration = 0
    private var tickCount = 0
    private var registrationAttemptedVersion: String?
    private var observingWorkspace = false
    private var activeRequestTimeout: DispatchWorkItem?
    private var coolingActivity: NSObjectProtocol?
    private var pendingWakeResume = false
    private var resumeRetryWorkItem: DispatchWorkItem?
    private var lastResumeInitiatedUptime: TimeInterval = 0

    private static let resumeRetryDelays: [TimeInterval] = [3, 6, 12]
    private static let wakeSettlingWindow: TimeInterval = 25
    private static let wakeSettleDelay: TimeInterval = 1.5

    private static var appService: SMAppService {
        SMAppService.daemon(plistName: FanControlIdentifiers.plistName)
    }

    private static var helperVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "VorssaintFanControlHelperVersion") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? AppInfo.version
    }

    private init() {
        refreshAccessState()
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        activeRequestTimeout?.cancel()
        resumeRetryWorkItem?.cancel()
        releaseCoolingActivity()
        connection?.invalidate()
        timer?.invalidate()
    }

    static func recoverIfNeeded() {
        // Re-applying supersedes the recovery: a start that fails restores too.
        if let configuration = resumableConfiguration, shared.resume(configuration) { return }
        guard UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else { return }
        shared.restoreAutomatic()
    }

    func syncWithPreferences() {
        if AppFeature.fanControl.isAvailable {
            if UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) {
                restoreAutomatic()
            }
        } else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlResumeConfiguration)
            UserDefaults.standard.set(false, forKey: DefaultsKey.batteryChargeLimitEnabled)
            restoreThenUnregister()
        }
    }

    func panelDidAppear() {
        panelIsVisible = true
        pendingWakeResume = false
        startObservingSystemState()
        refresh()
        startTimerIfNeeded()
    }

    func panelDidDisappear() {
        panelIsVisible = false
        stopIdleWorkIfPossible()
    }

    func refresh() {
        refreshAccessState()
        if accessState == .enabled {
            guard !replaceRegistrationIfNeeded() else { return }
            requestStatus()
        } else {
            refreshLocalProbe()
        }
    }

    func authorize() {
        refreshAccessState()
        switch accessState {
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
        case .enabled:
            if error == .helperUnavailable {
                _ = performHelperReRegistration(version: Self.helperVersion)
            } else {
                requestStatus()
            }
        case .unavailable:
            error = .helperUnavailable
        case .notRegistered:
            isWorking = true
            do {
                try Self.appService.register()
                UserDefaults.standard.set(Self.helperVersion,
                                          forKey: DefaultsKey.fanControlHelperVersion)
                refreshAccessState()
                isWorking = false
                if accessState == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                } else if accessState == .enabled {
                    requestStatus()
                }
            } catch {
                isWorking = false
                refreshAccessState()
                if accessState == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                } else {
                    self.error = .helperUnavailable
                }
            }
        }
        startTimerIfNeeded()
    }

    func applyConfiguration(_ configuration: FanControlConfiguration) {
        if pendingWakeResume {
            pendingWakeResume = false
            // Tear down any pre-sleep XPC connection so the helper completes
            // clean recovery and give the SMC a brief moment to settle after wake.
            connection?.invalidate()
            connection = nil
            lastResumeInitiatedUptime = ProcessInfo.processInfo.systemUptime
            performApplyConfiguration(configuration,
                                      settleDelay: Self.wakeSettleDelay,
                                      allowRetry: true,
                                      retryAttempt: 0)
            return
        }
        let isLaunchResume = snapshot.fans.isEmpty
            && !panelIsVisible
            && Self.resumableConfiguration == configuration
        if isLaunchResume {
            lastResumeInitiatedUptime = ProcessInfo.processInfo.systemUptime
        }
        performApplyConfiguration(configuration,
                                  settleDelay: 0,
                                  allowRetry: isLaunchResume,
                                  retryAttempt: 0)
    }

    private func performApplyConfiguration(_ configuration: FanControlConfiguration,
                                           settleDelay: TimeInterval,
                                           allowRetry: Bool,
                                           retryAttempt: Int) {
        cancelResumeRetry()
        guard FanControlPolicy.validConfiguration(configuration) else {
            error = .controlFailed
            return
        }
        if configuration.mode == .system {
            returnToSystem()
            return
        }
        guard accessState == .enabled else { authorize(); return }
        guard let encodedConfiguration = FanControlIPC.encode(configuration) else {
            error = .controlFailed
            return
        }
        error = nil
        let retrySnapshot = snapshot
        startObservingSystemState()
        let generation = beginRequest()
        UserDefaults.standard.set(true, forKey: DefaultsKey.fanControlRecoveryNeeded)
        isWorking = true

        let dispatchApply = { [weak self] in
            guard let self, self.requestGeneration == generation else { return }
            if allowRetry, Self.resumableConfiguration != configuration {
                _ = self.finishRequest(generation)
                self.isWorking = false
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlRecoveryNeeded)
                self.stopIdleWorkIfPossible()
                return
            }
            self.send(timeout: 20, { proxy, reply in
                proxy.applyConfiguration(encodedConfiguration, withReply: reply)
            }) { response in
                guard self.finishRequest(generation) else { return }
                self.isWorking = false
                guard let response else {
                    self.error = .helperUnavailable
                    self.restoreAutomatic()
                    if allowRetry {
                        self.scheduleResumeRetry(configuration, attempt: retryAttempt)
                    }
                    return
                }
                self.apply(response)
                if response.succeeded, response.snapshot.isCooling {
                    self.cancelResumeRetry()
                    self.rememberForResume(configuration)
                    self.startTimerIfNeeded()
                } else {
                    let failure = response.error ?? .controlFailed
                    self.restoreAutomatic(supersedingCurrentRequest: false,
                                          preserving: failure,
                                          retrySnapshot: retrySnapshot)
                    if allowRetry, self.isTransientResumeError(failure) {
                        self.scheduleResumeRetry(configuration, attempt: retryAttempt)
                    }
                }
            }
        }

        if settleDelay > 0 {
            let work = DispatchWorkItem(block: dispatchApply)
            resumeRetryWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: work)
        } else {
            dispatchApply()
        }
    }

    private func isTransientResumeError(_ error: FanControlErrorCode) -> Bool {
        switch error {
        case .helperUnavailable, .controlFailed, .alreadyControlled:
            return true
        case .noFans, .unsupportedHardware, .authorizationRequired:
            return false
        }
    }

    private func scheduleResumeRetry(_ configuration: FanControlConfiguration, attempt: Int) {
        guard attempt < Self.resumeRetryDelays.count,
              Self.resumableConfiguration == configuration else { return }
        cancelResumeRetry()
        let delay = Self.resumeRetryDelays[attempt]
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resumeRetryWorkItem = nil
            guard !self.snapshot.isCooling,
                  Self.resumableConfiguration == configuration else { return }
            if self.isWorking || self.requestInFlight {
                self.scheduleResumeRetry(configuration, attempt: attempt + 1)
                return
            }
            self.refreshAccessState()
            guard self.accessState == .enabled, !Self.helperAwaitsRegistration else { return }
            self.connection?.invalidate()
            self.connection = nil
            self.lastResumeInitiatedUptime = ProcessInfo.processInfo.systemUptime
            self.performApplyConfiguration(configuration,
                                           settleDelay: 0,
                                           allowRetry: true,
                                           retryAttempt: attempt + 1)
        }
        resumeRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelResumeRetry() {
        resumeRetryWorkItem?.cancel()
        resumeRetryWorkItem = nil
    }

    func restoreAutomatic() {
        restoreAutomatic(supersedingCurrentRequest: false)
    }

    /// The user's own return to System, the one stop a resume must honor.
    func returnToSystem() {
        UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlResumeConfiguration)
        restoreAutomatic()
    }

    private func restoreAutomatic(supersedingCurrentRequest: Bool,
                                  preserving failure: FanControlErrorCode? = nil,
                                  retrySnapshot: FanControlSnapshot? = nil) {
        guard supersedingCurrentRequest || !isWorking else { return }
        cancelResumeRetry()
        refreshAccessState()
        guard accessState == .enabled else { return }
        let generation = beginRequest()
        isWorking = true
        startTimerIfNeeded()
        send(timeout: 20, { proxy, reply in proxy.restoreAutomatic(withReply: reply) }) { response in
            guard self.finishRequest(generation) else { return }
            self.isWorking = false
            guard let response else {
                self.error = .helperUnavailable
                return
            }
            self.apply(response)
            if response.succeeded, !response.snapshot.isCooling {
                if self.snapshot.fans.isEmpty, let retrySnapshot {
                    self.snapshot = retrySnapshot
                }
                if let failure { self.error = failure }
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlRecoveryNeeded)
                if !AppFeature.fanControl.isAvailable {
                    do {
                        try Self.appService.unregister()
                        UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlHelperVersion)
                        self.refreshAccessState()
                    } catch {
                        self.error = .helperUnavailable
                    }
                }
                self.stopIdleWorkIfPossible()
            }
        }
    }

    static func restoreBeforeTerminationIfNeeded() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else { return }
        shared.restoreBeforeTermination()
    }

    private func restoreBeforeTermination() {
        send { proxy, reply in proxy.restoreAutomatic(withReply: reply) } completion: { response in
            if let response, response.succeeded, !response.snapshot.isCooling {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlRecoveryNeeded)
            }
        }
        // Losing the authenticated client connection is itself a restore
        // trigger in the helper, including if the reply cannot beat app exit.
        connection?.invalidate()
        connection = nil
    }

    /// Remember whether the attempted uninstall is removing a registration
    /// that must be restored if the app remains installed.
    static var hasRegisteredHelperForRemoval: Bool {
        switch appService.status {
        case .notRegistered, .notFound: return false
        case .enabled, .requiresApproval: return true
        @unknown default: return true
        }
    }

    /// A failed permission reset leaves the app installed after the helper was
    /// removed. Try to restore its registration and report whether it can run;
    /// macOS may require approval again even when registration succeeds.
    static func restoreRegistrationAfterFailedRemoval() -> Bool {
        let service = appService
        if service.status == .notRegistered || service.status == .notFound {
            try? service.register()
        }
        let status = service.status
        if status == .enabled || status == .requiresApproval {
            UserDefaults.standard.set(helperVersion, forKey: DefaultsKey.fanControlHelperVersion)
        } else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlHelperVersion)
        }
        DispatchQueue.main.async { shared.refresh() }
        return status == .enabled
    }

    /// Used by the complete-uninstall path from its background queue. The
    /// daemon is removed only after it confirms automatic control, so teardown
    /// can never kill the recovery mechanism while a manual session remains.
    ///
    /// Reports whether the daemon is actually gone. A caller that tells someone
    /// the app was fully removed has no other way to know: the registration
    /// outlives the bundle, so a silent failure here reads as success forever.
    @discardableResult
    static func restoreAndUnregisterForRemoval() -> Bool {
        let service = appService
        guard service.status == .enabled else {
            guard service.status != .notRegistered else { return true }
            // A pending recovery keeps the daemon deliberately: it is the only
            // thing that can put the fans back. Still not a clean detach.
            guard !UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded)
            else { return false }
            return unregisterForRemoval(service)
        }
        let connection = NSXPCConnection(machServiceName: FanControlIdentifiers.helperID,
                                         options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: FanControlXPCProtocol.self)
        connection.setCodeSigningRequirement(FanControlIdentifiers.helperCodeRequirement)
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var restored = false
        connection.activate()
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in semaphore.signal() }
            as? FanControlXPCProtocol
        guard let proxy else {
            connection.invalidate()
            return false
        }
        // The charge limit persists in the SMC after the helper is gone, so
        // return charging to 100% before detaching.
        BatteryChargeLimitService.resetForRemoval(using: proxy)
        proxy.restoreAutomatic { data in
            if let response = FanControlIPC.decode(data) {
                resultLock.withLock {
                    restored = response.succeeded && !response.snapshot.isCooling
                }
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 20)
        connection.invalidate()
        guard resultLock.withLock({ restored }) else { return false }
        return unregisterForRemoval(service)
    }

    private static func unregisterForRemoval(_ service: SMAppService) -> Bool {
        do {
            try service.unregister()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Resume

    /// Turning resume on keeps the control already running; turning it off
    /// forgets it, so no later restart brings back an old choice.
    func resumePreferenceDidChange() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.fanControlResume) else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlResumeConfiguration)
            return
        }
        // Only the control running now is kept, never an older one left
        // behind, for example by a restored backup.
        if snapshot.isCooling, let configuration = snapshot.configuration {
            rememberForResume(configuration)
        } else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlResumeConfiguration)
        }
    }

    /// The manual speed or curve to bring back when the app opens or the Mac
    /// wakes, while resume is on and the user has not returned to System.
    private static var resumableConfiguration: FanControlConfiguration? {
        // Picking System in the card is a return to System too, even when a
        // safety stop had already handed the fans back and left no button.
        guard AppFeature.fanControl.isAvailable,
              UserDefaults.standard.bool(forKey: DefaultsKey.fanControlResume),
              UserDefaults.standard.string(forKey: DefaultsKey.fanControlMode)
                != FanControlMode.system.rawValue else { return nil }
        return FanControlConfiguration.decodeResume(
            UserDefaults.standard.string(forKey: DefaultsKey.fanControlResumeConfiguration) ?? "")
    }

    /// A resume never asks for approval or opens System Settings: without an
    /// enabled helper the fans stay with the system until the user acts.
    private func resume(_ configuration: FanControlConfiguration) -> Bool {
        refreshAccessState()
        guard accessState == .enabled, !Self.helperAwaitsRegistration else { return false }
        applyConfiguration(configuration)
        return true
    }

    /// An update brought a helper other than the registered one. Kept control
    /// would hold the recovery flag that blocks its registration swap, so a
    /// resume waits for Fan Control to open and register it first.
    private static var helperAwaitsRegistration: Bool {
        let installed = UserDefaults.standard.string(forKey: DefaultsKey.fanControlHelperVersion) ?? ""
        return !installed.isEmpty && installed != helperVersion
    }

    private func rememberForResume(_ configuration: FanControlConfiguration) {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.fanControlResume),
              let stored = FanControlConfiguration.encodeResume(configuration) else { return }
        UserDefaults.standard.set(stored, forKey: DefaultsKey.fanControlResumeConfiguration)
    }

    // MARK: - Requests

    private func requestStatus() {
        guard !requestInFlight else { return }
        let generation = beginRequest()
        send { proxy, reply in proxy.status(withReply: reply) } completion: { response in
            guard self.finishRequest(generation) else { return }
            guard let response else {
                if self.reRegisterBrokenHelperIfNeeded() { return }
                self.error = .helperUnavailable
                self.refreshLocalProbe(preserveError: .helperUnavailable)
                return
            }
            self.apply(response)
            // Any decoded reply proves that the installed helper speaks this
            // protocol, even when the hardware itself is unsupported.
            UserDefaults.standard.set(Self.helperVersion,
                                      forKey: DefaultsKey.fanControlHelperVersion)
            if response.succeeded, !response.snapshot.isCooling {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlRecoveryNeeded)
            }
        }
    }

    private func send(timeout: TimeInterval = 5,
                      _ operation: @escaping (FanControlXPCProtocol, @escaping (Data) -> Void) -> Void,
                      completion: @escaping (FanControlResponse?) -> Void) {
        var finished = false
        var timeoutItem: DispatchWorkItem?
        let finish: (FanControlResponse?) -> Void = { [weak self] response in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                if let item = timeoutItem {
                    item.cancel()
                    if self?.activeRequestTimeout === item {
                        self?.activeRequestTimeout = nil
                    }
                }
                completion(response)
            }
        }
        guard let (proxy, usedConnection) = proxy(errorHandler: { [weak self] failedConnection in
            DispatchQueue.main.async {
                if self?.connection === failedConnection {
                    failedConnection.invalidate()
                    self?.connection = nil
                }
                finish(nil)
            }
        }) else {
            finish(nil)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard !finished else { return }
            if self?.connection === usedConnection {
                usedConnection.invalidate()
                self?.connection = nil
            }
            finish(nil)
        }
        timeoutItem = item
        activeRequestTimeout?.cancel()
        activeRequestTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
        operation(proxy) { data in
            finish(FanControlIPC.decode(data))
        }
    }

    private func proxy(errorHandler: @escaping (NSXPCConnection) -> Void) -> (FanControlXPCProtocol, NSXPCConnection)? {
        if connection == nil {
            let connection = NSXPCConnection(machServiceName: FanControlIdentifiers.helperID,
                                             options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: FanControlXPCProtocol.self)
            connection.setCodeSigningRequirement(FanControlIdentifiers.helperCodeRequirement)
            connection.interruptionHandler = { [weak self, weak connection] in
                DispatchQueue.main.async {
                    guard let connection, self?.connection === connection else { return }
                    connection.invalidate()
                    self?.connection = nil
                }
            }
            connection.invalidationHandler = { [weak self, weak connection] in
                DispatchQueue.main.async {
                    guard let connection else { return }
                    if self?.connection === connection { self?.connection = nil }
                }
            }
            connection.activate()
            self.connection = connection
        }
        guard let connection,
              let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in errorHandler(connection) })
                  as? FanControlXPCProtocol else { return nil }
        return (proxy, connection)
    }

    private func heartbeat() {
        guard snapshot.isCooling, !requestInFlight, !isWorking else { return }
        let generation = beginRequest()
        send(timeout: 5, { proxy, reply in proxy.heartbeat(withReply: reply) }) { response in
            guard self.finishRequest(generation) else { return }
            guard let response else {
                self.error = .helperUnavailable
                return
            }
            self.apply(response)
            if response.succeeded, !response.snapshot.isCooling {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlRecoveryNeeded)
                self.stopIdleWorkIfPossible()
                // If macOS/SMC reclaimed automatic mode shortly after wake
                // (never for thermal pressure), retry resuming automatically.
                let sinceResume = ProcessInfo.processInfo.systemUptime - self.lastResumeInitiatedUptime
                if sinceResume >= 0, sinceResume < Self.wakeSettlingWindow,
                   response.snapshot.stopReason != .thermalPressure,
                   let configuration = Self.resumableConfiguration {
                    self.scheduleResumeRetry(configuration, attempt: 0)
                }
            }
        }
    }

    private func apply(_ response: FanControlResponse) {
        snapshot = response.snapshot
        error = response.error
        updateCoolingActivity()
    }

    private func updateCoolingActivity() {
        if snapshot.isCooling {
            if coolingActivity == nil {
                // Keep the 1s heartbeat timer from being throttled by App Nap
                // while still allowing the Mac to enter normal idle sleep.
                coolingActivity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiatedAllowingIdleSystemSleep,
                    reason: "Maintain Fan Control heartbeat"
                )
            }
        } else {
            releaseCoolingActivity()
        }
    }

    private func releaseCoolingActivity() {
        if let activity = coolingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            coolingActivity = nil
        }
    }

    private func beginRequest() -> Int {
        activeRequestTimeout?.cancel()
        activeRequestTimeout = nil
        requestGeneration += 1
        requestInFlight = true
        return requestGeneration
    }

    private func finishRequest(_ generation: Int) -> Bool {
        guard generation == requestGeneration else { return false }
        requestInFlight = false
        return true
    }

    // MARK: - Registration and local reads

    private func refreshAccessState() {
        switch Self.appService.status {
        case .notRegistered: accessState = .notRegistered
        case .enabled: accessState = .enabled
        case .requiresApproval: accessState = .requiresApproval
        // A bundled daemon can report notFound before its first registration.
        // register() then moves it to the user-approval state.
        case .notFound: accessState = .notRegistered
        @unknown default: accessState = .unavailable
        }
    }

    /// Apple requires a changed embedded daemon to be unregistered before it
    /// is registered again. This runs once per app build and only when the user
    /// opens an already-authorized Fan Control surface.
    private func replaceRegistrationIfNeeded() -> Bool {
        let installed = UserDefaults.standard.string(forKey: DefaultsKey.fanControlHelperVersion) ?? ""
        let current = Self.helperVersion
        guard !installed.isEmpty, installed != current,
              registrationAttemptedVersion != current,
              !UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else { return false }
        return performHelperReRegistration(version: current)
    }

    private func reRegisterBrokenHelperIfNeeded() -> Bool {
        let current = Self.helperVersion
        guard registrationAttemptedVersion != current,
              !UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else { return false }
        return performHelperReRegistration(version: current)
    }

    private func performHelperReRegistration(version current: String) -> Bool {
        registrationAttemptedVersion = current
        isWorking = true
        Self.appService.unregister { error in
            DispatchQueue.main.async {
                guard error == nil else {
                    self.isWorking = false
                    self.error = .helperUnavailable
                    self.refreshLocalProbe(preserveError: .helperUnavailable)
                    return
                }
                do {
                    try Self.appService.register()
                    UserDefaults.standard.set(current, forKey: DefaultsKey.fanControlHelperVersion)
                    self.isWorking = false
                    self.refreshAccessState()
                    if self.accessState == .requiresApproval {
                        SMAppService.openSystemSettingsLoginItems()
                    } else if self.accessState == .enabled {
                        self.requestStatus()
                    }
                } catch {
                    self.isWorking = false
                    self.refreshAccessState()
                    if self.accessState == .requiresApproval {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    self.error = .helperUnavailable
                    self.refreshLocalProbe(preserveError: .helperUnavailable)
                }
            }
        }
        return true
    }

    private func refreshLocalProbe(preserveError: FanControlErrorCode? = nil) {
        probeQueue.async {
            if self.probeHardware == nil { self.probeHardware = FanControlHardware() }
            let result: Result<FanControlSnapshot, FanControlErrorCode>
            guard let probe = self.probeHardware else {
                result = .failure(preserveError ?? .unsupportedHardware)
                DispatchQueue.main.async { self.applyProbe(result, preserveError: preserveError) }
                return
            }
            do {
                result = .success(try probe.readOnlySnapshot())
            } catch FanControlHardwareError.noFans {
                result = .failure(.noFans)
            } catch FanControlHardwareError.alreadyControlled {
                if let snapshot = try? probe.telemetrySnapshot() {
                    DispatchQueue.main.async {
                        self.applyProbeSnapshot(snapshot, error: preserveError ?? .alreadyControlled, allowWhenEnabled: preserveError != nil)
                    }
                    return
                }
                result = .failure(preserveError ?? .alreadyControlled)
            } catch {
                if let snapshot = try? probe.telemetrySnapshot() {
                    DispatchQueue.main.async {
                        self.applyProbeSnapshot(snapshot, error: preserveError ?? .unsupportedHardware, allowWhenEnabled: preserveError != nil)
                    }
                    return
                }
                result = .failure(preserveError ?? .unsupportedHardware)
            }
            DispatchQueue.main.async { self.applyProbe(result, preserveError: preserveError) }
        }
    }

    private func applyProbe(_ result: Result<FanControlSnapshot, FanControlErrorCode>,
                            preserveError: FanControlErrorCode? = nil) {
        guard accessState != .enabled || preserveError != nil else { return }
        switch result {
        case .success(let snapshot):
            let resolvedError = preserveError
                ?? (snapshot.fans.contains(where: \.isManuallyControlled) ? .alreadyControlled : nil)
            applyProbeSnapshot(snapshot, error: resolvedError, allowWhenEnabled: preserveError != nil)
        case .failure(let error):
            snapshot = .empty
            self.error = preserveError ?? error
        }
    }

    private func applyProbeSnapshot(_ snapshot: FanControlSnapshot,
                                    error: FanControlErrorCode?,
                                    allowWhenEnabled: Bool = false) {
        guard accessState != .enabled || allowWhenEnabled else { return }
        self.snapshot = snapshot
        self.error = error
    }

    private func restoreThenUnregister() {
        refreshAccessState()
        guard accessState != .notRegistered else { return }
        if accessState != .enabled {
            guard !UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else {
                error = .authorizationRequired
                return
            }
            do {
                try Self.appService.unregister()
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlHelperVersion)
                refreshAccessState()
            } catch {
                self.error = .helperUnavailable
            }
            return
        }
        let generation = beginRequest()
        isWorking = true
        // Return charging to 100% first; the helper serializes both requests.
        send(timeout: 20, { proxy, reply in
            proxy.setBatteryChargeLimit(BatteryChargeLimitPolicy.maximumLimit) { _ in }
            proxy.restoreAutomatic(withReply: reply)
        }) { response in
            guard self.finishRequest(generation) else { return }
            self.isWorking = false
            guard let response, response.succeeded, !response.snapshot.isCooling else { return }
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlRecoveryNeeded)
            guard !AppFeature.fanControl.isAvailable else {
                self.stopIdleWorkIfPossible()
                return
            }
            do {
                try Self.appService.unregister()
                UserDefaults.standard.removeObject(forKey: DefaultsKey.fanControlHelperVersion)
                self.refreshAccessState()
            } catch {
                self.error = .helperUnavailable
            }
            self.stopIdleWorkIfPossible()
        }
    }

    // MARK: - Timers and system state

    private func startTimerIfNeeded() {
        guard panelIsVisible || snapshot.isCooling
                || UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else { return }
        startObservingSystemState()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.tickCount += 1
            if self.snapshot.isCooling {
                self.heartbeat()
            } else if self.panelIsVisible, self.error != .controlFailed,
                      self.tickCount.isMultiple(of: 2) {
                self.refresh()
            }
        }
        // The helper drops cooling once a heartbeat is `heartbeatLimit` seconds
        // old, so a second's cadence has six to spare; matching the leeway the
        // helper's own watchdog already takes lets these wakes coalesce with
        // everything else on the run loop instead of standing alone.
        timer?.tolerance = 0.1
    }

    private func stopIdleWorkIfPossible() {
        guard !panelIsVisible, !snapshot.isCooling,
              !UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) else { return }
        timer?.invalidate()
        timer = nil
        connection?.invalidate()
        connection = nil
        // A resume waits for the next wake, which only these observers see.
        guard Self.resumableConfiguration == nil else { return }
        stopObservingSystemState()
    }

    private func startObservingSystemState() {
        guard !observingWorkspace else { return }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(workspaceWillSleep),
                           name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(workspaceDidWake),
                           name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(workspaceScreensDidWake),
                           name: NSWorkspace.screensDidWakeNotification, object: nil)
        observingWorkspace = true
    }

    private func stopObservingSystemState() {
        guard observingWorkspace else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        observingWorkspace = false
    }

    @objc private func workspaceWillSleep() {
        cancelResumeRetry()
        releaseCoolingActivity()
        pendingWakeResume = true
        if UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) {
            restoreAutomatic(supersedingCurrentRequest: true)
        }
    }

    @objc private func workspaceScreensDidWake() {
        guard !snapshot.isCooling, !isWorking, !requestInFlight,
              snapshot.stopReason != .thermalPressure,
              error != .noFans, error != .unsupportedHardware,
              let configuration = Self.resumableConfiguration else { return }
        refreshAccessState()
        guard accessState == .enabled, !Self.helperAwaitsRegistration else { return }
        pendingWakeResume = false
        connection?.invalidate()
        connection = nil
        lastResumeInitiatedUptime = ProcessInfo.processInfo.systemUptime
        performApplyConfiguration(configuration,
                                  settleDelay: 1.0,
                                  allowRetry: true,
                                  retryAttempt: 0)
    }

    @objc private func workspaceDidWake() {
        if let configuration = Self.resumableConfiguration, resume(configuration) { return }
        if UserDefaults.standard.bool(forKey: DefaultsKey.fanControlRecoveryNeeded) {
            restoreAutomatic(supersedingCurrentRequest: true)
        } else if panelIsVisible {
            refresh()
        }
    }
}
