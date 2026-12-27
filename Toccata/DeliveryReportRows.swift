import SwiftUI
import ToccataCore

struct DeliveryReportRows: View {
    let report: PlaybackDeliveryReport

    var body: some View {
        HStack {
            Label(
                report.verified ? "Delivery Verified" : "Delivery Mismatch",
                systemImage: report.verified ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(report.verified ? .green : .orange)
            Spacer()
            Text(report.actualMethod.rawValue)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }

        if let quality = report.selectedQuality {
            LabeledContent("Playback Quality", value: quality.title)
        }
        if let codec = report.sourceCodec {
            let channels = report.sourceChannels.map { " · \(AudioMetadataFormatter.channels($0))" } ?? ""
            let rate = report.sourceSampleRate.map { " · \($0) Hz" } ?? ""
            LabeledContent("Source", value: codec.uppercased() + channels + rate)
        }
        LabeledContent("Negotiated → Actual", value: "\(report.negotiatedMethod.rawValue) → \(report.actualMethod.rawValue)")

        if report.recoveryAttempts > 0 {
            LabeledContent("Stream Retries", value: String(report.recoveryAttempts))
        }

        if let format = report.decodedFormat {
            LabeledContent("Decoded Stream", value: format.humanReadable)
        }
        if let channels = report.outputChannels {
            LabeledContent("Output Channels", value: String(channels))
        }

        if let container = report.sourceContainer ?? report.deliveredContainer {
            let delivered = report.deliveredContainer ?? "—"
            LabeledContent("Container", value: String(localized: "Source: \(container.uppercased()) · Delivered: \(delivered.uppercased())"))
        }

        if let status = report.httpStatusCode {
            let rangeText = report.supportsByteRanges ? String(localized: "Ranges OK") : String(localized: "No Ranges")
            let mime = report.deliveredContentType ?? "audio/*"
            LabeledContent("HTTP Delivery", value: "HTTP \(status) · \(mime) · \(rangeText)")
        }

        if report.bytesReceivedBeforeFirstRender > 0 || report.peakBufferedBytes > 0 {
            LabeledContent(
                "Streaming Memory",
                value: "Start: \(formatBytes(report.bytesReceivedBeforeFirstRender)) · Peak: \(formatBytes(report.peakBufferedBytes))"
            )
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }
}
