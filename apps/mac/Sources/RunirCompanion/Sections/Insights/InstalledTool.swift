import Foundation
import RunirSources

struct InstalledTool: Hashable, Sendable {
    let name: String
    let description: String

    /// Look only at user installs. A marketplace or a leftover download
    /// in a plugin cache is not evidence that a plugin is installed.
    static func inventory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [InstalledTool] {
        let files = FileManager.default
        func entries(_ directory: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                             options: .skipsHiddenFiles)) ?? []
        }
        var tools = Set<InstalledTool>()
        func add(_ name: String, _ description: String = "") {
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else { return }
            tools.insert(InstalledTool(name: name, description: String(description.prefix { !$0.isNewline })))
        }
        func plugin(_ root: URL) {
            struct Manifest: Decodable { let name: String; let description: String? }
            for path in [".claude-plugin/plugin.json", ".codex-plugin/plugin.json"] {
                if let manifest: Manifest = metadata(root.appending(path: path)) {
                    add(manifest.name, manifest.description ?? "")
                }
            }
        }
        for base in [".agents", ".codex", ".claude", ".pi/agent"] {
            let root = home.appending(path: base)
            for skill in entries(root.appending(path: "skills")) {
                if let header = header(skill.appending(path: "SKILL.md")) {
                    add(header["name"] ?? skill.lastPathComponent, header["description"] ?? "")
                }
            }
            for directory in ["commands", "prompts"] {
                for file in entries(root.appending(path: directory)) where file.pathExtension == "md" {
                    add(file.deletingPathExtension().lastPathComponent, header(file)?["description"] ?? "")
                }
            }
            for directory in ["tools", "extensions"] {
                for file in entries(root.appending(path: directory)) {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                          ["ts", "js", "mjs"].contains(file.pathExtension) || files.isExecutableFile(atPath: file.path)
                    else { continue }
                    add(file.deletingPathExtension().lastPathComponent)
                }
            }
            for directory in entries(root.appending(path: "plugins")) where directory.lastPathComponent != "cache" {
                plugin(directory)
            }
        }
        struct Install: Decodable { let installPath: String; let scope: String }
        struct Registry: Decodable { let plugins: [String: [Install]] }
        let root = home.appending(path: ".claude/plugins")
        if let registry: Registry = metadata(root.appending(path: "installed_plugins.json")) {
            for install in registry.plugins.values.joined() where install.scope == "user" {
                let directory = URL(fileURLWithPath: install.installPath).standardizedFileURL
                if directory.path.hasPrefix(root.path + "/") { plugin(directory) }
            }
        }
        return tools.sorted { ($0.name, $0.description) < ($1.name, $1.description) }
    }

    private static func metadata<T: Decodable>(_ url: URL) -> T? {
        guard let file = try? ReadOnlyFile(path: url.path), let size = try? file.size(),
              size <= 1 << 20, let data = try? file.bytes(at: 0, count: Int(size)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // Only plain, top-level one-line fields in Markdown front matter.
    private static func header(_ url: URL) -> [String: String]? {
        guard let file = try? ReadOnlyFile(path: url.path), let data = try? file.bytes(at: 0, count: 8192) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---" else { return [:] }
        var result: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "---" { return result }
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0] == "name" || parts[0] == "description" else { continue }
            result[String(parts[0])] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
        }
        return [:]
    }
}
