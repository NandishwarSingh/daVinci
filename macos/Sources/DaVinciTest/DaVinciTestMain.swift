import AppKit
import BrowserPane
import CDavinci
import DaVinciKit
import Darwin
import Foundation

@main
struct DaVinciTestMain {
    @MainActor
    static func main() async {
        if CommandLine.arguments.contains("--live-glass-worker") {
            exit(Int32(LiveGlassChecks.runWorker(arguments: CommandLine.arguments)))
        }
        if CommandLine.arguments.contains("--live-glass") {
            exit(Int32(LiveGlassChecks.run(arguments: CommandLine.arguments)))
        }

        // AppKit needs the shared application before menus and windows exist.
        _ = NSApplication.shared

        if CommandLine.arguments.contains("--settings-shots") {
            exit(Int32(SettingsShots.run(arguments: CommandLine.arguments)))
        }

        // The opt-in live stress runs only its own checks, so unrelated
        // window-server work cannot make a ten-minute stream sample noisy.
        if ProcessInfo.processInfo.environment["DAVINCI_ONLY_STRESS"] == "1" {
            var stressFailures = 0
            StreamStallChecks.run { name, condition in
                print(condition ? "ok: \(name)" : "FAIL: \(name)")
                if !condition { stressFailures += 1 }
            }
            print(stressFailures == 0 ? "all stream checks passed" : "\(stressFailures) stream check(s) failed")
            exit(stressFailures == 0 ? 0 : 1)
        }

        // `DAVINCI_ONLY_POINTER=1` runs only the pointer checks.
        if ProcessInfo.processInfo.environment["DAVINCI_ONLY_POINTER"] == "1" {
            var pointerFailures = 0
            PointerChecks.run { name, condition in
                print(condition ? "ok: \(name)" : "FAIL: \(name)")
                if !condition { pointerFailures += 1 }
            }
            print(pointerFailures == 0 ? "all pointer checks passed" : "\(pointerFailures) pointer check(s) failed")
            exit(pointerFailures == 0 ? 0 : 1)
        }

        // `DAVINCI_ONLY_PARITY=1` runs only the P19.9 parity gate.
        if ProcessInfo.processInfo.environment["DAVINCI_ONLY_PARITY"] == "1" {
            var parityFailures = 0
            AgentParityChecks.run { name, condition in
                print(condition ? "ok: \(name)" : "FAIL: \(name)")
                if !condition { parityFailures += 1 }
            }
            print(parityFailures == 0 ? "all parity checks passed" : "\(parityFailures) parity check(s) failed")
            exit(parityFailures == 0 ? 0 : 1)
        }

        // `--design` renders the chrome offscreen and checks its pixels only.
        if CommandLine.arguments.contains("--design") {
            var failures = DesignRenderChecks.run(arguments: CommandLine.arguments)
            failures += LiveGlassChecks.run(arguments: CommandLine.arguments)
            print(failures == 0 ? "all design render checks passed" : "\(failures) design render check(s) failed")
            exit(failures == 0 ? 0 : 1)
        }

        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            if condition {
                print("ok: \(name)")
            } else {
                print("FAIL: \(name)")
                failures += 1
            }
        }

        guard let raw = davinci_client_version() else {
            print("FAIL: davinci_client_version() returned NULL")
            exit(1)
        }
        let version = String(cString: raw)
        check("Zig version is non-empty", !version.isEmpty)
        check(
            "Zig version is dotted numbers",
            version.split(separator: ".").count >= 2
                && version.allSatisfy { $0.isNumber || $0 == "." }
        )

