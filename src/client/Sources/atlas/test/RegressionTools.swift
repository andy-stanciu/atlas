import Foundation

/// The regression suite runs against the real tool definitions, read straight
/// from the tool server's tools.json so the two can never drift. Tool
/// execution is faked by RegressionToolServer.
enum RegressionTools {
    static let toolsJSONURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // test
        .deletingLastPathComponent()  // atlas
        .deletingLastPathComponent()  // Sources
        .deletingLastPathComponent()  // client
        .deletingLastPathComponent()  // src
        .appendingPathComponent("tool-server")
        .appendingPathComponent("tools.json")

    static func load() throws -> [ToolDefinition] {
        let data = try Data(contentsOf: toolsJSONURL)
        return try JSONDecoder().decode([ToolDefinition].self, from: data)
    }
}
