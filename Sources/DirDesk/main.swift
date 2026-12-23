import AppKit

enum ProjectTrial {
    // Isolated acceptance builds can run while the interactive trial is open.
    #if DEBUG || WUMI_ACCEPTANCE
    static let checking = Bundle.main.bundleIdentifier == "com.kbwumin13.dirdesk.r2trial.checks"
    #else
    static let checking = false
    #endif
    #if DEBUG || WUMI_ACCEPTANCE
    static let phaseOne = Bundle.main.bundleIdentifier == "com.kbwumin13.dirdesk.stage1check"
    #else
    static let phaseOne = false
    #endif
    static let enabled = phaseOne || checking || Bundle.main.bundleIdentifier == "com.kbwumin13.dirdesk.r2trial"
}

#if DEBUG || WUMI_ACCEPTANCE
if ProjectTrial.phaseOne {MainActor.assumeIsolated {PhaseOneFixture.prepare()}}
#endif
if ProjectTrial.enabled && !ProjectTrial.phaseOne {
    let root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent(ProjectTrial.checking ? "Wumi-R2-Checks" : "Wumi-R2-Trial")
    UserDefaults.standard.set(root.path,forKey:"DirDeskApplicationSupport")
    UserDefaults.standard.register(defaults:["WumiActivityEnabled":true])
}

let application = DirDeskApplication.shared
let appDelegate = MainActor.assumeIsolated { AppDelegate() }
application.delegate = appDelegate
MainActor.assumeIsolated { DebugSnapshot.installIfRequested() }
application.run()
