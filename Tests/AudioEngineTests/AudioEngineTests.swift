import CAtomicAudio
import CoreAudio
import Foundation
import MySoundCore
import Testing
@testable import AudioEngine

@Suite("AudioEngine & CAtomicAudio")
struct AudioEngineTests {
    // MARK: - Helpers

    private struct SendableGainState: @unchecked Sendable {
        let ptr: OpaquePointer
    }

    private func processSingleBuffer(
        state: OpaquePointer,
        input: [Float],
        channelCount: UInt32 = 2
    ) -> [Float] {
        var inSamples = input
        var outSamples = [Float](repeating: 0, count: input.count)
        let byteSize = UInt32(input.count * MemoryLayout<Float>.stride)

        let inList = AudioBufferList.allocate(maximumBuffers: 1)
        let outList = AudioBufferList.allocate(maximumBuffers: 1)
        defer {
            free(inList.unsafeMutablePointer)
            free(outList.unsafeMutablePointer)
        }

        inSamples.withUnsafeMutableBytes { inRaw in
            outSamples.withUnsafeMutableBytes { outRaw in
                inList[0] = AudioBuffer(
                    mNumberChannels: channelCount,
                    mDataByteSize: byteSize,
                    mData: inRaw.baseAddress
                )
                outList[0] = AudioBuffer(
                    mNumberChannels: channelCount,
                    mDataByteSize: byteSize,
                    mData: outRaw.baseAddress
                )
                mysound_process_audio_buffers(
                    state,
                    inList.unsafePointer,
                    outList.unsafeMutablePointer
                )
            }
        }

        return outSamples
    }

    private func nextValue<T: Sendable>(
        from iterator: inout AsyncStream<T>.AsyncIterator
    ) async -> T? {
        await iterator.next()
    }

    // MARK: - CAtomicAudio Tests

    @Test("Gain state initialization clamps out-of-range and non-finite values")
    func gainClampingAndLifecycle() throws {
        let low = try #require(mysound_gain_state_create(-0.75))
        defer { mysound_gain_state_destroy(low) }
        #expect(mysound_gain_state_get_gain(low) == 0.0)

        let high = try #require(mysound_gain_state_create(4.5))
        defer { mysound_gain_state_destroy(high) }
        #expect(mysound_gain_state_get_gain(high) == 2.0)

        let nanState = try #require(mysound_gain_state_create(.nan))
        defer { mysound_gain_state_destroy(nanState) }
        #expect(mysound_gain_state_get_gain(nanState) == 1.0)

        mysound_gain_state_set_gain(nanState, 1.65)
        #expect(abs(mysound_gain_state_get_gain(nanState) - 1.65) < 0.0001)

        mysound_gain_state_set_gain(nanState, 9.0)
        #expect(mysound_gain_state_get_gain(nanState) == 2.0)
    }

    @Test("Unity passthrough, smooth ramping, and boost clamping to [-1.0, 1.0]")
    func gainRampingUnityAndBoostClamping() throws {
        // 1. Unity passthrough
        let unityState = try #require(mysound_gain_state_create(1.0))
        defer { mysound_gain_state_destroy(unityState) }

        let input: [Float] = [0.25, -0.5, 0.75, -0.125]
        let unityOut = processSingleBuffer(state: unityState, input: input)
        for (expected, actual) in zip(input, unityOut) {
            #expect(abs(expected - actual) < 0.0001)
        }

        // 2. Smooth ramp from 0.0 -> 1.0 across a 64-sample buffer
        let rampState = try #require(mysound_gain_state_create(0.0))
        defer { mysound_gain_state_destroy(rampState) }
        mysound_gain_state_set_gain(rampState, 1.0)

        let ones = [Float](repeating: 1.0, count: 64)
        let rampedOut = processSingleBuffer(state: rampState, input: ones)
        #expect(rampedOut[0] < 0.05)
        #expect(rampedOut[31] > rampedOut[0])
        #expect(rampedOut[63] > rampedOut[31])
        #expect(abs(rampedOut[63] - 1.0) < 0.001)

        // Second buffer after ramp completes stays at unity
        let steadyOut = processSingleBuffer(state: rampState, input: ones)
        for sample in steadyOut {
            #expect(abs(sample - 1.0) < 0.0001)
        }

        // 3. Boost (2.0x) stays transparent up to knee (0.85) and soft-clips peaks into (-1.0, 1.0]
        let boostState = try #require(mysound_gain_state_create(2.0))
        defer { mysound_gain_state_destroy(boostState) }

        let boostOut = processSingleBuffer(state: boostState, input: [0.3, -0.3, 0.8, -0.8])
        #expect(abs(boostOut[0] - 0.6) < 0.0001)
        #expect(abs(boostOut[1] + 0.6) < 0.0001)
        #expect(boostOut[2] > 0.98 && boostOut[2] <= 1.0)
        #expect(boostOut[3] < -0.98 && boostOut[3] >= -1.0)
    }

