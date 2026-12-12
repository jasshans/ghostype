import Foundation
import XCTest
@testable import Ghostype

/// Locks the developer-diagnostics gate and the logging verbosity floor: the launch-argument
/// contract, the documented `GHOSTYPE_LOG_LEVEL` precedence, and the swift-log-to-OSLog bridge.
///
/// Environment-variable tests mutate the process environment through `setenv`/`unsetenv` and
/// restore the prior value before returning; XCTest runs the methods in this bundle serially, so
/// no other test can observe the temporary value.
final class GhostypeDebugOptionsTests: XCTestCase {
    private static let levelKey = "GHOSTYPE_LOG_LEVEL"

    /// Runs `body` with the environment variable forced to `value` (or removed when nil), then
    /// restores whatever was there before, even if `body` throws or skips.
    private func withEnvironmentValue(
        _ key: String,
        _ value: String?,
        perform body: () throws -> Void
    ) rethrows {
        let previous = ProcessInfo.processInfo.environment[key]
        if let value {
            setenv(key, value, 1)
        } else {
            unsetenv(key)
        }
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }
        try body()
    }

    // MARK: - Debug gate

    func test_launchArgument_matchesDocumentedFlag() {
        XCTAssertEqual(GhostypeDebugOptions.launchArgument, "-ghostype-debug")
    }

    func test_areOverlaysAvailable_isCompiledInOnlyForDebugBuilds() {
        // The test bundle is compiled in the same configuration as its host app.
        #if DEBUG
        XCTAssertTrue(GhostypeDebugOptions.areOverlaysAvailable)
        #else
        XCTAssertFalse(GhostypeDebugOptions.areOverlaysAvailable)
        #endif
    }

    func test_log_staysQuietWhenDebugModeIsOff() throws {
        try XCTSkipIf(GhostypeDebugOptions.isEnabled, "Runner was launched with -ghostype-debug")

        // The guard is the privacy gate: without the explicit launch argument this must be a
        // no-op rather than writing diagnostics anywhere.
        GhostypeDebugOptions.log("coverage probe, should never be emitted")
    }

    // MARK: - Verbosity floor precedence

    func test_minimumLogLevel_honorsEveryRecognizedOverrideCaseInsensitively() {
        let cases: [(raw: String, expected: String)] = [
            ("trace", "trace"),
            ("debug", "debug"),
            ("info", "info"),
            ("notice", "notice"),
            ("warning", "warning"),
            ("error", "error"),
            ("critical", "critical"),
            ("WARNING", "warning"),
            ("Debug", "debug")
        ]
        for testCase in cases {
            withEnvironmentValue(Self.levelKey, testCase.raw) {
                XCTAssertEqual(
                    GhostypeDebugOptions.minimumLogLevel.rawValue,
                    testCase.expected,
                    "GHOSTYPE_LOG_LEVEL=\(testCase.raw)"
                )
            }
        }
    }

    func test_minimumLogLevel_ignoresUnrecognizedOverride() {
        // A bogus override must fall back to the launch-argument default, not crash or stick.
        // Whitespace is not trimmed, so a padded value is also unrecognized.
        let fallback = GhostypeDebugOptions.isEnabled ? "trace" : "info"
        for raw in ["chatty", "", " warning", "warn"] {
            withEnvironmentValue(Self.levelKey, raw) {
                XCTAssertEqual(
                    GhostypeDebugOptions.minimumLogLevel.rawValue,
                    fallback,
                    "GHOSTYPE_LOG_LEVEL=\"\(raw)\""
                )
            }
        }
    }

    func test_minimumLogLevel_defaultsToInfo() throws {
        try withEnvironmentValue(Self.levelKey, nil) {
            try XCTSkipIf(GhostypeDebugOptions.isEnabled, "Runner was launched with -ghostype-debug")
            XCTAssertEqual(GhostypeDebugOptions.minimumLogLevel.rawValue, "info")
        }
    }

    // MARK: - Logger plumbing

    func test_llmIOLabel_isTheReservedRoutingContract() {
        // FileLogHandler routing and the jq-based debugging workflow both key off this label.
        XCTAssertEqual(GhostypeLogger.llmIOLabel, "com.jasshans.ghostype.llm-io")
    }

    func test_bootstrap_isIdempotent() {
        // The host app already bootstrapped logging at launch; repeated calls must be safe no-ops
        // (LoggingSystem traps on a second real bootstrap, so this locks the once-only guard).
        GhostypeLogger.bootstrap()
        GhostypeLogger.bootstrap()
    }

    // MARK: - OSLogHandler

    func test_osLogHandler_defaultFloorTracksGlobalConfiguration() {
        let handler = OSLogHandler(label: "com.jasshans.ghostype.test-floor")

        XCTAssertEqual(handler.logLevel.rawValue, GhostypeDebugOptions.minimumLogLevel.rawValue)
    }

    func test_osLogHandler_acceptsExplicitFloor() {
        let handler = OSLogHandler(label: "com.jasshans.ghostype.test-floor", logLevel: .critical)

        XCTAssertEqual(handler.logLevel.rawValue, "critical")
    }

    func test_osLogHandler_metadataSubscriptReadsAndWrites() {
        var handler = OSLogHandler(label: "com.jasshans.ghostype.test-metadata")

        XCTAssertNil(handler[metadataKey: "request_id"])

        handler[metadataKey: "request_id"] = .string("req_test1234")
        XCTAssertEqual(handler[metadataKey: "request_id"], .string("req_test1234"))

        handler[metadataKey: "request_id"] = nil
        XCTAssertNil(handler[metadataKey: "request_id"])
    }

    func test_loggerCopy_canLowerItsOwnFloorWithoutLeakingGlobally() {
        // Logger is a value type: a call site may locally drop the floor to trace and emit at
        // every level (exercising the full OSLog bridge switch) without mutating the shared
        // logger's configuration.
        var logger = GhostypeLogger.debug
        logger.logLevel = .trace

        logger.trace("bridge probe: trace")
        logger.debug("bridge probe: debug")
        logger.info("bridge probe: info")
        logger.notice("bridge probe: notice")
        logger.warning("bridge probe: warning")
        logger.error("bridge probe: error")
        logger.critical("bridge probe: critical")

        XCTAssertEqual(logger.logLevel.rawValue, "trace")
        XCTAssertEqual(
            GhostypeLogger.debug.logLevel.rawValue,
            GhostypeDebugOptions.minimumLogLevel.rawValue,
            "Mutating a copied logger must not change the shared instance's floor"
        )
    }
}
