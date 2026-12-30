import XCTest
@testable import SyncCore

final class UpdatePolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let automatic = UpdatePolicy(downloads: true, idleRestart: true)
    private let safe = UpdatePolicy.Activity(occupied: false, screenUnlocked: true,
                                             vaultLocked: true, inBackground: true)

    func testOfficialChannelAndDefaultPreferences() {
        XCTAssertEqual(UpdatePolicy.feed.absoluteString,
                       "https://github.com/cyruss648/twinsync/releases/latest/download/appcast.xml")
        let policy = UpdatePolicy()
        XCTAssertTrue(policy.checks)
        XCTAssertFalse(policy.downloads)
        XCTAssertFalse(policy.idleRestart)
        XCTAssertFalse(policy.canChangeIdle)
        XCTAssertEqual(policy.minutes, 30)
    }

    func testIntervalsValidateAndFallBackToThirtyMinutes() {
        XCTAssertEqual(UpdatePolicy.intervals, [5, 10, 30, 60, 360, 1440])
        for value in UpdatePolicy.intervals {
            XCTAssertEqual(UpdatePolicy(seconds: Double(value * 60)).minutes, value)
        }
        for invalid: TimeInterval in [0, -60, 300.01, 750, .infinity, .nan] {
            XCTAssertEqual(UpdatePolicy(seconds: invalid).minutes, 30)
        }
    }

    func testSupplementaryWakeupOnlyForAnEarlierUserInterval() {
        for value in [5, 10, 30] {
            let policy = UpdatePolicy(seconds: Double(value * 60))
            XCTAssertEqual(policy.earlierCheck(sparkleDelay: 3490, last: now.addingTimeInterval(-110), now: now),
                           Double(value * 60 - 110))
            XCTAssertNil(policy.earlierCheck(sparkleDelay: 90, last: now, now: now))
        }
        for value in [60, 360, 1440] {
            XCTAssertNil(UpdatePolicy(seconds: Double(value * 60))
                .earlierCheck(sparkleDelay: 100_000, last: now, now: now))
        }
        XCTAssertNil(UpdatePolicy(checks: false).earlierCheck(sparkleDelay: 3600, last: now, now: now))
    }

    func testOverdueClockRollbackAndInvalidTimesDoNotSpin() {
        let policy = UpdatePolicy()
        XCTAssertEqual(policy.earlierCheck(sparkleDelay: 3600, last: nil, now: now), 1)
        XCTAssertEqual(policy.earlierCheck(sparkleDelay: 3600, last: now.addingTimeInterval(-5000), now: now), 1)
        XCTAssertEqual(policy.earlierCheck(sparkleDelay: 3600, last: now.addingTimeInterval(600), now: now), 1800)
        XCTAssertNil(policy.earlierCheck(sparkleDelay: .infinity, last: now, now: now))
        XCTAssertNil(policy.earlierCheck(sparkleDelay: -1, last: now, now: now))
    }

    func testPreferenceDependenciesRetainEarlierIdleChoice() {
        let suspended = UpdatePolicy(checks: false, downloads: true, idleRestart: true)
        XCTAssertFalse(suspended.automaticInstall)
        XCTAssertTrue(suspended.idleRestart)
        XCTAssertTrue(suspended.canChangeIdle)
        XCTAssertFalse(UpdatePolicy(downloads: false, idleRestart: true).automaticInstall)
        XCTAssertFalse(UpdatePolicy(checks: false, downloads: true).canChangeIdle)
        XCTAssertTrue(UpdatePolicy(downloads: true).canChangeIdle)
        XCTAssertTrue(automatic.automaticInstall)
    }

    func testBusyChecksCoalesceAndManualOrDisabledClearsQueue() {
        var checks = UpdatePolicy.Checks()
        for _ in 0..<5 { checks.deferCheck(enabled: true) }
        XCTAssertFalse(checks.take(enabled: true, ready: false))
        XCTAssertTrue(checks.take(enabled: true, ready: true))
        XCTAssertFalse(checks.take(enabled: true, ready: true))
        checks.deferCheck(enabled: true)
        checks.clear()
        XCTAssertFalse(checks.take(enabled: true, ready: true))
        checks.deferCheck(enabled: true)
        XCTAssertFalse(checks.take(enabled: false, ready: true))
        XCTAssertFalse(checks.pending)
        XCTAssertFalse(checks.take(enabled: true, ready: true))
    }

    func testInstallRequiresThirtyContinuousSafeSecondsAndIsSingleShot() {
        var install = UpdatePolicy.Installation()
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 50))
        install.prepare()
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 60))
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 89.99))
        XCTAssertTrue(install.requestIfIdle(policy: automatic, activity: safe, uptime: 90))
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 120))
        XCTAssertFalse(install.requestManually(activity: safe))
    }

    func testBusyLockAndForegroundResetQuietTime() {
        for state in [
            UpdatePolicy.Activity(occupied: true, screenUnlocked: true, vaultLocked: true, inBackground: true),
            .init(occupied: false, screenUnlocked: false, vaultLocked: true, inBackground: true),
            .init(occupied: false, screenUnlocked: true, vaultLocked: false, inBackground: true),
            .init(occupied: false, screenUnlocked: true, vaultLocked: true, inBackground: false)
        ] {
            var install = UpdatePolicy.Installation()
            install.prepare()
            XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 0))
            XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: state, uptime: 31))
            XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 32))
            XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 61))
            XCTAssertTrue(install.requestIfIdle(policy: automatic, activity: safe, uptime: 62))
        }
    }

    func testDisableWhileWaitingAndClockResetRequireFreshIdlePeriod() {
        var install = UpdatePolicy.Installation()
        install.prepare()
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 200))
        XCTAssertFalse(install.requestIfIdle(policy: .init(), activity: safe, uptime: 240))
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 245))
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 5))
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 34))
        XCTAssertTrue(install.requestIfIdle(policy: automatic, activity: safe, uptime: 35))
    }

    func testBriefActivityBetweenTimerTicksRestartsTheQuietPeriod() {
        var install = UpdatePolicy.Installation()
        install.prepare()
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 10))
        install.interruptQuietPeriod()
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 40))
        XCTAssertTrue(install.requestIfIdle(policy: automatic, activity: safe, uptime: 70))
    }

    func testManualInstallInForegroundStillRequiresLockedVaultAndUnlockedSession() {
        var install = UpdatePolicy.Installation()
        install.prepare()
        XCTAssertFalse(install.requestManually(activity: .init(occupied: true, screenUnlocked: true, vaultLocked: true, inBackground: false)))
        XCTAssertFalse(install.requestManually(activity: .init(occupied: false, screenUnlocked: false, vaultLocked: true, inBackground: false)))
        XCTAssertFalse(install.requestManually(activity: .init(occupied: false, screenUnlocked: true, vaultLocked: false, inBackground: false)))
        XCTAssertTrue(install.requestManually(activity: .init(occupied: false, screenUnlocked: true, vaultLocked: true, inBackground: false)))
    }

    func testAutomaticHandoffChecksForegroundAndSettingsAgain() {
        let foreground = UpdatePolicy.Activity(occupied: false, screenUnlocked: true, vaultLocked: true, inBackground: false)
        XCTAssertTrue(automatic.allowsRestart(automatic: true, activity: safe))
        XCTAssertFalse(automatic.allowsRestart(automatic: true, activity: foreground))
        XCTAssertFalse(UpdatePolicy().allowsRestart(automatic: true, activity: safe))
        XCTAssertTrue(UpdatePolicy().allowsRestart(automatic: false, activity: foreground))
    }
    func testRefusedQuitNeverRetriesWithoutAnotherUserDecision() {
        var install = UpdatePolicy.Installation()
        install.prepare()
        XCTAssertTrue(install.requestManually(activity: safe))
        install.pause()
        XCTAssertEqual(install.phase, .paused)
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 0))
        XCTAssertFalse(install.requestIfIdle(policy: automatic, activity: safe, uptime: 3600))
        XCTAssertTrue(install.requestManually(activity: safe))
        XCTAssertFalse(install.requestManually(activity: safe))
    }
}
