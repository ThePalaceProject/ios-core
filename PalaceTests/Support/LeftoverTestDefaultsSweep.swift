import Foundation

/// Deletes the preference files that tests leave on the simulator.
///
/// `removePersistentDomain(forName:)` empties a suite but keeps its file, so every run adds
/// one empty file for each throwaway suite. Only a file that holds no value and has a UUID in
/// its name is deleted: the app and the system use fixed names.
enum LeftoverTestDefaultsSweep {

    /// Where this process keeps its preference files.
    static var preferencesDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    /// Returns the number of files deleted.
    @discardableResult
    static func run(in directory: URL = preferencesDirectory) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { isLeftover($0) && (try? FileManager.default.removeItem(at: $0)) != nil }.count
    }

    private static func isLeftover(_ file: URL) -> Bool {
        guard file.pathExtension == "plist",
              file.lastPathComponent.range(of: uuidPattern, options: .regularExpression) != nil,
              let data = try? Data(contentsOf: file),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return values.isEmpty
    }

    private static let uuidPattern = "[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}"
}
