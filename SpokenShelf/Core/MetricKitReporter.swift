import Foundation
import MetricKit
import ShelfCore
import ShelfPhoneCore

/// Feeds MetricKit's daily summaries into `DiagnosticsLog` for the
/// diagnostics export. MetricKit does not exist on watchOS, so this stays
/// with the iPhone app.
final class MetricKitReporter: NSObject, MXMetricManagerSubscriber, Sendable {
    static let shared = MetricKitReporter()

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        let lines = payloads.map { payload -> String in
            var parts = ["Metrics \(payload.timeStampBegin.formatted(.iso8601))–\(payload.timeStampEnd.formatted(.iso8601))"]
            if let launch = payload.applicationLaunchMetrics {
                parts.append(Self.summarize("launch", histogram: launch.histogrammedTimeToFirstDraw))
            }
            if let hangs = payload.applicationResponsivenessMetrics {
                parts.append(Self.summarize("hang", histogram: hangs.histogrammedApplicationHangTime))
            }
            return parts.joined(separator: "; ")
        }
        DiagnosticsLog.shared.recordMetrics(lines)
    }

    private static func summarize(_ label: String, histogram: MXHistogram<UnitDuration>) -> String {
        var samples = 0
        var maxMs = 0.0
        for case let bucket as MXHistogramBucket<UnitDuration> in histogram.bucketEnumerator {
            samples += bucket.bucketCount
            if bucket.bucketCount > 0 {
                maxMs = max(maxMs, bucket.bucketEnd.converted(to: .milliseconds).value)
            }
        }
        return "\(label): \(samples) (up to \(Int(maxMs.rounded())) ms)"
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let lines = payloads.map { payload in
            "Diagnostics: \(payload.hangDiagnostics?.count ?? 0) hangs, \(payload.crashDiagnostics?.count ?? 0) crashes"
        }
        DiagnosticsLog.shared.recordMetrics(lines)
    }
}
