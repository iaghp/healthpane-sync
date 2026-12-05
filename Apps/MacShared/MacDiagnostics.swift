import AppKit
import Foundation
import HealthPaneSync

/// Because a sync triggers a receive pass for nearly every batch, arrivals and passes are coalesced
/// into a single `MacReceive` entry and flushed after `quietPeriod` of inactivity or on app quit.
extension MacModel {
    static let quietPeriod = Duration.seconds(30)

    func updateBurst(_ change: (inout MacReceive) -> Void) {
        var current = burst ?? MacReceive()
        change(&current)
        burst = current
        burstWrite?.cancel()
        burstWrite = Task {
            try? await Task.sleep(for: Self.quietPeriod)
            guard !Task.isCancelled else { return }
            writeBurst()
        }
    }

    func writeBurst() {
        guard var current = burst else { return }
        burst = nil
        current.databaseBytes = databaseBytes()
        current.footprintBytes = ProcessDiagnostics.footprint()
        diagnostics.write(DiagnosticsEntry(event: .receive, receive: current))
    }

    func writeBurstOnQuit() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeBurst() }
        }
    }

    func databaseBytes() -> Int? {
        guard !isDemo else { return nil }
        return ["health.sqlite", "health.sqlite-wal"].reduce(0) { total, name in
            let path = Self.folder.appendingPathComponent(name).path
            return total + ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0)
        }
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DiagnosticsLog.exportName(device: "Mac")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        writeBurst()
        do {
            try diagnostics.export(to: destination)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
