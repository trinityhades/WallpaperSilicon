import Foundation

/// Valve ships SteamCMD for Intel only, so Apple silicon Macs need Apple's Rosetta to run it.
nonisolated enum Rosetta {
    /// The folder around this file exists on Macs without Rosetta, so look for the runtime itself.
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
    }

    /// Whether this Mac cannot run `tool` until Rosetta is installed.
    static func isMissing(for tool: URL, isInstalled: Bool = Rosetta.isInstalled) -> Bool {
        #if arch(arm64)
        guard !isInstalled else { return false }
        // steamcmd.sh only starts the program next to it.
        let program = tool.pathExtension == "sh" ? tool.deletingPathExtension() : tool
        // Nil for scripts, which run natively.
        guard let architectures = CFBundleCopyExecutableArchitecturesForURL(program as CFURL) as? [Int]
        else { return false }
        return architectures.contains(NSBundleExecutableArchitectureX86_64)
            && !architectures.contains(NSBundleExecutableArchitectureARM64)
        #else
        return false
        #endif
    }
}
