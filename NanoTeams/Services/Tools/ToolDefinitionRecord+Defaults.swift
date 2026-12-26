import Foundation

nonisolated extension ToolDefinitionRecord {

    /// Connects `DefaultToolSchemasProvider` to `ToolHandlerRegistry.allSchemas`.
    /// Called once from the app and test composition roots (`NanoTeamsApp.init()` and
    /// `TestBundlePrincipal.init()`) so `Domain/` and `Storage/` never reference
    /// `Services/Tools/ToolHandlerRegistry`.
    static func registerDefaultSchemas() {
        DefaultToolSchemasProvider.register { ToolHandlerRegistry.allSchemas }
    }
}
