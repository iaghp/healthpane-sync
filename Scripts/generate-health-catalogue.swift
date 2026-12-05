#!/usr/bin/env swift
// Writes HealthPane's catalogue of Health data types, HealthKit's own list merged with what the
// headers can't say. Run it from the repository root whenever Apple adds types (a new Xcode):
//
//     swift Scripts/generate-health-catalogue.swift > HealthPaneKit/Sources/HealthPaneSync/HealthCatalogue.swift
//
// It reads HKTypeIdentifiers.h from the iOS SDK (or the header passed as the first argument) and
// Scripts/health-catalogue-overrides.txt. Every quantity and category type in the header must have
// a line in the overrides, so a new type stops the script until someone gives it a title and category.
// The output is plain data with no HealthKit import, so it builds on Linux.

import Foundation

struct Failure: Error, CustomStringConvertible {
    var description: String
}

/// One `HK_EXTERN ... const HK... API_AVAILABLE(ios(…))` declaration of the header.
struct Declaration {
    var identifier: String
    /// The first iOS version with the type, or `nil` when it is deprecated.
    var introduced: String?
    /// The trailing comment: "unit, aggregation" for quantity types, the value enum for category types.
    var comment: String
}

/// One catalogue entry, written out as a `HealthMetric.Entry`.
struct Entry {
    var identifier: String
    var name: String
    var kind: String
    var unit: String
    var aggregation: String
    var category: String
    var title: String
    var introduced: String
    var absentValue: Int?
}

/// HealthCategory's cases, in the order the catalogue lists them.
let categories = ["activity", "bodyMeasurements", "cycleTracking", "hearing", "heart", "medications", "mentalWellbeing",
                  "mobility", "nutrition", "respiratory", "sleep", "symptoms", "vitals", "other"]
let aggregations = ["sum", "average", "duration", "occurrences", "sleep", "workout"]
let kinds = ["quantity", "category", "workout", "workoutRoute", "medicationDose", "medication"]

/// For category value enums with a value that records the thing didn't happen, that value
/// (HKCategoryValues.h). Durations and counts leave those samples out: a symptom logged as
/// "not present" isn't a symptom, and an hour not stood isn't a stand hour.
let absentValues = [
    "HKCategoryValueAppleStandHour": 1, // idle
    "HKCategoryValueAppetiteChanges": 1, // no change
    "HKCategoryValueMenopausalState": 3, // none
    "HKCategoryValuePresence": 1, // not present
    "HKCategoryValueSeverity": 1, // not present
    "HKCategoryValueVaginalBleeding": 5, // none
]

func declarations(in header: String) throws -> [String: Declaration] {
    let pattern = #/HK_EXTERN\s+\w+\s*\*?\s*const\s+(HK\w+)\s+(API_AVAILABLE\(ios\(([\d.]+)\)|API_DEPRECATED)[^;]*;[ \t]*(?://[ \t]*(.*))?/#
    var result: [String: Declaration] = [:]
    for match in header.matches(of: pattern) {
        let identifier = String(match.1)
        result[identifier] = Declaration(identifier: identifier, introduced: match.3.map(String.init),
                                         comment: match.4.map { $0.trimmingCharacters(in: .whitespaces) } ?? "")
    }
    guard !result.isEmpty else { throw Failure(description: "found no type identifiers in the header") }
    return result
}

/// The wire name HealthKit's identifier gives: without its prefix, in lower camel case, as Swift
/// imports it ("HKQuantityTypeIdentifierVO2Max" → "vo2Max", "HKWorkoutTypeIdentifier" → "workout").
func wireName(of identifier: String) throws -> String {
    guard let match = identifier.wholeMatch(of: #/HK(\w*?)TypeIdentifier(\w*)/#) else {
        throw Failure(description: "\(identifier) doesn't look like a HealthKit type identifier")
    }
    let name = Array(match.2.isEmpty ? match.1 : match.2)
    // The leading run of capitals and digits is lowercased, except a capital that starts the next word.
    var run = name.prefix { $0.isUppercase || $0.isNumber }.count
    if run > 1, run < name.count, name[run].isLowercase { run -= 1 }
    return String(name[..<max(run, 1)]).lowercased() + String(name[max(run, 1)...])
}