    @Test("Input buffer offset skips hardware mic buffers and maps interleaved/planar layouts")
    func inputBufferOffsetAndChannelLayouts() throws {
        // 1. Combo device: buffer 0 = mic noise (ignored), buffer 1 = interleaved stereo tap audio
        let comboState = try #require(mysound_gain_state_create(0.5))
        defer { mysound_gain_state_destroy(comboState) }
        mysound_gain_state_set_input_buffer_offset(comboState, 1)
        #expect(mysound_gain_state_get_input_buffer_offset(comboState) == 1)

        var micSamples: [Float] = [0.99, -0.99, 0.99, -0.99]
        var tapSamples: [Float] = [0.4, -0.6, 0.8, -0.2] // 2 frames interleaved L/R
        var outLeft: [Float] = [0.0, 0.0]
        var outRight: [Float] = [0.0, 0.0]
        var outExtra: [Float] = [0.77, 0.88] // Must be zeroed

        let inList = AudioBufferList.allocate(maximumBuffers: 2)
        let outList = AudioBufferList.allocate(maximumBuffers: 3)
        defer {
            free(inList.unsafeMutablePointer)
            free(outList.unsafeMutablePointer)
        }

        micSamples.withUnsafeMutableBytes { micRaw in
            tapSamples.withUnsafeMutableBytes { tapRaw in
                outLeft.withUnsafeMutableBytes { leftRaw in
                    outRight.withUnsafeMutableBytes { rightRaw in
                        outExtra.withUnsafeMutableBytes { extraRaw in
                            inList[0] = AudioBuffer(
                                mNumberChannels: 1,
                                mDataByteSize: UInt32(micRaw.count),
                                mData: micRaw.baseAddress
                            )
                            inList[1] = AudioBuffer(
                                mNumberChannels: 2,
                                mDataByteSize: UInt32(tapRaw.count),
                                mData: tapRaw.baseAddress
                            )
                            outList[0] = AudioBuffer(
                                mNumberChannels: 1,
                                mDataByteSize: UInt32(leftRaw.count),
                                mData: leftRaw.baseAddress
                            )
                            outList[1] = AudioBuffer(
                                mNumberChannels: 1,
                                mDataByteSize: UInt32(rightRaw.count),
                                mData: rightRaw.baseAddress
                            )
                            outList[2] = AudioBuffer(
                                mNumberChannels: 1,
                                mDataByteSize: UInt32(extraRaw.count),
                                mData: extraRaw.baseAddress
                            )
                            mysound_process_audio_buffers(
                                comboState,
                                inList.unsafePointer,
                                outList.unsafeMutablePointer
                            )
                        }
                    }
                }
            }
        }

        // Interleaved -> Planar conversion scaled by 0.5
        #expect(abs(outLeft[0] - 0.2) < 0.0001)
        #expect(abs(outRight[0] + 0.3) < 0.0001)
        #expect(abs(outLeft[1] - 0.4) < 0.0001)
        #expect(abs(outRight[1] + 0.1) < 0.0001)
        #expect(outExtra == [0.0, 0.0])

        // 2. Planar -> Interleaved conversion
        let planarInState = try #require(mysound_gain_state_create(1.0))
        defer { mysound_gain_state_destroy(planarInState) }
        var inPlanarL: [Float] = [0.25, -0.5]
        var inPlanarR: [Float] = [-0.25, 0.75]
        var outInterleaved = [Float](repeating: 0, count: 4)

        let pInList = AudioBufferList.allocate(maximumBuffers: 2)
        let iOutList = AudioBufferList.allocate(maximumBuffers: 1)
        defer {
            free(pInList.unsafeMutablePointer)
            free(iOutList.unsafeMutablePointer)
        }

        inPlanarL.withUnsafeMutableBytes { lRaw in
            inPlanarR.withUnsafeMutableBytes { rRaw in
                outInterleaved.withUnsafeMutableBytes { outRaw in
                    pInList[0] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(lRaw.count),
                        mData: lRaw.baseAddress
                    )
                    pInList[1] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(rRaw.count),
                        mData: rRaw.baseAddress
                    )
                    iOutList[0] = AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                    mysound_process_audio_buffers(
                        planarInState,
                        pInList.unsafePointer,
                        iOutList.unsafeMutablePointer
                    )
                }
            }
        }

        #expect(abs(outInterleaved[0] - 0.25) < 0.0001)
        #expect(abs(outInterleaved[1] + 0.25) < 0.0001)
        #expect(abs(outInterleaved[2] + 0.5) < 0.0001)
        #expect(abs(outInterleaved[3] - 0.75) < 0.0001)

        // 3. Offset beyond available input buffers zeroes output safely
        mysound_gain_state_set_input_buffer_offset(planarInState, 99)
        inPlanarL.withUnsafeMutableBytes { lRaw in
            inPlanarR.withUnsafeMutableBytes { rRaw in
                outInterleaved.withUnsafeMutableBytes { outRaw in
                    pInList[0] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(lRaw.count),
                        mData: lRaw.baseAddress
                    )
                    pInList[1] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(rRaw.count),
                        mData: rRaw.baseAddress
                    )
                    iOutList[0] = AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                    mysound_process_audio_buffers(
                        planarInState,
                        pInList.unsafePointer,
                        iOutList.unsafeMutablePointer
                    )
                }
            }
        }
        #expect(outInterleaved == [0.0, 0.0, 0.0, 0.0])
    }

    @Test("Mute zeroes output buffers and unmute restores gain scaling")
    func muteZeroesOutput() throws {
        let state = try #require(mysound_gain_state_create(0.8))
        defer { mysound_gain_state_destroy(state) }

        mysound_gain_state_set_muted(state, true)
        #expect(mysound_gain_state_get_muted(state) == true)

        let signal: [Float] = [0.5, -0.5, 0.25, -0.25, 0.9, -0.9]
        // Process two buffers so ramp to 0.0 finishes and steady-state mute is verified.
        _ = processSingleBuffer(state: state, input: signal)
        let mutedOut = processSingleBuffer(state: state, input: signal)
        for sample in mutedOut {
            #expect(sample == 0.0)
        }

        mysound_gain_state_set_muted(state, false)
        #expect(mysound_gain_state_get_muted(state) == false)
        _ = processSingleBuffer(state: state, input: signal)
        let unmutedOut = processSingleBuffer(state: state, input: signal)
        for (inSample, outSample) in zip(signal, unmutedOut) {
            #expect(abs(outSample - (inSample * 0.8)) < 0.0001)
        }
    }

    @Test("Telemetry separates silent callbacks from non-zero signal buffers")
    func telemetryDetectionForSilenceVsSignal() throws {
        let state = try #require(mysound_gain_state_create(1.0))
        defer { mysound_gain_state_destroy(state) }

        let silentBuffer = [Float](repeating: 0.0, count: 128)
        for _ in 0..<45 {
            _ = processSingleBuffer(state: state, input: silentBuffer)
        }

        var callbacks: UInt64 = 0
        var nonZeroBuffers: UInt64 = 0
        mysound_gain_state_read_telemetry(state, &callbacks, &nonZeroBuffers)
        #expect(callbacks == 45)
        #expect(nonZeroBuffers == 0)

        let activeBuffer: [Float] = [0.0, 0.0, 0.15, -0.15]
        _ = processSingleBuffer(state: state, input: activeBuffer)
        _ = processSingleBuffer(state: state, input: activeBuffer)

        mysound_gain_state_read_telemetry(state, &callbacks, &nonZeroBuffers)
        #expect(callbacks == 47)
        #expect(nonZeroBuffers == 2)

        mysound_gain_state_reset_telemetry(state)
        mysound_gain_state_read_telemetry(state, &callbacks, &nonZeroBuffers)
        #expect(callbacks == 0)
        #expect(nonZeroBuffers == 0)
    }

    @Test("Concurrent writer thread updates gain/mute while RT processor runs buffers")
    func concurrentWriterAndProcessorThreadSafety() async throws {
        let statePtr = try #require(mysound_gain_state_create(1.0))
        defer { mysound_gain_state_destroy(statePtr) }
        let box = SendableGainState(ptr: statePtr)

        let iterations = 2_000
        let writerTask = Task.detached {
            for i in 0..<iterations {
                let gain = Float(i % 200) / 100.0
                mysound_gain_state_set_gain(box.ptr, gain)
                mysound_gain_state_set_muted(box.ptr, (i % 17) == 0)
            }
        }

        let processorTask = Task.detached { () -> Bool in
            let input = [Float](repeating: 0.6, count: 64)
            var inSamples = input
            var outSamples = [Float](repeating: 0, count: 64)
            let byteSize = UInt32(64 * MemoryLayout<Float>.stride)

            let inList = AudioBufferList.allocate(maximumBuffers: 1)
            let outList = AudioBufferList.allocate(maximumBuffers: 1)
            defer {
                free(inList.unsafeMutablePointer)
                free(outList.unsafeMutablePointer)
            }

            var allValid = true
            inSamples.withUnsafeMutableBytes { inRaw in
                outSamples.withUnsafeMutableBytes { outRaw in
                    inList[0] = AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: byteSize,
                        mData: inRaw.baseAddress
                    )
                    outList[0] = AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: byteSize,
                        mData: outRaw.baseAddress
                    )
                    for _ in 0..<iterations {
                        mysound_process_audio_buffers(
                            box.ptr,
                            inList.unsafePointer,
                            outList.unsafeMutablePointer
                        )
                    }
                }
            }

            for sample in outSamples {
                if !sample.isFinite || sample < -1.0 || sample > 1.0 {
                    allValid = false
                    break
                }
            }
            return allValid
        }

        await writerTask.value
        let allSamplesValid = await processorTask.value
        #expect(allSamplesValid)

        var callbacks: UInt64 = 0
        var nonZeroBuffers: UInt64 = 0
        mysound_gain_state_read_telemetry(statePtr, &callbacks, &nonZeroBuffers)
        #expect(callbacks == UInt64(iterations))
        #expect(nonZeroBuffers == UInt64(iterations))
    }

    // MARK: - MockAudioController Tests

    @Test("MockAudioController emits initial snapshot, updates volume/mute, and resets cleanly")
    func mockControllerLifecycleAndStateMutations() async throws {
        let spotify = AudioApp(
            id: "com.spotify.client",
            pid: 1001,
            processObjectIDs: [10],
            name: "Spotify",
            bundleIdentifier: "com.spotify.client",
            isRunningOutput: true
        )
        let music = AudioApp(
            id: "com.apple.Music",
            pid: 1002,
            processObjectIDs: [11],
            name: "Music",
            bundleIdentifier: "com.apple.Music",
            isRunningOutput: true
        )

        let controller = MockAudioController(initialApps: [spotify, music])
        var sub1 = controller.appUpdates().makeAsyncIterator()
        var sub2 = controller.appUpdates().makeAsyncIterator()

        let initial1 = try #require(await nextValue(from: &sub1))
        let initial2 = try #require(await nextValue(from: &sub2))
        #expect(initial1 == [spotify, music])
        #expect(initial2 == [spotify, music])

        try controller.start()
        _ = await nextValue(from: &sub1)
        _ = await nextValue(from: &sub2)

        controller.setVolume(forAppID: spotify.id, gain: 0.45)
        let afterVol1 = try #require(await nextValue(from: &sub1))
        let afterVol2 = try #require(await nextValue(from: &sub2))
        #expect(afterVol1 == afterVol2)
        let updatedSpotify = try #require(afterVol1.first { $0.id == spotify.id })
        #expect(abs(updatedSpotify.gain - 0.45) < 0.0001)
        #expect(updatedSpotify.isTapActive == true)

        // Clamping test via setVolume
        controller.setVolume(forAppID: music.id, gain: 3.0)
        let afterBoost = try #require(await nextValue(from: &sub1))
        _ = await nextValue(from: &sub2)
        let boostedMusic = try #require(afterBoost.first { $0.id == music.id })
        #expect(boostedMusic.gain == 2.0)
        #expect(boostedMusic.isTapActive == true)

        // Mute test
        controller.setMuted(forAppID: spotify.id, muted: true)
        let afterMute = try #require(await nextValue(from: &sub1))
        _ = await nextValue(from: &sub2)
        let mutedSpotify = try #require(afterMute.first { $0.id == spotify.id })
        #expect(mutedSpotify.isMuted == true)
        #expect(mutedSpotify.isTapActive == true)

        // Returning gain to 1.0 while unmuted disables tap
        controller.setMuted(forAppID: spotify.id, muted: false)
        _ = await nextValue(from: &sub1)
        _ = await nextValue(from: &sub2)
        controller.setVolume(forAppID: spotify.id, gain: 1.0)
        let afterUnity = try #require(await nextValue(from: &sub1))
        _ = await nextValue(from: &sub2)
        let unitySpotify = try #require(afterUnity.first { $0.id == spotify.id })
        #expect(unitySpotify.gain == 1.0)
        #expect(unitySpotify.isMuted == false)
        #expect(unitySpotify.isTapActive == false)

        // resetAll restores every app
        controller.resetAll()
        let afterReset = try #require(await nextValue(from: &sub1))
        _ = await nextValue(from: &sub2)
        for app in afterReset {
            #expect(app.gain == 1.0)
            #expect(app.isMuted == false)
            #expect(app.isTapActive == false)
        }

        controller.stop()
        let afterStop = try #require(await nextValue(from: &sub1))
        #expect(afterStop.allSatisfy { !$0.isTapActive })
    }

    @Test("MockAudioController simulated apps and permission status updates")
    func mockControllerSimulatedAppsAndPermissions() async throws {
        let controller = MockAudioController()
        var appIter = controller.appUpdates().makeAsyncIterator()
        var permIter = controller.permissionStatusUpdates().makeAsyncIterator()

        let defaultApps = try #require(await nextValue(from: &appIter))
        #expect(defaultApps == MockAudioController.sampleApps)
        let initialPerm = try #require(await nextValue(from: &permIter))
        #expect(initialPerm == .unknown)

        let customApp = AudioApp(
            id: "org.videolan.vlc",
            pid: 7777,
            processObjectIDs: [99],
            name: "VLC",
            bundleIdentifier: "org.videolan.vlc",
            isRunningOutput: true
        )
        controller.setSimulatedApps([customApp])
        let updatedApps = try #require(await nextValue(from: &appIter))
        #expect(updatedApps == [customApp])

        controller.setSimulatedPermissionStatus(.possiblyDenied(appName: "VLC"))
        let deniedPerm = try #require(await nextValue(from: &permIter))
        #expect(deniedPerm == .possiblyDenied(appName: "VLC"))
        let warnedApps = try #require(await nextValue(from: &appIter))
        #expect(warnedApps.first?.permissionWarning == true)

        controller.setSimulatedPermissionStatus(.granted)
        let grantedPerm = try #require(await nextValue(from: &permIter))
        #expect(grantedPerm == .granted)
        let clearedApps = try #require(await nextValue(from: &appIter))
        #expect(clearedApps.first?.permissionWarning == false)
    }

    @Test("CoreAudioError descriptions, format checks, and CoreAudioController initial stream emission")
    func coreAudioErrorAndControllerInit() async throws {
        let error = CoreAudioError.tapCreationFailed(-66748)
        #expect(error.errorDescription?.contains("-66748") == true)
        #expect(CoreAudioError.missingDefaultOutputDevice.errorDescription != nil)
        #expect(CoreAudioError.unsupportedStreamFormat(scope: "output").errorDescription?.contains("32-bit") == true)

        let validFloatASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        #expect(CoreAudioHelpers.isSupportedFloat32PCM(validFloatASBD))

        let int16ASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        #expect(!CoreAudioHelpers.isSupportedFloat32PCM(int16ASBD))

        if let defaultOutID = try? CoreAudioHelpers.defaultOutputDeviceID() {
            // Regression check for HIGH-1: inputBufferCount on output-only or combo devices must never crash or OOB-read.
            let count = CoreAudioHelpers.inputBufferCount(for: defaultOutID)
            #expect(count >= 0)
        }

        let controller = CoreAudioController()
        var appIter = controller.appUpdates().makeAsyncIterator()
        var permIter = controller.permissionStatusUpdates().makeAsyncIterator()

        let initialApps = try #require(await nextValue(from: &appIter))
        #expect(initialApps.isEmpty)
        let initialPerm = try #require(await nextValue(from: &permIter))
        #expect(initialPerm == .unknown)

        let selfResp = ProcessMonitor.responsiblePID(for: ProcessInfo.processInfo.processIdentifier)
        #expect(selfResp != nil)

        controller.stop()
    }

    @Test("CAtomicAudio handles non-standard frame counts (1, 67, 513, 4096) in interleaved and planar layouts")
    func nonStandardFrameCountsAndPlanarSoftClipping() throws {
        let state = try #require(mysound_gain_state_create(2.0))
        defer { mysound_gain_state_destroy(state) }

        // Interleaved stereo & mono across odd/prime/standard frame counts.
        for channelCount in [UInt32(1), UInt32(2)] {
            for frames in [1, 67, 513, 4096] {
                let totalSamples = frames * Int(channelCount)
                var input = (0..<totalSamples).map { idx -> Float in
                    let phase = Float((idx % 29) - 14) / 14.0 // [-1.0, 1.0]
                    return phase * 0.95
                }
                input[0] = .nan
                if totalSamples > 2 {
                    input[totalSamples / 2] = .infinity
                    input[totalSamples - 1] = -.infinity
                }

                let output = processSingleBuffer(state: state, input: input, channelCount: channelCount)
                #expect(output.count == totalSamples)
                #expect(output[0] == 0.0)
                if totalSamples > 2 {
                    #expect(output[totalSamples / 2] == 0.0)
                    #expect(output[totalSamples - 1] == 0.0)
                }
                for sample in output {
                    #expect(sample.isFinite)
                    #expect(abs(sample) <= 1.0)
                }
            }
        }

        // Planar stereo (2 independent mBuffers, 1 channel each) across non-standard frame counts.
        for frames in [1, 67, 513, 4096] {
            var inL = (0..<frames).map { idx in Float(sin(Double(idx) * 0.25) * 0.92) }
            var inR = (0..<frames).map { idx in Float(cos(Double(idx) * 0.19) * -0.92) }
            inL[0] = .nan
            inR[frames - 1] = .infinity

            var outL = [Float](repeating: 0, count: frames)
            var outR = [Float](repeating: 0, count: frames)
            let byteSize = UInt32(frames * MemoryLayout<Float>.stride)

            let inList = AudioBufferList.allocate(maximumBuffers: 2)
            let outList = AudioBufferList.allocate(maximumBuffers: 2)
            defer {
                free(inList.unsafeMutablePointer)
                free(outList.unsafeMutablePointer)
            }

            inL.withUnsafeMutableBytes { inLRaw in
                inR.withUnsafeMutableBytes { inRRaw in
                    outL.withUnsafeMutableBytes { outLRaw in
                        outR.withUnsafeMutableBytes { outRRaw in
                            inList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: inLRaw.baseAddress)
                            inList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: inRRaw.baseAddress)
                            outList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: outLRaw.baseAddress)
                            outList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: outRRaw.baseAddress)
                            mysound_process_audio_buffers(state, inList.unsafePointer, outList.unsafeMutablePointer)
                        }
                    }
                }
            }

            #expect(outL[0] == 0.0)
            #expect(outR[frames - 1] == 0.0)
            for idx in 0..<frames {
                #expect(outL[idx].isFinite && abs(outL[idx]) <= 1.0)
                #expect(outR[idx].isFinite && abs(outR[idx]) <= 1.0)
            }
        }
    }

    @Test("CoreAudioController tears down and rebuilds active sessions across output change, sample-rate change, and wake recovery")
    func coreAudioControllerWakeSampleRateAndOutputRecovery() async throws {
        final class MockSession: TapSessionManaging, @unchecked Sendable {
            private let lock = NSLock()
            let processObjectIDs: [AudioObjectID]
            let outputUID: String
            let initialGain: Float
            private var _teardownCount = 0
            private var _latestGain: Float

            init(processObjectIDs: [AudioObjectID], outputUID: String, initialGain: Float) {
                self.processObjectIDs = processObjectIDs
                self.outputUID = outputUID
                self.initialGain = initialGain
                self._latestGain = initialGain
            }

            var teardownCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return _teardownCount
            }

            func setGain(_ gain: Float) {
                lock.lock()
                _latestGain = gain
                lock.unlock()
            }

            func setMuted(_ muted: Bool) {}
            func updateRunningOutput(_ running: Bool) {}

            func teardownSync() {
                lock.lock()
                _teardownCount += 1
                lock.unlock()
            }
        }

        final class HarnessState: @unchecked Sendable {
            private let lock = NSLock()
            var device: (deviceID: AudioDeviceID, uid: String) = (1, "speaker-uid-1")
            var createdSessions: [MockSession] = []

            func append(_ session: MockSession) {
                lock.lock()
                createdSessions.append(session)
                lock.unlock()
            }

            func snapshot() -> [MockSession] {
                lock.lock()
                defer { lock.unlock() }
                return createdSessions
            }

            func setDevice(id: AudioDeviceID, uid: String) {
                lock.lock()
                device = (id, uid)
                lock.unlock()
            }

            func currentDevice() -> (deviceID: AudioDeviceID, uid: String) {
                lock.lock()
                defer { lock.unlock() }
                return device
            }
        }

        let harness = HarnessState()
        let controller = CoreAudioController(
            defaultOutputProvider: { harness.currentDevice() },
            sessionFactory: { process, _, outputUID, initialGain, _, _ in
                let session = MockSession(
                    processObjectIDs: process.processObjectIDs,
                    outputUID: outputUID,
                    initialGain: initialGain
                )
                harness.append(session)
                return session
            },
            skipSystemMonitorForTesting: true
        )

        var appIter = controller.appUpdates().makeAsyncIterator()
        _ = await nextValue(from: &appIter) // initial empty

        try controller.start()
        controller.simulateProcessesForTesting([
            DiscoveredAudioProcess(
                id: "com.example.player",
                pid: 4242,
                processObjectIDs: [101],
                name: "Player",
                bundleIdentifier: "com.example.player",
                isRunningOutput: true
            ),
        ])
        controller.setVolume(forAppID: "com.example.player", gain: 1.55)

        // Synchronize behind async calls via triggerDefaultOutputChangedForTesting
        harness.setDevice(id: 2, uid: "airpods-uid-2")
        controller.triggerDefaultOutputChangedForTesting()

        let afterRoute = harness.snapshot()
        #expect(afterRoute.count == 2)
        #expect(afterRoute[0].teardownCount == 1)
        #expect(afterRoute[0].outputUID == "speaker-uid-1")
        #expect(afterRoute[1].outputUID == "airpods-uid-2")
        #expect(abs(afterRoute[1].initialGain - 1.55) < 0.001)

        // Nominal sample-rate switch rebuilds taps cleanly
        controller.triggerNominalSampleRateChangedForTesting()
        let afterSampleRate = harness.snapshot()
        #expect(afterSampleRate.count == 3)
        #expect(afterSampleRate[1].teardownCount == 1)

        // Wake notification rebuilds taps against latest default output device
        harness.setDevice(id: 3, uid: "dock-uid-3")
        controller.triggerSystemDidWakeForTesting()
        let afterWake = harness.snapshot()
        #expect(afterWake.count == 4)
        #expect(afterWake[2].teardownCount == 1)
        #expect(afterWake[3].outputUID == "dock-uid-3")
        #expect(afterWake[3].teardownCount == 0)

        controller.stop()
        #expect(afterWake[3].teardownCount == 1)
    }
}
