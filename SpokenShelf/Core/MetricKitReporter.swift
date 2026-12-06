import Foundation
import MetricKit
import ShelfCore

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
                let first = launch.histogrammedTimeToFirstDraw.bucketEnumerator.allObjects.count
                parts.append("launch histogram buckets: \(first)")
            }
            if let hangs = payload.applicationResponsivenessMetrics {
                parts.append("hang buckets: \(hangs.histogrammedApplicationHangTime.bucketEnumerator.allObjects.count)")
            }
            return parts.joined(separator: "; ")
        }
        DiagnosticsLog.shared.recordMetrics(lines)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let lines = payloads.map { payload in
            "Diagnostics: \(payload.hangDiagnostics?.count ?? 0) hangs, \(payload.crashDiagnostics?.count ?? 0) crashes"
        }
        DiagnosticsLog.shared.recordMetrics(lines)
    }
}
