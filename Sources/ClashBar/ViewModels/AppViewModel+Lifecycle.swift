import AppKit
import Foundation

@MainActor
extension AppViewModel {
    private struct CoreBootstrapOptions {
        let overlaySyncingKey: String
        let providerTrigger: ProviderRefreshTrigger
        let refreshProxyGroupsAfterBootstrap: Bool
        let refreshSystemProxyBeforeOverlay: Bool
        let refreshSystemProxyAfterBootstrap: Bool
        let autoTestGroupLatencies: Bool
    }

    private enum CoreTransitionKind {
        case stop
        case restart
    }

    func startCore(trigger: StartTrigger = .manual, alertOnFailure: Bool = true) async {
        guard !self.showsDashboard, !isCoreActionProcessing else { return }
        self.cancelPendingCoreAutoRestart(reason: "core start requested")
        if trigger == .manual {
            shouldResumeCoreAfterNetworkRecovery = false
        }
        coreActionState = .starting
        defer { coreActionState = .idle }
        var settingsOverlay = currentEditableSettingsSnapshot()
        settingsOverlay = self.overlayApplyingPendingCoreFeatureRecovery(settingsOverlay)
        preserveLocalSettingsOnNextSync = true
        var launchingConfigPath: String?
        do {
            guard let configPath = await resolveSelectedConfigPath() else {
                let message = tr("log.start.no_config")
                self.reportCoreStartFailure(
                    message: message, trigger: trigger, markFailedOnManual: false, alert: alertOnFailure)
                return
            }
            launchingConfigPath = configPath

            settingsOverlay = try await prepareTunOverlayForCoreStartup(settingsOverlay)

            guard await self.validateConfigBeforeCoreLaunch(configPath: configPath) else {
                preserveLocalSettingsOnNextSync = false
                if trigger == .auto {
                    let fileName = URL(fileURLWithPath: configPath).lastPathComponent
                    startupErrorMessage = tr("app.config.validation_failed.startup", fileName)
                    statusText = "Stopped"
                    apiStatus = .unknown
                } else {
                    statusText = "Failed"
                    apiStatus = .failed
                }
                return
            }

            let launchController = applyExternalControllerFromSelectedConfigFile(configPath: configPath)
            statusText = "Starting"
            _ = try await self.processManager.start(configPath: configPath, controller: launchController)

            await self.completeCoreBootstrap(
                configPath: configPath,
                settingsOverlay: settingsOverlay,
                options: CoreBootstrapOptions(
                    overlaySyncingKey: "start-overlay",
                    providerTrigger: .start,
                    refreshProxyGroupsAfterBootstrap: false,
                    refreshSystemProxyBeforeOverlay: true,
                    refreshSystemProxyAfterBootstrap: false,
                    autoTestGroupLatencies: true))

            self.resetCoreAutoRestartState()
        } catch {
            preserveLocalSettingsOnNextSync = false
            var message = tr("log.start.failed", self.coreErrorMessage(error))
            if let hint = await self.describeStartupPortConflictHint(configPath: launchingConfigPath) {
                message += "\n" + hint
            }
            self.reportCoreStartFailure(
                message: message, trigger: trigger, markFailedOnManual: true, alert: alertOnFailure)
        }
    }

    /// 启动失败时补一条可读诊断：配置里声明的端口被谁占着。
    private func describeStartupPortConflictHint(configPath: String?) async -> String? {
        let path: String
        if let configPath, !configPath.isEmpty {
            path = configPath
        } else if let resolved = await self.resolveSelectedConfigPath() {
            path = resolved
        } else {
            return nil
        }
        let conflicts = await Task.detached(priority: .utility) {
            CoreStartupDiagnostics.portConflicts(configPath: path)
        }.value
        guard !conflicts.isEmpty else { return nil }
        let detail = conflicts
            .map { tr("app.core.port_conflict.item", Int32($0.port), $0.processName, $0.pid) }
            .joined(separator: "；")
        return tr("app.core.port_conflict.hint", detail)
    }

