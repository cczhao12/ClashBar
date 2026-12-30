import Foundation

@MainActor
extension AppViewModel {
    func configureManagedProcessCallbacks() {
        self.mihomoBinaryPath = self.processManager.detectedBinaryPath ?? "-"
        if let managedProcess = self.processManager as? MihomoProcessManager {
            managedProcess.onLog = { [weak self] line in
                Task { @MainActor in
                    guard self?.showsDashboard != true else { return }
                    self?.appendMihomoLog(level: "info", message: line)
                }
            }
            managedProcess.onTermination = { [weak self] code in
                Task { @MainActor in
                    guard let self, self.showsDashboard == false else { return }
                    self.handleUnexpectedCoreTermination(code: code)
                }
            }
        }
    }

    func bootstrapDirectoriesAndLogs() {
        do {
            try self.workingDirectoryManager.bootstrapDirectories()
            ensureLogFileExists()
            seedBundledConfigIfNeeded()
        } catch {
            appendLog(level: "error", message: tr("log.working_dir_init_failed", error.localizedDescription))
        }
    }

    func start() {
        guard !self.didStart else { return }
        if self.remoteMachineStore.startupMode == nil {
            // Existing installations retain local startup, including unattended login launches.
            let hasLocalSetup = self.defaults.string(forKey: self.selectedConfigKey) != nil
                || self.defaults.string(forKey: self.lastSuccessfulConfigPathKey) != nil || self.autoStartCore
            if hasLocalSetup {
                self.remoteMachineStore.startupMode = .local
            } else {
                // 首次启动且本机没有任何配置：用非阻塞面板异步询问启动模式，
                // 保持 start() 本身同步返回，不进入模态事件循环。
                self.didStart = true
                self.isAwaitingInitialStartupModeChoice = true
                Task { [weak self] in
                    guard let self else { return }
                    let mode = await self.chooseStartupMode()
                    self.remoteMachineStore.startupMode = mode
                    self.isAwaitingInitialStartupModeChoice = false
                    self.continueStartAfterStartupModeSelection()
                }
                return
            }
        }
        self.didStart = true
        self.continueStartAfterStartupModeSelection()
    }

    private func continueStartAfterStartupModeSelection() {
        self.isRemoteOnly = self.remoteMachineStore.startupMode == .dashboard
        if self.isRemoteOnly {
            self.activateRemoteDashboard(self.remoteMachineStore.dashboardMachine)
            return
        }
        self.startLocalSession()
        self.presentInitialNoCoreSetupGuideIfNeeded()
    }

    func startLocalSession() {
        self.hasStartedLocalSession = true
        self.remoteMachineStore.resetActiveTarget()
        self.configureManagedProcessCallbacks()
        self.bootstrapDirectoriesAndLogs()
        self.performDeferredInitialization()
    }

