import Testing
@testable import PeekabooAutomationKit

struct RemoteCanvasApplicationsTests {
    @Test
    func `the Windows App is a remote canvas and TextEdit is not`() {
        #expect(RemoteCanvasApplications.contains(bundleIdentifier: "com.microsoft.rdc.macos", environment: [:]))
        #expect(!RemoteCanvasApplications.contains(bundleIdentifier: "com.apple.TextEdit", environment: [:]))
        #expect(!RemoteCanvasApplications.contains(bundleIdentifier: nil, environment: [:]))
    }

    @Test
    func `the environment adds remote canvas bundle IDs`() {
        let environment = ["PEEKABOO_REMOTE_CANVAS_BUNDLE_IDS": " com.example.VNC , org.other.viewer "]
        #expect(RemoteCanvasApplications.contains(bundleIdentifier: "com.example.vnc", environment: environment))
        #expect(RemoteCanvasApplications.contains(bundleIdentifier: "org.other.viewer", environment: environment))
        #expect(RemoteCanvasApplications.contains(
            bundleIdentifier: "com.microsoft.rdc.macos",
            environment: environment))
    }

    @Test
    func `modifier keys are real key events in every app unless switched off`() {
        #expect(ModifierKeyDeliveryMode.resolve(environment: [:]) == .keys)
        #expect(ModifierKeyDeliveryMode.resolve(environment: ["PEEKABOO_MODIFIER_KEY_MODE": "keys"]) == .keys)
        #expect(ModifierKeyDeliveryMode.resolve(environment: ["PEEKABOO_MODIFIER_KEY_MODE": "flags"]) == .flags)
    }

    @Test
    func `modifier key step delay is short locally and longer for remote canvases`() {
        #expect(ModifierKeyDeliveryMode.stepDelayNanoseconds(
            bundleIdentifier: "com.apple.TextEdit", environment: [:]) == 5_000_000)
        #expect(ModifierKeyDeliveryMode.stepDelayNanoseconds(
            bundleIdentifier: "com.microsoft.rdc.macos", environment: [:]) == 15_000_000)
        #expect(ModifierKeyDeliveryMode.stepDelayNanoseconds(
            bundleIdentifier: "com.apple.TextEdit",
            environment: ["PEEKABOO_MODIFIER_KEY_STEP_DELAY_MS": "40"]) == 40_000_000)
        #expect(ModifierKeyDeliveryMode.stepDelayNanoseconds(
            bundleIdentifier: "com.microsoft.rdc.macos",
            environment: ["PEEKABOO_MODIFIER_KEY_STEP_DELAY_MS": "nope"]) == 15_000_000)
    }
}
