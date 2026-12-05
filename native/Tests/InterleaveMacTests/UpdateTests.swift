import Foundation
import Testing
@testable import InterleaveMac

struct UpdateTests {
    private static let digest = String(repeating: "a", count: 64)

    @Test func stableVersionUsesNumericOrderingAndRejectsInvalidTags() throws {
        let first = try #require(StableUpdateVersion("1.9.0"))
        let second = try #require(StableUpdateVersion("1.10.0"))
        #expect(first < second)
        for invalid in ["v1.2.3", "1.2.3-rc.1", "1.2.3+build", "01.2.3", "1..3", "１.2.3", "1.2.4294967296"] {
            #expect(StableUpdateVersion(invalid) == nil)
        }
    }

    @Test func onlyAStableOfficialReleaseWithOneMatchingArchiveCanBeOffered() throws {
        let current = try #require(StableUpdateVersion("1.6.0"))
        let data = try releaseData("1.6.10")
        let lookup = try UpdateRelease.latest(after: current, data: data)
        let release = try #require(lookup)
        #expect(release.version.description == "1.6.10")
        #expect(release.sha256 == Self.digest)
        #expect(release.notesURL.absoluteString == UpdateRelease.repository + "/releases/tag/v1.6.10")
        #expect(release.downloadURL.absoluteString == UpdateRelease.repository + "/releases/download/v1.6.10/Interleave-1.6.10-macOS.zip")

        let older = try releaseData("1.5.1", archiveCount: 0)
        let olderRelease = try UpdateRelease.latest(after: current, data: older)
        #expect(olderRelease == nil)
        for invalid in [
            try releaseData("1.6.10", draft: true),
            try releaseData("1.6.10", prerelease: true),
            try releaseData("1.6.10", notesURL: "https://example.invalid/releases/tag/v1.6.10"),
        ] {
            #expect(throws: UpdateCheckError.invalidResponse) {
                try UpdateRelease.latest(after: current, data: invalid)
            }
        }
        for missing in [
            try releaseData("1.6.10", archiveCount: 0),
            try releaseData("1.6.10", archiveCount: 2),
            try releaseData("1.6.10", digest: "sha256:invalid"),
            try releaseData("1.6.10", downloadURL: "https://example.invalid/Interleave-1.6.10-macOS.zip"),
        ] {
            #expect(throws: UpdateCheckError.archiveUnavailable) {
                try UpdateRelease.latest(after: current, data: missing)
            }
        }
    }

    @MainActor @Test func automaticChecksDefaultOnAndManualChecksBypassThePreference() async throws {
        let (defaults, key) = try preferences()
        defer { defaults.removePersistentDomain(forName: key) }
        let payload = try releaseData("1.6.0")
        var clock = Date(timeIntervalSince1970: 1000)
        var requests = 0
        let model = UpdateModel(currentVersion: "1.6.0", preferences: defaults, now: { clock }) {
            requests += 1
            return payload
        }
        #expect(model.automaticallyChecks)
        model.automaticallyChecks = false
        await model.check(manual: false)
        #expect(requests == 0)
        await model.check(manual: true)
        #expect(requests == 1)
        #expect(model.status == .upToDate)
        #expect(model.lastChecked == clock)
        model.automaticallyChecks = true
        clock.addTimeInterval(24 * 60 * 60 - 1)
        await model.check(manual: false)
        #expect(requests == 1)
        clock.addTimeInterval(1)
        await model.check(manual: false)
        #expect(requests == 2)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func anEarlyTimerWakeAfterClockRollbackRearmsTheCheck() async throws {
        let (defaults, key) = try preferences()
        defer { defaults.removePersistentDomain(forName: key) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = try releaseData("1.6.0")
        let due = Date(timeIntervalSince1970: 1000 + 24 * 60 * 60)
        var clock = Date(timeIntervalSince1970: 1000)
        var requests = 0
        let waits = AsyncStream<Duration>.makeStream()
        defer { waits.continuation.finish() }
        var wakeCount = 0
        let model = UpdateModel(
            currentVersion: "1.6.0",
            preferences: defaults,
            now: { clock },
            driver: UpdateInstallDriver(directory: directory),
            sleep: { delay in
                wakeCount += 1
                waits.continuation.yield(delay)
                if wakeCount == 1 {
                    clock = due.addingTimeInterval(-120)
                } else {
                    try await Task.sleep(for: .seconds(60))
                }
            },
            fetch: {
                requests += 1
                return payload
            }
        )
        let manualResult = await model.check(manual: true)
        #expect(manualResult == .upToDate)
        clock = due.addingTimeInterval(-60)
        model.start()
        defer { model.automaticallyChecks = false }

        var iterator = waits.stream.makeAsyncIterator()
        let firstWait = await iterator.next()
        let rearmedWait = await iterator.next()
        #expect(firstWait == .seconds(60))
        #expect(rearmedWait == .seconds(120))
        #expect(requests == 1)
    }

    @MainActor @Test func retrySpacingAndLastCheckSurviveRelaunch() async throws {
        let (defaults, key) = try preferences()
        defer { defaults.removePersistentDomain(forName: key) }
        var clock = Date(timeIntervalSince1970: 1000)
        let payload = try releaseData("1.6.0")
        var requests = 0
        let fetch = {
            requests += 1
            if requests == 1 { return payload }
            throw UpdateCheckError.requestFailed
        }
        let model = UpdateModel(currentVersion: "1.6.0", preferences: defaults, now: { clock }, fetch: fetch)
        await model.check(manual: false)
        let lastSuccess = clock
        clock.addTimeInterval(5 * 60)
        await model.check(manual: true)
        #expect(requests == 2)
        #expect(model.lastChecked == lastSuccess)
        #expect(model.status == .failed(UpdateCheckError.requestFailed.localizedDescription))
        clock.addTimeInterval(14 * 60)
        let reopened = UpdateModel(currentVersion: "1.6.0", preferences: defaults, now: { clock }, fetch: fetch)
        #expect(reopened.lastChecked == lastSuccess)
        #expect(reopened.status == .failed(UpdateCheckError.requestFailed.localizedDescription))
        await reopened.check(manual: false)
        #expect(requests == 2)
        clock.addTimeInterval(60)
        await reopened.check(manual: false)
        #expect(requests == 3)
        clock.addTimeInterval(59 * 60)
        await reopened.check(manual: false)
        #expect(requests == 3)
        clock.addTimeInterval(60)
        await reopened.check(manual: false)
        #expect(requests == 4)
    }

    @MainActor @Test func laterDefersOnlyTheSameReleaseAndManualCheckCanShowItAgain() async throws {
        let (defaults, key) = try preferences()
        defer { defaults.removePersistentDomain(forName: key) }
        var clock = Date(timeIntervalSince1970: 1000)
        var payload = try releaseData("1.6.1")
        let fetch = { payload }
        let model = UpdateModel(currentVersion: "1.6.0", preferences: defaults, now: { clock }, fetch: fetch)
        await model.check(manual: true)
        #expect(model.offeredRelease?.version.description == "1.6.1")
        model.later()
        #expect(model.offeredRelease == nil)

        let reopened = UpdateModel(currentVersion: "1.6.0", preferences: defaults, now: { clock }, fetch: fetch)
        #expect(reopened.offeredRelease == nil)
        clock.addTimeInterval(5 * 60)
        reopened.offerAvailableUpdate()
        #expect(reopened.offeredRelease?.version.description == "1.6.1")
        reopened.later()
        clock.addTimeInterval(24 * 60 * 60 - 5 * 60)
        await reopened.check(manual: false)
        #expect(reopened.offeredRelease == nil)
        await reopened.check(manual: true)
        #expect(reopened.offeredRelease?.version.description == "1.6.1")
        reopened.later()
        clock.addTimeInterval(5 * 60)
        reopened.offerAvailableUpdate()
        reopened.later()
        payload = try releaseData("1.6.2")
        clock.addTimeInterval(24 * 60 * 60 - 5 * 60)
        await reopened.check(manual: false)
        #expect(reopened.offeredRelease?.version.description == "1.6.2")
    }

    @MainActor @Test func parallelChecksShareOneRequest() async throws {
        let (defaults, key) = try preferences()
        defer { defaults.removePersistentDomain(forName: key) }
        let payload = try releaseData("1.6.0")
        var requests = 0
        var release: CheckedContinuation<Data, Never>?
        let signal = AsyncStream<Void>.makeStream()
        defer { signal.continuation.finish() }
        let model = UpdateModel(currentVersion: "1.6.0", preferences: defaults) {
            requests += 1
            return await withCheckedContinuation {
                release = $0
                signal.continuation.yield(())
            }
        }
        let first = Task { await model.check(manual: true) }
        var events = signal.stream.makeAsyncIterator()
        _ = await events.next()
        let continuation = try #require(release)
        await model.check(manual: true)
        #expect(requests == 1)
        continuation.resume(returning: payload)
        await first.value
        #expect(model.status == .upToDate)
    }

    @MainActor @Test func followUpDraftsBlockInstallationUntilSavedOrCleared() {
        let drafts = WorkbenchDrafts()
        let scope = WorkbenchDrafts.Scope(project: "project", conversation: "conversation")
        let edited = FollowUpDraft(text: "Unsaved edit", savedText: "", revision: 0)
        #expect(!drafts.hasUnsavedChanges)
        drafts.update(edited, for: scope)
        #expect(drafts.hasUnsavedChanges)
        _ = drafts.begin(edited, for: scope)
        drafts.remove(scope)
        #expect(drafts.hasUnsavedChanges)
        drafts.finish(edited, saved: edited, for: scope)
        #expect(!drafts.hasUnsavedChanges)
    }

    private func releaseData(
        _ version: String,
        draft: Bool = false,
        prerelease: Bool = false,
        archiveCount: Int = 1,
        digest: String = "sha256:" + UpdateTests.digest,
        notesURL: String? = nil,
        downloadURL: String? = nil
    ) throws -> Data {
        let name = "Interleave-\(version)-macOS.zip"
        let asset = [
            "name": name,
            "state": "uploaded",
            "digest": digest,
            "browser_download_url": downloadURL ?? UpdateRelease.repository + "/releases/download/v\(version)/" + name,
        ]
        return try JSONSerialization.data(withJSONObject: [
            "draft": draft,
            "prerelease": prerelease,
            "tag_name": "v" + version,
            "html_url": notesURL ?? UpdateRelease.repository + "/releases/tag/v" + version,
            "assets": Array(repeating: asset, count: archiveCount),
        ])
    }

    private func preferences() throws -> (UserDefaults, String) {
        let suite = "InterleaveUpdateTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }
}