    private func performDeferredInitialization() {
        restoreSavedConfigDirectory()
        if let name = self.restoringLocalSession?.configName {
            if let file = self.configService.availableConfigs.first(where: { $0.lastPathComponent == name }) {
                self.configService.selectConfig(file)
                self.syncSelectedConfigSelection(file)
            }
        } else {
            self.restoreLastSuccessfulConfigIfAvailable()
        }
        self.remoteConfigSubscriptions = loadPersistedRemoteConfigSubscriptions()
        pruneRemoteConfigSubscriptionsIfNeeded()
        restartRemoteConfigBackgroundTasksIfNeeded()
        self.ssidStrategyRules = loadPersistedSSIDStrategyRules()
        self.pruneSSIDStrategyRulesIfNeeded()
        if let configPath = self.configService.selectedConfig?.path {
            _ = self.applyExternalControllerFromSelectedConfigFile(configPath: configPath)
        } else {
            self.refreshControllerUIURL()
        }
        if let persisted = self.restoringLocalSession?.settings ?? self.loadPersistedEditableSettingsSnapshot() {
            applyEditableSettingsSnapshotToUI(persisted)
            self.preserveLocalSettingsOnNextSync = true
            if self.restoringLocalSession == nil { self.pendingAppLaunchOverlaySettings = persisted }
        }
        let persistedSystemProxyExceptions = loadPersistedSystemProxyExceptions() ?? Self.defaultSystemProxyExceptions
        self.replaceSystemProxyExceptionsDraft(with: persistedSystemProxyExceptions)
        self.lastSavedSystemProxyExceptions = self.normalizedSystemProxyExceptionValues(persistedSystemProxyExceptions)

        self.startConfigDirectoryMonitoringIfNeeded()
        self.updateNetworkReachabilityMonitoringState()
        self.refreshMenuBarDisplaySnapshotIfNeeded()
        guard self.restoringLocalSession == nil else { return }

        self.restorePersistedSystemProxyState()
        self.startupRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshFromAPI(includeSlowCalls: true)
            guard !Task.isCancelled, !self.showsDashboard else { return }
            await self.applyPendingAppLaunchSettingsOverlayIfNeeded()
            guard !Task.isCancelled, !self.showsDashboard else { return }
            self.seedCoreFeatureRecoveryFromPersistedQuitState()
            if self.hasSystemProxyOpenIntent {
                await self.refreshSystemProxyHelperStatus()
                await self.refreshSystemProxyStatus()
                // The OS proxy is off after Stop; refreshSystemProxyStatus would flip
                // the switch back to off. Re-apply the user's intent before restoring.
                self.restorePersistedSystemProxyState()
                await self.ensureSystemProxyConsistencyOnFirstLaunchIfNeeded()
                await self.restoreCoreFeaturesAfterStartupIfNeeded()
            } else {
                self.resetSystemProxyObservedState()
                self.didCheckSystemProxyConsistencyOnLaunch = true
            }
        }

        if self.autoStartCore, !self.shouldDeferAutoStartForMissingManagedCore() {
            self.autoStartTask = Task { [weak self] in
                await self?.attemptAutoStartIfNeeded()
            }
        }

        self.refreshSSIDStrategyState(requestAuthorizationIfNeeded: self.ssidStrategyEnabled)
    }

    /// Restore the user's last explicit system-proxy choice on launch.
    /// The key is written only by toggleSystemProxy, so pausing (Stop) before quit
    /// does not erase it. Pending recovery makes the auto-started core re-apply the
    /// actual macOS proxy settings once it is running.
    func restorePersistedSystemProxyState() {
        guard self.defaults.bool(forKey: self.systemProxyEnabledPersistedKey) else { return }
        self.isSystemProxyEnabled = true
        if self.pendingCoreFeatureRecoveryState == nil {
            self.pendingCoreFeatureRecoveryState = CoreFeatureRecoveryState(
                systemProxyEnabled: true,
                tunEnabled: false)
        }
    }
}

extension AppViewModel {
    static func resolveBundledMihomoCoreFlag() -> Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "ClashBarBundlesMihomoCore") else {
            return true
        }

        if let number = value as? NSNumber {
            return number.boolValue
        }
        if let string = value as? String {
            return NSString(string: string).boolValue
        }
        return true
    }

    func hasInstalledManagedMihomoCore() -> Bool {
        FileManager.default.fileExists(atPath: workingDirectoryManager.managedMihomoBinaryURL.path)
    }

    func shouldDeferAutoStartForMissingManagedCore() -> Bool {
        !bundlesMihomoCore && !self.hasInstalledManagedMihomoCore()
    }

    func coreErrorMessage(_ error: Error) -> String {
        if let binaryResolutionError = error as? MihomoBinaryResolutionError {
            switch binaryResolutionError {
            case let .binaryNotFound(expectedDirectory):
                return tr("app.core.error.binary_not_found", expectedDirectory)
            }
        }

        return error.localizedDescription
    }
}
