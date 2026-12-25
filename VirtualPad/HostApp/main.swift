import AppKit
import SystemExtensions

/// Minimal host app whose only job is to activate (or deactivate) the
/// VirtualProCon2 driver extension. Run it once; the dext then stays
/// registered with the OS until deactivated.
final class ActivationDelegate: NSObject, OSSystemExtensionRequestDelegate, NSApplicationDelegate {
    static let dextIdentifier = "com.ianhandy.procon2.vpad.driver"
    private let deactivate = CommandLine.arguments.contains("--deactivate")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let request: OSSystemExtensionRequest = deactivate
            ? .deactivationRequest(forExtensionWithIdentifier: Self.dextIdentifier, queue: .main)
            : .activationRequest(forExtensionWithIdentifier: Self.dextIdentifier, queue: .main)
        request.delegate = self
        print("Submitting \(deactivate ? "deactivation" : "activation") request for \(Self.dextIdentifier)...")
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        print("Replacing existing version \(existing.bundleShortVersion) with \(ext.bundleShortVersion)")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        print("""
        ➜ macOS needs your approval:
          System Settings → Privacy & Security → scroll to the driver approval prompt → Allow
        Waiting...
        """)
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        switch result {
        case .completed:
            print("✓ Driver \(deactivate ? "deactivated" : "activated and running").")
        case .willCompleteAfterReboot:
            print("Driver will finish activating after a reboot.")
        @unknown default:
            print("Finished with unknown result \(result.rawValue)")
        }
        NSApp.terminate(nil)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        print("✗ Failed: \(error.localizedDescription)")
        print("  (Is developer mode on? sudo systemextensionsctl developer on — or copy the app to /Applications)")
        exit(1)
    }
}

let app = NSApplication.shared
let delegate = ActivationDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
