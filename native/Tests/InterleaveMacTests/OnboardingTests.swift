import Testing
@testable import InterleaveMac

struct OnboardingTests {
    @Test
    func guideOpensOnceAndExplicitDemoLaunchBypassesIt() {
        #expect(GettingStartedStep.opensOnLaunch(hasFinished: false, arguments: ["InterleaveMac"]))
        #expect(!GettingStartedStep.opensOnLaunch(hasFinished: true, arguments: ["InterleaveMac"]))
        #expect(!GettingStartedStep.opensOnLaunch(hasFinished: false, arguments: ["InterleaveMac", "--demo"]))
    }

    @Test
    func guideWaitsForConnectionAndKeepsFailedWorkspacesRecoverable() {
        #expect(GettingStartedStep(phase: "idle", hasWorkspace: false) == .welcome)
        #expect(GettingStartedStep(phase: "connecting", hasWorkspace: false) == .connecting)
        #expect(GettingStartedStep(phase: "offline", hasWorkspace: false) == .recover)
        #expect(GettingStartedStep(phase: "offline", hasWorkspace: true) == .recover)
        #expect(GettingStartedStep(phase: "online", hasWorkspace: false) == .welcome)
        #expect(GettingStartedStep(phase: "online", hasWorkspace: true) == .orientation)
    }
}