        // The third assertion site for the C ABI layout (C, Zig and Swift).
        check("ABI cell is 16 bytes", MemoryLayout<davinci_cell>.size == 16)
        check("ABI cell text is first", MemoryLayout<davinci_cell>.offset(of: \.text) == 0)
        check("ABI cell flags are last", MemoryLayout<davinci_cell>.offset(of: \.flags) == 15)
        check("ABI row id is 16 bytes", MemoryLayout<davinci_row_id>.size == 16)
        check("ABI frame size is first", MemoryLayout<davinci_frame>.offset(of: \.size) == 0)
        check("ABI frame sequence offset", MemoryLayout<davinci_frame>.offset(of: \.sequence) == 64)
        check("ABI frame cells offset", MemoryLayout<davinci_frame>.offset(of: \.cells) == 88)
        check("ABI frame is 160 bytes", MemoryLayout<davinci_frame>.size == 160)
        check("ABI view size is 16 bytes", MemoryLayout<davinci_view_size>.size == 16)
        check("ABI remote diagnostic is 24 bytes", MemoryLayout<davinci_remote_diagnostic>.size == 24)
        check("ABI remote diagnostic size offset", MemoryLayout<davinci_remote_diagnostic>.offset(of: \.size) == 0)
        check("ABI remote diagnostic kind offset", MemoryLayout<davinci_remote_diagnostic>.offset(of: \.kind) == 8)
        check("ABI remote diagnostic reserved offset", MemoryLayout<davinci_remote_diagnostic>.offset(of: \.reserved) == 12)
        check("ABI remote diagnostic text_len offset", MemoryLayout<davinci_remote_diagnostic>.offset(of: \.text_len) == 16)
        check("ABI remote diagnostic none is 0", DAVINCI_REMOTE_DIAGNOSTIC_NONE.rawValue == 0)
        check("ABI remote diagnostic stderr is 1", DAVINCI_REMOTE_DIAGNOSTIC_STDERR.rawValue == 1)
        check("ABI remote diagnostic host key changed is 2", DAVINCI_REMOTE_DIAGNOSTIC_HOST_KEY_CHANGED.rawValue == 2)
        check("ABI remote diagnostic host key unknown is 3", DAVINCI_REMOTE_DIAGNOSTIC_HOST_KEY_UNKNOWN.rawValue == 3)
        check("ABI remote diagnostic auth failed is 4", DAVINCI_REMOTE_DIAGNOSTIC_AUTHENTICATION_FAILED.rawValue == 4)

        let window = AppWindow.make(version: version)
        check("window title is empty until a session names it", window.title.isEmpty)
        check("window is resizable", window.styleMask.contains(.resizable))

        AccessibilityChecks.run(check)
        ConfigChecks.run(check)
        TextThicknessChecks.run(check)
        PaneProgramChecks.run(check)
        PaneHeaderChecks.run(check)
        ThemeChecks.run(check)
        ThemeGalleryChecks.run(check)
        ThemeSyncChecks.run(check)
        InteractionChecks.run(check)
        await NotificationChecks.run(check)
        FailureChecks.run(check)
        RestoreChecks.run(check)
        TabChecks.run(check)
        BrowserIsolationChecks.run(check)
        BrowserLoadingChecks.run(check)
        DragDropChecks.run(check)
        FileDropChecks.run(check)
        UndoChecks.run(check)
        DirectoryChecks.run(check)
        FindChecks.run(check)
        FinderChecks.run(check)
        RenameSheetChecks.run(check)
        BrowserPaneChecks.run(check)
        OpenHereChecks.run(check)
        FirstRunChecks.run(check)
        ChromeChecks.run(check)
        PaneSurfaceChecks.run(check)
        MotionChecks.run(check)
        AppLifecycleChecks.run(check)
        TerminalPaneChecks.run(check)
        TerminalUXChecks.run(check)
        TerminalSplitChecks.run(check)
        StreamStallChecks.run(check)
        WindowsChecks.run(check)
        MachineChecks.run(check)
        ShortcutChecks.run(check)
        MenuChecks.run(check)
        AboutChecks.run(check)
        RemoteChecks.run(check)
        ConnectionToastChecks.run(check)
        PointerChecks.run(check)
        RemoteVersionBridgeChecks.run(check)
        RemoteFileChecks.run(check)
        UpdatesChecks.run(check)
        SettingsChecks.run(check)
        AgentEndpointChecks.run(check)
        ActionCatalogChecks.run(check)
        ConfigSchemaChecks.run(check)
        AgentCommandsChecks.run(check)
        McpChecks.run(check)
        AgentsChecks.run(check)
        WorktreeReviewChecks.run(check)
        SetupChecks.run(check)
        ConsentChecks.run(check)
        FileCallChecks.run(check)
        AgentParityChecks.run(check)
        AgentExtrasChecks.run(check)
        GeneralServerDeveloperChecks.run(check)
        NotificationSettingsChecks.run(check)
        LaunchAgentChecks.run(check)
        DaemonUpdateChecks.run(check)
        RemoteInstallChecks.run(check)
        FullScreenTitlebarChecks.run(check)
        FullScreenPaneLayoutChecks.run(check)

        if failures == 0 {
            print("all app-shell tests passed")
            exit(0)
        }
        print("\(failures) app-shell test(s) failed")
        exit(1)
    }
}
