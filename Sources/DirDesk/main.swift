import AppKit

enum ProjectTrial {
    // Isolated acceptance builds can run while the interactive trial is open.
    #if DEBUG || WUMI_ACCEPTANCE
    static let checking = Bundle.main.bundleIdentifier == "com.kbwumin13.dirdesk.r2trial.checks"
    #else
    static let checking = false
    #endif
    static let enabled = checking || Bundle.main.bundleIdentifier == "com.kbwumin13.dirdesk.r2trial"
}

if ProjectTrial.enabled {
    let root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent(ProjectTrial.checking ? "Wumi-R2-Checks" : "Wumi-R2-Trial")
    UserDefaults.standard.set(root.path,forKey:"DirDeskApplicationSupport")
    UserDefaults.standard.register(defaults:["WumiActivityEnabled":true])
}

let application = DirDeskApplication.shared
let appDelegate = MainActor.assumeIsolated { AppDelegate() }
application.delegate = appDelegate
MainActor.assumeIsolated { DebugSnapshot.installIfRequested() }
application.run()
