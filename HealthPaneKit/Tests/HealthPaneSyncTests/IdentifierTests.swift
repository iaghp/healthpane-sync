import Foundation
import Testing

/// Every bundle ID, the iCloud container and the background task IDs start with one build setting,
/// `BUNDLE_ID_PREFIX` in project.yml, so whoever builds the apps sets it once. An identifier spelled out in code
/// would keep the prefix of whoever wrote it, and stop matching the app's own once the setting changes.
@Test func noIdentifierIsSpelledOutWithAPrefix() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let spelledOut = try Regex(#"[a-z]{2,}\.[A-Za-z0-9-]+\.HealthPane\b"#)
    var files = [root.appendingPathComponent("project.yml")]
    for folder in ["Apps", "HealthPaneKit/Sources"] {
        let all = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        while let file = all?.nextObject() as? URL {
            if ["swift", "plist", "entitlements"].contains(file.pathExtension) { files.append(file) }
        }
    }
    #expect(files.count > 50, "the sources were found")
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        let found = text.firstMatch(of: spelledOut).map { String(text[$0.range]) }
        #expect(found == nil, "\(file.lastPathComponent) spells out \(found ?? "")")
    }
}
