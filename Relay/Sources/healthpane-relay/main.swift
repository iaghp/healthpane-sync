import Foundation
import HealthPaneRelay

let environment = ProcessInfo.processInfo.environment

guard let setupToken = environment["RELAY_SETUP_TOKEN"], setupToken.count >= 16 else {
    print("Set RELAY_SETUP_TOKEN to a random secret of at least 16 characters, for example: openssl rand -base64 32")
    exit(1)
}

var configuration = RelayConfiguration(
    setupToken: setupToken,
    databasePath: environment["RELAY_DATABASE"] ?? "relay.sqlite"
)
if let host = environment["RELAY_HOST"] { configuration.host = host }
if let port = environment["RELAY_PORT"].flatMap(Int.init) { configuration.port = port }
if let days = environment["RELAY_RETENTION_DAYS"].flatMap(Int.init) { configuration.retentionDays = days }
if let days = environment["RELAY_ABSENCE_DAYS"].flatMap(Int.init) { configuration.absenceDays = days }
if let megabytes = environment["RELAY_MAX_DATASET_MB"].flatMap(Int.init), megabytes > 0 { configuration.maxDatasetBytes = megabytes * 1_000_000 }
// Standard error, because standard output is buffered when it isn't a terminal (Docker), and the relay keeps running.
func report(_ message: String) { FileHandle.standardError.write(Data("\(message)\n".utf8)) }
do {
    configuration.push = try APNsConfiguration.fromEnvironment(environment)
} catch {
    report("\(error)")
    exit(1)
}
report(configuration.push == nil ? "No Apple push key set: Macs can't wake the iPhone." : "Apple push key loaded: Macs can wake the iPhone.")

try await Relay.run(configuration)
