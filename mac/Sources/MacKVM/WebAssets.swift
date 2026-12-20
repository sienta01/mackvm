import Foundation

/// Locates the web client and Windows launcher templates.
/// Inside MacKVM.app they live in Contents/Resources/{web,windows}; during development
/// (`swift run`) they are read straight from the repository.
enum WebAssets {
    static let webDirectory: URL? = locate("web", repoFolder: "client", marker: "index.html", env: "MACKVM_WEB_DIR")
    static let windowsDirectory: URL? = locate("windows", repoFolder: "windows", marker: "MacKVM.ps1", env: "MACKVM_WINDOWS_DIR")
    /// The native Windows app (windows-app/build.sh output), if it was built.
    static let windowsAppDirectory: URL? = locate("windows-app", repoFolder: "windows-app/dist", marker: "MacKVM-x64.exe", env: "MACKVM_WINDOWS_APP_DIR")

    private static func locate(_ resourceName: String, repoFolder: String, marker: String, env: String) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment[env] {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(resourceName))
        }
        // mac/Sources/MacKVM/WebAssets.swift -> repository root
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repoRoot.appendingPathComponent(repoFolder))
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent(marker).path) }
    }

    private static let contentTypes: [String: String] = [
        "html": "text/html; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "svg": "image/svg+xml",
        "png": "image/png",
        "json": "application/json",
        "webmanifest": "application/manifest+json",
    ]

    /// Serves files from the flat web directory only; anything with a path separator is refused.
    static func file(at path: String) -> (Data, String)? {
        guard let dir = webDirectory else { return nil }
        var name = path.removingPercentEncoding ?? path
        if name == "/" || name.isEmpty { name = "/index.html" }
        name.removeFirst()
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.hasPrefix(".") else { return nil }
        let url = dir.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let type = contentTypes[url.pathExtension.lowercased()] ?? "application/octet-stream"
        return (data, type)
    }

    /// MacKVM-x64.exe or MacKVM-arm64.exe, memory-mapped.
    static func windowsApp(_ name: String) -> Data? {
        guard ["MacKVM-x64.exe", "MacKVM-arm64.exe"].contains(name), let dir = windowsAppDirectory else { return nil }
        return try? Data(contentsOf: dir.appendingPathComponent(name), options: .mappedIfSafe)
    }

    // MARK: - Windows scripts

    private static func windowsFile(_ name: String) -> String? {
        guard let dir = windowsDirectory else { return nil }
        return try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    /// Windows scripts are served with CRLF line endings.
    static func crlf(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
    }

    /// The launcher that finds the Mac on the cable and relays it through localhost.
    static func windowsLauncher() -> Data? {
        windowsFile("MacKVM.ps1").map { Data(crlf($0).utf8) }
    }

    /// The installer with the launcher embedded, so a single download is enough.
    static func windowsInstallerText() -> String? {
        guard let installer = windowsFile("Install-MacKVM.ps1"), let launcher = windowsLauncher() else { return nil }
        return crlf(installer.replacingOccurrences(of: "{{LAUNCHER_B64}}", with: launcher.base64EncodedString()))
    }

    static func windowsInstaller() -> Data? {
        windowsInstallerText().map { Data($0.utf8) }
    }

    /// A double-clickable .cmd that runs the installer. The first line is both a batch
    /// label and the start of a PowerShell block comment, so cmd.exe runs the batch part,
    /// which hands the whole file to PowerShell, and PowerShell skips the batch part.
    static func windowsSetupCommand() -> Data? {
        guard let installer = windowsInstallerText() else { return nil }
        let header = """
        <# : MacKVM setup for Windows. Double-click this file to install MacKVM on this PC.
        @echo off
        setlocal
        set "MACKVM_SETUP_FILE=%~f0"
        powershell -NoProfile -ExecutionPolicy Bypass -Command "& ([ScriptBlock]::Create([IO.File]::ReadAllText($env:MACKVM_SETUP_FILE)))"
        echo.
        pause
        exit /b
        #>

        """
        return Data((crlf(header) + installer).utf8)
    }
}
