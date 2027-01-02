import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Native camera bridge")
struct NativeCameraBridgeTests {
    @Test("wire messages use the fixed little-endian virtio framing")
    func wireFraming() throws {
        let payload = Data([0xaa, 0xbb, 0xcc])
        let message = NativeCameraWireFormat.message(
            kind: .frame,
            sequence: 0x0102_0304,
            payload: payload
        )
        #expect(message.count == NativeCameraWireFormat.headerBytes + payload.count)
        #expect(Array(message.prefix(4)) == [0x54, 0x4f, 0x43, 0x4d])
        #expect(message[4] == NativeCameraWireFormat.version)
        #expect(message[5] == NativeCameraWireFormat.MessageKind.frame.rawValue)
        #expect(Array(message[8..<12]) == [3, 0, 0, 0])
        #expect(Array(message[12..<16]) == [4, 3, 2, 1])
        #expect(message.suffix(payload.count) == payload)
    }

    @Test("camera format is 720p NV12")
    func fixedFormat() {
        #expect(NativeCameraWireFormat.width == 1280)
        #expect(NativeCameraWireFormat.height == 720)
        #expect(NativeCameraWireFormat.framesPerSecond == 30)
        #expect(NativeCameraWireFormat.pixelFormat == "NV12")
        #expect(NativeCameraWireFormat.frameBytes == 1_382_400)
        #expect(NativeCameraWireFormat.captureSessionPreset == .hd1280x720)
        let settings = NativeCameraWireFormat.videoSettings()
        #expect(
            settings[kCVPixelBufferPixelFormatTypeKey as String] as? Int
                == Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        )
        #expect(settings[kCVPixelBufferWidthKey as String] as? Int == 1280)
        #expect(settings[kCVPixelBufferHeightKey as String] as? Int == 720)
    }

    @Test("a camera that covers 30 fps runs at exactly 30 fps")
    func exactFrameRate() {
        let duration = NativeCameraFrameRate.frameDuration(
            shortest: CMTime(value: 1_000_000, timescale: 30_000_000),
            longest: CMTime(value: 1_000_000, timescale: 15_000_000)
        )
        #expect(duration == CMTime(value: 1, timescale: 30))
    }

    @Test("a fixed rate next to 30 fps keeps the camera's own duration", arguments: [
        CMTime(value: 1_000_000, timescale: 30_000_030),
        CMTime(value: 1001, timescale: 30_000),
    ])
    func nearbyFixedFrameRate(fixed: CMTime) {
        #expect(NativeCameraFrameRate.frameDuration(shortest: fixed, longest: fixed) == fixed)
    }

    @Test("other rates are not used", arguments: [
        CMTime(value: 1, timescale: 24), CMTime(value: 1, timescale: 25), CMTime(value: 1, timescale: 60),
    ])
    func otherFrameRates(fixed: CMTime) {
        #expect(NativeCameraFrameRate.frameDuration(shortest: fixed, longest: fixed) == nil)
    }

    @Test("the mode closest to 30 fps wins, wherever the camera lists it")
    func closestFrameRate() {
        let ntsc = (mode: "29.97", frameDuration: CMTime(value: 1001, timescale: 30_000))
        let c920 = (mode: "30.00003", frameDuration: CMTime(value: 1_000_000, timescale: 30_000_030))
        let exact = (mode: "30", frameDuration: CMTime(value: 1, timescale: 30))
        let laterExact = (mode: "30 again", frameDuration: CMTime(value: 1_000_000, timescale: 30_000_000))
        #expect(NativeCameraFrameRate.closest([ntsc, c920, exact, laterExact])?.mode == "30")
        #expect(NativeCameraFrameRate.closest([exact, c920, ntsc])?.mode == "30")
        #expect(NativeCameraFrameRate.closest([ntsc, c920])?.mode == "30.00003")
        #expect(NativeCameraFrameRate.closest([ntsc])?.mode == "29.97")
        #expect(NativeCameraFrameRate.closest([(mode: String, frameDuration: CMTime)]()) == nil)
    }

    @Test("frame packets contain the wire header and only visible pixel bytes", arguments: [64, 512])
    func framePacket(rowAlignment: Int) throws {
        let width = NativeCameraWireFormat.width
        let height = NativeCameraWireFormat.height
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey as String: rowAlignment] as CFDictionary
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created
        )
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(created)
        var expected = Data([0x54, 0x4f, 0x43, 0x4d, 1, 2, 0, 0, 0, 0x18, 0x15, 0, 4, 3, 2, 1])
        do {
            try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            for plane in 0..<2 {
                let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                if rowAlignment == 512 { #expect(stride > width) }
                for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    let value = UInt8(truncatingIfNeeded: row + plane * 13)
                    memset(base + row * stride, Int32(value), width)
                    memset(base + row * stride + width, 0xee, stride - width)
                    expected.append(Data(repeating: value, count: width))
                }
            }
        }
        let packet = try NativeCameraBridge.frameMessage(from: buffer, sequence: 0x0102_0304)
        #expect(packet == expected)
    }

    @Test("active session failures reconnect the bridge")
    func sessionFailureRecovery() {
        #expect(
            NativeCameraSessionLifecycle.failureNotifications
                == [
                    AVCaptureSession.runtimeErrorNotification,
                    AVCaptureSession.didStopRunningNotification,
                ]
        )
        #expect(
            NativeCameraSessionLifecycle.shouldTerminateBridge(
                streaming: true,
                stopped: false
            )
        )
        #expect(
            !NativeCameraSessionLifecycle.shouldTerminateBridge(
                streaming: false,
                stopped: false
            )
        )
        #expect(
            !NativeCameraSessionLifecycle.shouldTerminateBridge(
                streaming: true,
                stopped: true
            )
        )
    }
}

@Suite("Camera launch policy")
struct CameraLaunchDecisionTests {
    @Test("denial keeps Omarchy launchable and gives recovery instructions")
    func deniedStillLaunches() {
        let decision = CameraLaunchDecision.make(for: .denied)
        #expect(decision.allowsLaunch)
        #expect(decision.warning?.contains("continue without the Mac camera") == true)
        #expect(decision.warning?.contains("Privacy & Security > Camera") == true)
    }

    @Test("authorization launches without a warning")
    func authorizedHasNoWarning() {
        let decision = CameraLaunchDecision.make(for: .authorized)
        #expect(decision.allowsLaunch)
        #expect(decision.warning == nil)
    }

    @Test("an unrequested camera remains optional")
    func notDeterminedStillLaunches() {
        let decision = CameraLaunchDecision.make(for: .notDetermined)
        #expect(decision.allowsLaunch)
        #expect(decision.warning?.contains("was not requested") == true)
    }
}