func entries(header: [String: Declaration], overrides: String) throws -> (entries: [Entry], excluded: [(String, String)]) {
    var entries: [Entry] = []
    var excluded: [(String, String)] = []
    var seen: Set<String> = []
    for (number, line) in overrides.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        let line = line.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        func fail(_ problem: String) -> Failure { Failure(description: "overrides line \(number + 1): \(problem)") }
        let fields = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        let identifier = fields[0]
        guard seen.insert(identifier).inserted else { throw fail("\(identifier) is listed twice") }
        guard let declaration = header[identifier] else { throw fail("\(identifier) isn't in the header") }
        if fields.count == 2, fields[1].hasPrefix("exclude:") {
            excluded.append((identifier, fields[1].dropFirst("exclude:".count).trimmingCharacters(in: .whitespaces)))
            continue
        }
        guard fields.count >= 3 else { throw fail("expected identifier | category | title") }
        guard let introduced = declaration.introduced else { throw fail("\(identifier) is deprecated; exclude it") }
        var options: [String: String] = [:]
        for option in fields.dropFirst(3) {
            let parts = option.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw fail("expected option=value, found \(option)") }
            options[parts[0]] = parts[1]
        }

        var entry = Entry(identifier: identifier, name: try options["name"] ?? wireName(of: identifier), kind: "",
                          unit: options["unit"] ?? "", aggregation: options["aggregation"] ?? "",
                          category: fields[1], title: fields[2], introduced: introduced)
        if identifier.hasPrefix("HKQuantityTypeIdentifier") {
            // The comment reads "unit, Cumulative" or "unit, Discrete (…)".
            let parts = declaration.comment.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw fail("can't read the unit and aggregation of \(identifier)") }
            entry.kind = "quantity"
            if options["unit"] == nil { entry.unit = parts[0].trimmingCharacters(in: .whitespaces) }
            if options["aggregation"] == nil { entry.aggregation = parts[1].contains("Cumulative") ? "sum" : "average" }
        } else if identifier.hasPrefix("HKCategoryTypeIdentifier") {
            entry.kind = "category"
            entry.absentValue = absentValues[declaration.comment]
        } else {
            entry.kind = options["kind"] ?? ""
        }
        guard kinds.contains(entry.kind) else { throw fail("\(identifier) needs kind= one of \(kinds)") }
        guard categories.contains(entry.category) else { throw fail("unknown category \(entry.category)") }
        guard aggregations.contains(entry.aggregation) else { throw fail("\(identifier) needs aggregation= one of \(aggregations)") }
        entries.append(entry)
    }

    let required = header.values.filter {
        $0.identifier.hasPrefix("HKQuantityTypeIdentifier") || $0.identifier.hasPrefix("HKCategoryTypeIdentifier")
    }
    let missing = required.map(\.identifier).filter { !seen.contains($0) }.sorted()
    guard missing.isEmpty else {
        throw Failure(description: "the overrides have no line for \(missing.joined(separator: ", "))")
    }
    let names = entries.map(\.name)
    guard Set(names).count == names.count else { throw Failure(description: "two types share a wire name") }

    entries.sort {
        (categories.firstIndex(of: $0.category)!, $0.title) < (categories.firstIndex(of: $1.category)!, $1.title)
    }
    return (entries, excluded.sorted { $0.0 < $1.0 })
}

func literal(_ string: String) -> String {
    "\"" + string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

/// - Parameter sdk: the iOS SDK version the header came from, recorded so a test can tell whether
///   it is comparing against the same SDK. `nil` for a header passed on the command line.
func swiftSource(_ entries: [Entry], excluded: [(String, String)], sdk: String?) -> String {
    var out = """
        // Generated by Scripts/generate-health-catalogue.swift from HealthKit's HKTypeIdentifiers.h and
        // Scripts/health-catalogue-overrides.txt. Don't edit it by hand; see docs/health-data.md to regenerate.
        // iOS SDK: \(sdk ?? "custom header")

        extension HealthMetric {

        """
    for entry in entries {
        out += "    /// \(entry.title) (`\(entry.identifier)`).\n"
        out += "    public static let \(entry.name) = HealthMetric(rawValue: \(literal(entry.name)))\n"
    }
    out += """
        }

        extension HealthMetric.Entry {
            /// Every type this version knows, in catalogue order: by category, then by title.
            ///
            /// Left out on purpose:

        """
    for (identifier, reason) in excluded {
        out += "    /// - `\(identifier)`: \(reason).\n"
    }
    out += "    static let catalogue: [HealthMetric.Entry] = [\n"
    for entry in entries {
        let absent = entry.absentValue.map { ", absentValue: \($0)" } ?? ""
        out += "        .init(.\(entry.name), \(literal(entry.identifier)), .\(entry.kind), unit: \(literal(entry.unit)), "
        out += ".\(entry.aggregation), .\(entry.category), \(literal(entry.title)), iOS: \(literal(entry.introduced))\(absent)),\n"
    }
    out += "    ]\n}\n"
    return out
}

/// Asks `xcrun` about the iOS SDK: `--show-sdk-path` or `--show-sdk-version`.
func iOSSDK(_ question: String) throws -> String {
    let xcrun = Process()
    xcrun.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    xcrun.arguments = ["--sdk", "iphoneos", question]
    let output = Pipe()
    xcrun.standardOutput = output
    try xcrun.run()
    xcrun.waitUntilExit()
    let answer = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard xcrun.terminationStatus == 0, !answer.isEmpty else { throw Failure(description: "couldn't find the iOS SDK") }
    return answer
}

do {
    let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let customHeader = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : nil
    let headerPath = try customHeader
        ?? iOSSDK("--show-sdk-path") + "/System/Library/Frameworks/HealthKit.framework/Headers/HKTypeIdentifiers.h"
    let sdk = customHeader == nil ? try iOSSDK("--show-sdk-version") : nil
    let header = try declarations(in: String(contentsOfFile: headerPath, encoding: .utf8))
    let overrides = try String(contentsOf: scripts.appendingPathComponent("health-catalogue-overrides.txt"), encoding: .utf8)
    let (entries, excluded) = try entries(header: header, overrides: overrides)
    print(swiftSource(entries, excluded: excluded, sdk: sdk), terminator: "")
} catch {
    FileHandle.standardError.write(Data("generate-health-catalogue: \(error)\n".utf8))
    exit(1)
}
