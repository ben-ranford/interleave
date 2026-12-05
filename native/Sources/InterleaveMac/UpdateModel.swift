import Foundation
import SwiftUI

@MainActor
final class UpdateModel: ObservableObject {
    enum Status: Equatable {
        case ready
        case checking
        case upToDate
        case available(UpdateRelease)
        case failed(String)

        var title: String {
            switch self {
            case .ready: "Check for updates"
            case .checking: "Checking for updates…"
            case .upToDate: "You’re up to date"
            case .available(let release): "Interleave \(release.version.description) is available"
            case .failed: "Couldn’t check for updates"
            }
        }
    }

    enum InstallationRoute: Equatable {
        case checking
        case homebrew
        case download
    }

    @Published private(set) var status: Status = .ready
    @Published private(set) var lastChecked: Date?
    @Published private(set) var offeredRelease: UpdateRelease?
    @Published private(set) var route: InstallationRoute = .checking
    @Published private(set) var installError: String?
    @Published private(set) var installing = false
    @Published private(set) var installationResult: UpdateInstallResult?

    @Published var automaticallyChecks: Bool {
        didSet {
            preferences.set(automaticallyChecks, forKey: Key.automatic)
            if automaticallyChecks != oldValue { scheduleAutomaticCheck() }
        }
    }

    let currentVersion: String
    private let preferences: UserDefaults
    private let now: () -> Date
    private let fetch: () async throws -> Data
    private let sleep: (Duration) async throws -> Void
    private let driver: UpdateInstallDriver
    private var automaticCheck: Task<Void, Never>?
    private var routeCheck: Task<Void, Never>?
    private var nextAutomaticCheck: Date?
    private var failureCount: Int
    private var started = false

    init(
        currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        preferences: UserDefaults = .standard,
        now: @escaping () -> Date = { .now },
        driver: UpdateInstallDriver = UpdateInstallDriver(),
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        fetch: @escaping () async throws -> Data = UpdateReleaseRequest.data
    ) {
        self.currentVersion = currentVersion
        self.preferences = preferences
        self.now = now
        self.fetch = fetch
        self.driver = driver
        self.sleep = sleep
        automaticallyChecks = preferences.object(forKey: Key.automatic) as? Bool ?? true
        lastChecked = preferences.object(forKey: Key.lastChecked) as? Date
        nextAutomaticCheck = preferences.object(forKey: Key.nextAutomatic) as? Date
        failureCount = min(4, max(0, preferences.integer(forKey: Key.failures)))
        if let savedVersion = preferences.string(forKey: Key.availableVersion),
           let version = StableUpdateVersion(savedVersion), let current = StableUpdateVersion(currentVersion),
           version > current, let digest = preferences.string(forKey: Key.availableDigest),
           let release = UpdateRelease(version: version, sha256: digest) {
            status = .available(release)
        } else if let checkedVersion = preferences.string(forKey: Key.lastVersion),
                  let checked = StableUpdateVersion(checkedVersion), let current = StableUpdateVersion(currentVersion),
                  checked <= current {
            status = .upToDate
        }
        if failureCount > 0 { status = .failed(UpdateCheckError.requestFailed.localizedDescription) }
    }

    deinit {
        automaticCheck?.cancel()
        routeCheck?.cancel()
    }

    var isChecking: Bool { status == .checking }

    func start() {
        guard !started else { return }
        started = true
        installationResult = driver.takeResult()
        scheduleAutomaticCheck()
    }

    @discardableResult
    func check(manual: Bool) async -> Status? {
        guard !isChecking, !installing else { return nil }
        guard let current = StableUpdateVersion(currentVersion) else {
            status = .failed("Interleave couldn’t read its installed version.")
            return status
        }
        if !manual {
            guard automaticallyChecks else { return nil }
            if let nextAutomaticCheck, now() < nextAutomaticCheck {
                scheduleAutomaticCheck()
                return nil
            }
        }
        let previous = status
        status = .checking
        if manual { AccessibilityNotification.Announcement(status.title).post() }
        do {
            let data = try await fetch()
            try Task.checkCancellation()
            let release = try UpdateRelease.latest(after: current, data: data)
            let checked = now()
            lastChecked = checked
            preferences.set(checked, forKey: Key.lastChecked)
            saveSchedule(interval: 24 * 60 * 60, failures: 0, at: checked)
            storeAvailable(release)
            if let release {
                status = .available(release)
                if manual || (automaticallyChecks && installationResult == nil && !isDeferred(release)) {
                    offer(release)
                }
            } else {
                status = .upToDate
            }
        } catch {
            if Task.isCancelled {
                status = previous
                scheduleAutomaticCheck()
                return nil
            }
            let count = min(failureCount + 1, 4)
            let retryIntervals: [TimeInterval] = [15 * 60, 60 * 60, 4 * 60 * 60, 24 * 60 * 60]
            saveSchedule(interval: retryIntervals[count - 1], failures: count, at: now())
            status = .failed((error as? UpdateCheckError)?.localizedDescription ?? UpdateCheckError.requestFailed.localizedDescription)
        }
        if manual { AccessibilityNotification.Announcement(status.title).post() }
        scheduleAutomaticCheck()
        return status
    }

