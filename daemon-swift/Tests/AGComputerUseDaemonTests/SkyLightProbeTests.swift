import Foundation
import Testing
@testable import AGComputerUseCore

@Suite("SkyLight & HIServices Dynamic Symbol Probe Tests")
struct SkyLightProbeTests {
    @Test("Probes SkyLight.framework and HIServices.framework cleanly on macOS 27.x")
    func verifySkyLightCapabilities() {
        let caps = SkyLightBridge.shared.capabilities
        #expect(caps.skyLightLoaded == true)
        #expect(caps.hiServicesLoaded == true)
        #expect(caps.hasGetProcessForPID == true)
        #expect(caps.hasAXUIElementGetWindow == true)
        #expect(caps.hasSLSMainConnectionID == true)
        #expect(caps.hasSLPSPostEventRecordTo == true)
        #expect(caps.hasSLEventPostToPid == true)
        #expect(caps.tier2FocusWithoutRaiseAvailable == true)
    }
}