    private func reportCoreStartFailure(
        message: String,
        trigger: StartTrigger,
        markFailedOnManual: Bool,
        alert: Bool = true)
    {
        self.appendLog(level: "error", message: message)
        if alert {
            self.presentCoreFailureAlert(
                title: self.tr("app.core.alert.start_failed.title"),
                message: message,
                dedupeKey: "core-start-failed")
        }
        if trigger == .auto {
            self.startupErrorMessage = message
            self.statusText = "Stopped"
            self.apiStatus = .unknown
        } else if markFailedOnManual {
            self.statusText = "Failed"
            self.apiStatus = .failed
        }
    }

    /// 内核在非主动停止的情况下退出（崩溃、被 kill、OOM）。先按退避重试，
    /// 用完配额才提示用户——否则人不在电脑前时代理会一直断着。
    func handleUnexpectedCoreTermination(code: Int32) {
        let message = tr("log.process.terminated", code)
        statusText = "Failed"
        apiStatus = .failed
        resetTrafficPresentation()
        appendLog(level: "error", message: message)
        cancelPolling()

        guard self.shouldAutoRestartCore() else {
            if coreActionState == .idle {
                presentCoreFailureAlert(
                    title: tr("app.core.alert.process_terminated.title"),
                    message: message,
                    dedupeKey: "core-process-terminated",
                    style: .critical)
            }
            return
        }

        let attempt = coreAutoRestartAttempt + 1
        coreAutoRestartAttempt = attempt
        if coreAutoRestartWindowStart == nil {
            coreAutoRestartWindowStart = Date()
        }
        let index = min(attempt - 1, coreAutoRestartBackoffSeconds.count - 1)
        let delay = coreAutoRestartBackoffSeconds[index]
        appendLog(
            level: "warning",
            message: tr(
                "log.core.auto_restart.scheduled",
                Int32(clamping: Int64(delay)),
                Int32(attempt),
                Int32(coreAutoRestartMaxAttempts)))

        coreAutoRestartTask?.cancel()
        coreAutoRestartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard !self.isPreparingForTermination else { return }
            // 先清掉当前任务句柄，防止 startCore 里的取消逻辑取消到自身。
            self.coreAutoRestartTask = nil
            // 最后一次尝试失败才弹窗，避免连续三次告警糊住屏幕。
            await self.startCore(
                trigger: .auto,
                alertOnFailure: attempt >= self.coreAutoRestartMaxAttempts)
        }
    }

    private func shouldAutoRestartCore() -> Bool {
        if self.isPreparingForTermination || self.showsDashboard {
            return false
        }
        if let start = coreAutoRestartWindowStart, Date().timeIntervalSince(start) > coreAutoRestartWindow {
            self.resetCoreAutoRestartState()
        }
        return coreAutoRestartAttempt < coreAutoRestartMaxAttempts
    }

    private func resetCoreAutoRestartState() {
        coreAutoRestartAttempt = 0
        coreAutoRestartWindowStart = nil
    }

    func cancelPendingCoreAutoRestart(reason: String) {
        guard coreAutoRestartTask != nil else { return }
        coreAutoRestartTask?.cancel()
        coreAutoRestartTask = nil
        self.appendLog(level: "info", message: tr("log.core.auto_restart.cancelled", reason))
    }

    func stopCore(trigger: StopTrigger = .manual) async {
        guard !self.showsDashboard, !isCoreActionProcessing else { return }
        if trigger == .manual {
            shouldResumeCoreAfterNetworkRecovery = false
        }
        // 用户显式 Stop 时，任何排队中的自动重启都必须失效，否则停了又自己起来。
        self.cancelPendingCoreAutoRestart(reason: "stop requested")
        self.resetCoreAutoRestartState()
        let recoverySnapshotBeforeStop = self.currentCoreFeatureRecoverySnapshot()
        coreActionState = .stopping
        defer { coreActionState = .idle }
        await self.prepareCoreFeatureRecoveryBeforeCoreTransition(
            fallbackRecovery: recoverySnapshotBeforeStop,
            transitionKind: .stop,
            disableRuntimeTunBeforeStop: trigger == .networkLoss)
        self.cancelDeferredEditableSettingsOverlaySync()
        cancelProviderRefresh(reason: "stop requested")
        await self.processManager.stop()
        cancelPolling()
        statusText = "Stopped"
        apiStatus = .unknown
        clearProxyPresentation()
        resetTrafficPresentation()
    }

    func restartCore(trigger: ProviderRefreshTrigger = .restart) async {
        guard !self.showsDashboard, !isCoreActionProcessing else { return }
        self.cancelPendingCoreAutoRestart(reason: "restart requested")
        coreActionState = .restarting
        defer { coreActionState = .idle }
        preserveLocalSettingsOnNextSync = true
        cancelProviderRefresh(reason: "restart requested")
        do {
            guard let configPath = await resolveSelectedConfigPath() else {
                self.reportCoreRestartFailure(message: tr("log.start.no_config"))
                return
            }

            guard await self.validateConfigBeforeCoreLaunch(configPath: configPath) else {
                preserveLocalSettingsOnNextSync = false
                return
            }

            let launchController = applyExternalControllerFromSelectedConfigFile(configPath: configPath)
            let recoverySnapshotBeforeRestart = self.currentCoreFeatureRecoverySnapshot()
            await self.prepareCoreFeatureRecoveryBeforeCoreTransition(
                fallbackRecovery: recoverySnapshotBeforeRestart,
                transitionKind: .restart,
                disableRuntimeTunBeforeStop: false)
            let settingsOverlay = self.overlayApplyingPendingCoreFeatureRecovery(currentEditableSettingsSnapshot())
            _ = try await self.processManager.restart(configPath: configPath, controller: launchController)
            await self.completeCoreBootstrap(
                configPath: configPath,
                settingsOverlay: settingsOverlay,
                options: CoreBootstrapOptions(
                    overlaySyncingKey: "restart-overlay",
                    providerTrigger: trigger,
                    refreshProxyGroupsAfterBootstrap: true,
                    refreshSystemProxyBeforeOverlay: false,
                    refreshSystemProxyAfterBootstrap: true,
                    autoTestGroupLatencies: false))
        } catch {
            preserveLocalSettingsOnNextSync = false
            self.reportCoreRestartFailure(message: tr("log.restart.failed", self.coreErrorMessage(error)))
        }
    }

    private func reportCoreRestartFailure(message: String) {
        self.appendLog(level: "error", message: message)
        self.presentCoreFailureAlert(
            title: self.tr("app.core.alert.restart_failed.title"),
            message: message,
            dedupeKey: "core-restart-failed")
    }

    func performPrimaryCoreAction() async {
        guard !isCoreActionProcessing else { return }
        if isRuntimeRunning {
            await self.restartCore()
        } else {
            await self.startCore(trigger: .manual)
        }
    }

    func setUILanguage(_ language: AppLanguage) {
        guard uiLanguage != language else { return }
        uiLanguage = language
        defaults.set(language.rawValue, forKey: uiLanguageKey)
    }

    func setAppearanceMode(_ mode: AppAppearanceMode) {
        guard appearanceMode != mode else { return }
        appearanceMode = mode
        defaults.set(mode.rawValue, forKey: appearanceModeKey)
        self.applyAppAppearance()
    }

    func quitApp() async {
        self.prepareForTermination()
        self.isPanelPresented = false
        for window in NSApplication.shared.windows {
            window.orderOut(nil)
        }
        NSApplication.shared.terminate(nil)
    }

    func shutdownForTermination() {
        self.prepareForTermination()
        guard self.hasStartedLocalSession, !self.isRemoteOnly else { return }
        self.systemProxyService.clearBlocking(timeout: 2.0)
        if processManager.isRunning {
            self.processManager.stopImmediately()
        }
    }

    func suspendLocalMonitoring() {
        self.cancelPendingCoreAutoRestart(reason: "local monitoring suspended")
        self.stopNetworkReachabilityMonitoring()
        self.stopConfigDirectoryMonitoring()
        self.stopRemoteConfigAutoUpdateTask()
        self.stopRemoteConfigMenuRefreshTimer()
        self.ssidStrategyApplyTask?.cancel()
        self.ssidStrategyApplyTask = nil
        self.ssidMonitorService.stop()
        self.isSSIDStrategyMonitoring = false
        self.autoStartTask?.cancel()
        self.autoStartTask = nil
    }

    func cancelOwnedTasks() {
        self.suspendLocalMonitoring()
        self.cancelDeferredEditableSettingsOverlaySync()
        self.cancelProviderRefresh(reason: "quit requested")
        self.cancelPolling()
        self.streamCoordinator.cancelAll()
        self.remoteMachineStore.stopPeriodicConnectivityChecks()
        self.trafficDecodeTask?.cancel()
        self.trafficDecodeTask = nil
        self.mihomoLogFlushTask?.cancel()
        self.mihomoLogFlushTask = nil
        self.startupLatencyTask?.cancel()
        self.startupLatencyTask = nil
        self.startupRefreshTask?.cancel()
        self.startupRefreshTask = nil
        self.proxyPortsAutoSaveTask?.cancel()
        self.proxyPortsAutoSaveTask = nil
        self.settingsFeedbackClearTask?.cancel()
        self.settingsFeedbackClearTask = nil
        self.coreUpgradeFeedbackClearTask?.cancel()
        self.coreUpgradeFeedbackClearTask = nil
        self.geoUpdateFeedbackClearTask?.cancel()
        self.geoUpdateFeedbackClearTask = nil
    }

    private func prepareForTermination() {
        // 退出流程开始后，内核被关掉属于正常行为，不能触发自动重启。
        self.isPreparingForTermination = true
        self.cancelPendingCoreAutoRestart(reason: "app terminating")
        // Legacy one-shot key records the transient runtime state. It is deliberately
        // not used to restore the switch: after Stop, isSystemProxyEnabled is false.
        // The persisted user intent is written only by toggleSystemProxy.
        if self.hasStartedLocalSession, !self.isRemoteOnly {
            self.defaults.set(self.isSystemProxyEnabled, forKey: self.systemProxyEnabledOnQuitKey)
        }
        self.cancelOwnedTasks()
        self.flushPendingMihomoLogsIfNeeded()
        self.clashbarLogStore?.flush()
        self.mihomoLogStore?.flush()
    }

    func applyAppAppearance() {
        let app = NSApplication.shared
        switch appearanceMode {
        case .system:
            app.appearance = nil
        case .light:
            app.appearance = NSAppearance(named: .aqua)
        case .dark:
            app.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func normalizeMode(_ raw: String?) -> CoreMode? {
        guard let raw else { return nil }
        return CoreMode(rawValue: raw.lowercased())
    }

    @discardableResult
    func validateConfigBeforeCoreLaunch(configPath: String) async -> Bool {
        guard let details = await self.configValidationFailureDetails(configPath: configPath) else {
            return true
        }

        if details.contains("configuration file"), details.contains("is empty") {
            guard await (try? Task.sleep(for: .milliseconds(500))) != nil else { return false }
            guard let retry = await self.configValidationFailureDetails(configPath: configPath) else { return true }
            self.handleConfigValidationFailure(configPath: configPath, details: retry)
        } else {
            self.handleConfigValidationFailure(configPath: configPath, details: details)
        }
        return false
    }

    func configValidationFailureDetails(configPath: String) async -> String? {
        do {
            try await self.processManager.validateConfig(configPath: configPath)
            return nil
        } catch {
            let detailsRaw = self.coreErrorMessage(error).trimmingCharacters(in: .whitespacesAndNewlines)
            return detailsRaw.isEmpty ? tr("ui.common.unknown") : detailsRaw
        }
    }

    func handleConfigValidationFailure(configPath: String, details: String) {
        let fileName = URL(fileURLWithPath: configPath).lastPathComponent
        appendLog(level: "error", message: tr("log.config.validate_failed", fileName, details))
        self.presentConfigValidationFailedAlert(fileName: fileName, details: details)
    }

    func restartCoreIfNeededForConfigSwitch(previousPath: String?, nextPath: String?) async {
        guard let nextPath, previousPath != nextPath, processManager.isRunning else { return }

        pendingConfigSwitchOverlaySettings = currentEditableSettingsSnapshot()
        preserveLocalSettingsOnNextSync = true
        clearProxyPresentation()
        appendLog(level: "info", message: tr("log.config.changed_restart"))
        cancelProviderRefresh(reason: "config switch requested")
        await self.restartCore(trigger: .configSwitch)
        await applyPendingConfigSwitchSettingsOverlayIfNeeded()
    }

    func refreshProxyGroupsAfterRestart() async {
        for _ in 0..<8 {
            await refreshProxyGroups()
            if apiStatus == .healthy {
                return
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    func attemptAutoStartIfNeeded() async {
        if didAttemptAutoStart {
            return
        }
        didAttemptAutoStart = true
        await self.startCore(trigger: .auto)
    }

    private func completeCoreBootstrap(
        configPath: String,
        settingsOverlay: EditableSettingsSnapshot,
        options: CoreBootstrapOptions) async
    {
        statusText = "Running"
        apiStatus = .healthy
        resetTrafficPresentation()
        ensureAPIClient()
        startPolling()
        await refreshFromAPI(includeSlowCalls: true)

        await self.syncEditableSettingsOverlayForCoreBootstrap(
            settingsOverlay,
            syncingKey: options.overlaySyncingKey)
        await validateTunPermissionsOnStartup()
        await ensureTunStackOnStartupIfNeeded()
        await self.verifyTunAfterOverlayIfNeeded(overlay: settingsOverlay)
        enqueueProviderRefresh(trigger: options.providerTrigger)

        if options.refreshProxyGroupsAfterBootstrap {
            await self.refreshProxyGroupsAfterRestart()
        }

        await self.restoreLocalSelectionsIfNeeded()
        scheduleSystemProxyStartupPostflight(
            refreshStatusBeforeOverlay: options.refreshSystemProxyBeforeOverlay,
            refreshStatusAfterBootstrap: options.refreshSystemProxyAfterBootstrap)

        defaults.set(configPath, forKey: lastSuccessfulConfigPathKey)
        startupErrorMessage = nil
        await self.restoreCoreFeaturesAfterStartupIfNeeded()
        enforceNetworkManagedCorePolicyIfNeeded()

        if options.autoTestGroupLatencies {
            self.startupLatencyTask?.cancel()
            self.startupLatencyTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.refreshAllGroupLatencies()
            }
        }
    }

    private func overlayApplyingPendingCoreFeatureRecovery(_ overlay: EditableSettingsSnapshot)
        -> EditableSettingsSnapshot
    {
        guard let recovery = self.pendingCoreFeatureRecoveryState, recovery.tunEnabled else { return overlay }
        return overlay.withTunEnabled(true)
    }

    private func currentCoreFeatureRecoverySnapshot() -> CoreFeatureRecoveryState {
        self.mergeCoreFeatureRecoveryStates(
            CoreFeatureRecoveryState(
                systemProxyEnabled: self.isSystemProxyEnabled,
                tunEnabled: self.isTunEnabled),
            self.pendingCoreFeatureRecoveryState)
    }

    private func mergeCoreFeatureRecoveryStates(
        _ first: CoreFeatureRecoveryState?,
        _ second: CoreFeatureRecoveryState?) -> CoreFeatureRecoveryState
    {
        CoreFeatureRecoveryState(
            systemProxyEnabled: (first?.systemProxyEnabled ?? false) || (second?.systemProxyEnabled ?? false),
            tunEnabled: (first?.tunEnabled ?? false) || (second?.tunEnabled ?? false))
    }

    private func prepareCoreFeatureRecoveryBeforeCoreTransition(
        fallbackRecovery: CoreFeatureRecoveryState,
        transitionKind: CoreTransitionKind,
        disableRuntimeTunBeforeStop: Bool) async
    {
        let runtimeRunningBeforeTransition = self.isRuntimeRunning
        let capturedRecovery = CoreFeatureRecoveryState(
            systemProxyEnabled: runtimeRunningBeforeTransition && self.isSystemProxyEnabled,
            tunEnabled: runtimeRunningBeforeTransition && self.isTunEnabled)

        let baseRecovery: CoreFeatureRecoveryState = if capturedRecovery.shouldRecoverAnyFeature {
            capturedRecovery
        } else {
            fallbackRecovery
        }

        let recovery = self.mergeCoreFeatureRecoveryStates(baseRecovery, self.pendingCoreFeatureRecoveryState)
        self.pendingCoreFeatureRecoveryState = recovery.shouldRecoverAnyFeature ? recovery : nil

        if runtimeRunningBeforeTransition, recovery.tunEnabled {
            if transitionKind == .stop, disableRuntimeTunBeforeStop {
                do {
                    try await self.applyTunRuntimeChange(enabled: false)
                } catch {
                    self.appendLog(
                        level: "error",
                        message: self.tr("log.tun.toggle_failed", self.tunErrorMessage(error)))
                }
            }
            self.isTunEnabled = false
            self.appendLog(level: "info", message: self.tr("log.tun.toggled", self.tr("log.tun.disabled")))
        }

        guard self.isSystemProxyEnabled else { return }
        self.isProxySyncing = true
        defer { self.isProxySyncing = false }

        do {
            try await self.applySystemProxy(enabled: false, host: self.controllerHost(), ports: .disabled)
            self.isSystemProxyEnabled = false
            self.systemProxyActiveDisplay = nil
            self.clearSystemProxyOpenFailureHint()
            self.appendLog(
                level: "info",
                message: self.tr("log.system_proxy.toggled", self.tr("log.system_proxy.disabled")))
        } catch {
            self.appendLog(
                level: "error",
                message: self.tr("log.system_proxy.toggle_failed", self.systemProxyErrorMessage(error)))
            await self.refreshSystemProxyHelperStatus()
            await self.refreshSystemProxyStatus()
        }
    }

    func seedCoreFeatureRecoveryFromPersistedQuitState() {
        // The legacy key holds the state at quit time, which is false when the user
        // paused (Stop) before quitting. Discard it and rebuild from the persisted
        // user intent instead.
        defaults.removeObject(forKey: systemProxyEnabledOnQuitKey)
        self.restorePersistedSystemProxyState()
    }

    func restoreCoreFeaturesAfterStartupIfNeeded() async {
        guard let recovery = self.pendingCoreFeatureRecoveryState else { return }
        guard recovery.shouldRecoverAnyFeature else {
            self.pendingCoreFeatureRecoveryState = nil
            return
        }
        guard self.isRuntimeRunning else { return }

        if self.networkReachabilityStatus == .offline {
            return
        }

        var remainingSystemProxyRecovery = recovery.systemProxyEnabled
        var remainingTunRecovery = recovery.tunEnabled

        if recovery.tunEnabled {
            var tunRestored = false
            do {
                let runtimeConfig = try await self.fetchRuntimeConfigSnapshot()
                if runtimeConfig.tunEnabled != true {
                    try await self.patchTunConfig(enable: true)
                    try await self.verifyTunRuntimeState(expectedEnabled: true)
                    tunRestored = true
                } else if self.isTunEnabled {
                    tunRestored = true
                }
            } catch {
                self.appendLog(
                    level: "error",
                    message: self.tr("log.tun.toggle_failed", self.tunErrorMessage(error)))
            }

            if tunRestored {
                self.isTunEnabled = true
                self.persistEditableSettingsSnapshot()
                remainingTunRecovery = false
                self.appendLog(level: "info", message: self.tr("log.tun.toggled", self.tr("log.tun.enabled")))
            }
        }

        if recovery.systemProxyEnabled {
            self.isProxySyncing = true
            defer { self.isProxySyncing = false }

            do {
                let target = try await self.resolveSystemProxyTargetFromRuntimeConfig()
                let isAlreadyConfigured = try await self.isSystemProxyConfigured(
                    host: target.host,
                    ports: target.ports)
                if !isAlreadyConfigured {
                    try await self.applySystemProxy(enabled: true, host: target.host, ports: target.ports)
                }
                self.isSystemProxyEnabled = true
                self.clearSystemProxyOpenFailureHint()
                self.systemProxyActiveDisplay = self.buildSystemProxyDisplayString(
                    host: target.host,
                    ports: target.ports)
                remainingSystemProxyRecovery = false
                self.appendLog(
                    level: "info",
                    message: self.tr("log.system_proxy.toggled", self.tr("log.system_proxy.enabled")))
            } catch {
                self.appendLog(
                    level: "error",
                    message: self.tr("log.system_proxy.toggle_failed", self.systemProxyErrorMessage(error)))
                self.updateSystemProxyOpenFailureHint(for: error)
                await self.refreshSystemProxyHelperStatus()
                await self.refreshSystemProxyStatus()
            }
        }

        let remaining = CoreFeatureRecoveryState(
            systemProxyEnabled: remainingSystemProxyRecovery,
            tunEnabled: remainingTunRecovery)
        self.pendingCoreFeatureRecoveryState = remaining.shouldRecoverAnyFeature ? remaining : nil
    }
}