    func offerAvailableUpdate() {
        guard case let .available(release) = status else { return }
        offer(release)
    }

    func later() {
        guard !installing, let release = offeredRelease else { return }
        preferences.set(release.version.description, forKey: Key.deferredVersion)
        preferences.set(now().addingTimeInterval(24 * 60 * 60), forKey: Key.deferredUntil)
        routeCheck?.cancel()
        offeredRelease = nil
    }

    func install(blocker: () -> String?, quit: () -> Void) async {
        guard route == .homebrew, !installing, let release = offeredRelease else { return }
        if let problem = blocker() {
            installError = problem
            return
        }
        installing = true
        installError = nil
        var handedOff = false
        defer {
            if !handedOff {
                installing = false
                scheduleAutomaticCheck()
            }
        }
        do {
            let update = try await driver.prepare(
                currentVersion: currentVersion, version: release.version.description, sha256: release.sha256
            )
            if Task.isCancelled {
                driver.discard(update)
                return
            }
            if let problem = blocker() {
                driver.discard(update)
                installError = problem
                return
            }
            do {
                try driver.start(update)
            } catch {
                driver.discard(update)
                throw error
            }
            handedOff = true
            quit()
        } catch {
            installError = error.localizedDescription
        }
    }

    func dismissInstallationResult() {
        installationResult = nil
    }

    private func offer(_ release: UpdateRelease) {
        routeCheck?.cancel()
        route = .checking
        installError = nil
        offeredRelease = release
        let driver = driver
        let currentVersion = currentVersion
        routeCheck = Task { [weak self] in
            let managed = await driver.isManagedInstallation(currentVersion: currentVersion)
            guard !Task.isCancelled, let self, offeredRelease == release else { return }
            route = managed ? .homebrew : .download
        }
    }

    private func isDeferred(_ release: UpdateRelease) -> Bool {
        preferences.string(forKey: Key.deferredVersion) == release.version.description
            && (preferences.object(forKey: Key.deferredUntil) as? Date ?? .distantPast) > now()
    }

    private func saveSchedule(interval: TimeInterval, failures: Int, at date: Date) {
        failureCount = failures
        nextAutomaticCheck = date.addingTimeInterval(interval)
        preferences.set(nextAutomaticCheck, forKey: Key.nextAutomatic)
        preferences.set(failureCount, forKey: Key.failures)
    }

    private func storeAvailable(_ release: UpdateRelease?) {
        preferences.set(release?.version.description, forKey: Key.availableVersion)
        preferences.set(release?.sha256, forKey: Key.availableDigest)
        preferences.set(release?.version.description ?? currentVersion, forKey: Key.lastVersion)
    }

    private func scheduleAutomaticCheck() {
        automaticCheck?.cancel()
        guard started, automaticallyChecks, StableUpdateVersion(currentVersion) != nil else { return }
        let remaining = nextAutomaticCheck?.timeIntervalSince(now()) ?? 0
        // Recheck the wall clock periodically, even if the stored deadline is far away.
        let delay = Duration.seconds(min(60 * 60, max(0, remaining)))
        automaticCheck = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            await check(manual: false)
        }
    }

    private enum Key {
        static let automatic = "Updates.CheckAutomatically"
        static let lastChecked = "Updates.LastChecked"
        static let lastVersion = "Updates.LastVersion"
        static let nextAutomatic = "Updates.NextCheck"
        static let failures = "Updates.CheckFailures"
        static let availableVersion = "Updates.AvailableVersion"
        static let availableDigest = "Updates.AvailableDigest"
        static let deferredVersion = "Updates.DeferredVersion"
        static let deferredUntil = "Updates.DeferredUntil"
    }
}
