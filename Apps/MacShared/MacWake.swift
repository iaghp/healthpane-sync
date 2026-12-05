import AppKit
import Foundation
import HealthPaneSync

extension MacModel {
    func wakePhoneWhenActivated() {
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.wakePhone()
                self?.checkRelayNow()
            }
        }
        // Re-check immediately after sleep since the polling backoff may have grown to 15 minutes.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkRelayNow() }
        }
    }

    func wakePhone() {
        guard !isDemo, isPaired else { return }
        for path in WakePath.allCases where !wakePathsOff.contains(path) && !wakesInFlight.contains(path)
            && (path != .relay || relayURL != nil) && WakeAttempt.isDue(after: wakeAttempts[path]) {
            wakesInFlight.insert(path)
            Task {
                wakeAttempts[path] = WakeAttempt(outcome: await attemptWake(through: path))
                wakesInFlight.remove(path)
            }
        }
    }

    private func attemptWake(through path: WakePath) async -> WakeAttempt.Outcome {
        do {
            switch path {
            case .iCloud:
                try await CloudKitWake.wake()
            case .relay:
                // At launch the relay may not have connected yet: the account in the Keychain will do.
                guard let account = try relayAccount ?? storedRelayAccount() else {
                    return .unavailable("Not connected to your relay yet.")
                }
                try await account.transport.wakePhones()
            }
            return .sent
        } catch let error as CloudKitWake.Unavailable {
            return .unavailable(error.reason)
        } catch RelayTransport.Failure.pushNotConfigured {
            return .unavailable("Your relay has no Apple push key, so it can't wake your iPhone.")
        } catch RelayTransport.Failure.refused(status: 429, _) {
            return .skipped
        } catch RelayTransport.Failure.refused(status: 409, _) {
            return .unavailable("Your iPhone hasn't signed up for wake-ups with the relay yet. Open HealthPane on it once.")
        } catch RelayTransport.Failure.refused(status: 502, let message) {
            return .failed(message)
        } catch RelayTransport.Failure.notAllowed {
            return .failed("the relay refused this Mac")
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
