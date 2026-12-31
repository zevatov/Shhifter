import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import os

/// Manages a live CoreAudio Process Tap + Aggregate Device IOProc for a single app.
/// Mutes the app's direct hardware output while active and renders gain-scaled audio
/// to the selected output device with smooth click-free ramping.
final class ProcessTapSession: @unchecked Sendable {
    private struct GainState {
        var targetGain: Float
        var isMuted: Bool
    }

    let processObjectIDs: [AudioObjectID]
    let outputDeviceUID: String

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private let gainLock = OSAllocatedUnfairLock(initialState: GainState(targetGain: 1.0, isMuted: false))
    private let ioQueue = DispatchQueue(label: "com.liquidmixer.tap.io", qos: .userInteractive)
    private var isStarted = false

    init(
        processObjectIDs: [AudioObjectID],
        outputDeviceUID: String,
        initialVolume: Float,
        isMuted: Bool
    ) {
        self.processObjectIDs = processObjectIDs
        self.outputDeviceUID = outputDeviceUID
        updateGain(volume: initialVolume, isMuted: isMuted)
    }

    deinit {
        stop()
    }

    static let gainSmoothingCoeff: Float = 0.005
    static let gainSteadyThreshold: Float = 0.0001

    /// Quadratic curve feels natural for human hearing on 0...1 sliders.
    static func perceptualGain(for volume: Float) -> Float {
        let clamped = max(0, min(1, volume))
        return clamped * clamped
    }

    /// Processes a single float audio buffer from input to output with steady-state SIMD `vDSP_vsmul`
    /// or click-free exponential gain smoothing, returning the updated smoothed gain.
    @inline(__always)
    static func processBuffer(
        inPtr: UnsafePointer<Float>,
        inSamples: Int,
        outPtr: UnsafeMutablePointer<Float>,
        outSamples: Int,
        outByteSize: Int,
        currentGain: Float,
        desiredGain: Float,
        smoothingCoeff: Float = gainSmoothingCoeff
    ) -> Float {
        let sampleCount = min(inSamples, outSamples)
        var gain = currentGain

        if abs(desiredGain - gain) < gainSteadyThreshold {
            gain = desiredGain
            if gain == 0 {
                memset(outPtr, 0, outByteSize)
            } else if gain == 1.0 {
                if sampleCount > 0 {
                    memcpy(outPtr, inPtr, sampleCount * MemoryLayout<Float>.size)
                }
            } else if sampleCount > 0 {
                var scalarGain = gain
                vDSP_vsmul(inPtr, 1, &scalarGain, outPtr, 1, vDSP_Length(sampleCount))
            }
        } else {
            for i in 0..<sampleCount {
                gain += (desiredGain - gain) * smoothingCoeff
                outPtr[i] = inPtr[i] * gain
            }
        }

        if outSamples > sampleCount {
            let remainingBytes = (outSamples - sampleCount) * MemoryLayout<Float>.size
            memset(outPtr.advanced(by: sampleCount), 0, remainingBytes)
        }

        return gain
    }

    func updateGain(volume: Float, isMuted: Bool) {
        let target = Self.perceptualGain(for: volume)
        gainLock.withLock { state in
            state.targetGain = target
            state.isMuted = isMuted
        }
    }

    func start() throws {
        guard !isStarted else { return }

        let tapDescription = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        tapDescription.name = "Shhifter Process Tap"
        tapDescription.muteBehavior = .mutedWhenTapped
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw CoreAudioError.osStatus(tapStatus, "AudioHardwareCreateProcessTap failed")
        }
        self.tapID = createdTapID

        let tapUUID = tapDescription.uuid.uuidString
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LiquidMixer Tap Aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputDeviceUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUUID
                ]
            ],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceIsPrivateKey: true
        ]

        var createdAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            self.tapID = kAudioObjectUnknown
            throw CoreAudioError.osStatus(aggStatus, "AudioHardwareCreateAggregateDevice failed")
        }
        self.aggregateDeviceID = createdAggID

        var currentSmoothedGain: Float = gainLock.withLock { $0.isMuted ? 0 : $0.targetGain }
        var createdIOProcID: AudioDeviceIOProcID?

        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &createdIOProcID,
            createdAggID,
            ioQueue
        ) { [weak self] _, inInputData, _, outOutputData, _ in
            guard let self else { return }
            let state = self.gainLock.withLock { $0 }
            let desiredGain: Float = state.isMuted ? 0.0 : state.targetGain

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)

            guard !outList.isEmpty else { return }

            if inList.isEmpty {
                for buffer in outList {
                    if let data = buffer.mData {
                        memset(data, 0, Int(buffer.mDataByteSize))
                    }
                }
                return
            }

            let bufferCount = min(inList.count, outList.count)

            for bufferIndex in 0..<bufferCount {
                let inBuf = inList[bufferIndex]
                let outBuf = outList[bufferIndex]
                guard let inPtr = inBuf.mData?.assumingMemoryBound(to: Float.self),
                      let outPtr = outBuf.mData?.assumingMemoryBound(to: Float.self) else {
                    continue
                }

                let inSamples = Int(inBuf.mDataByteSize) / MemoryLayout<Float>.size
                let outSamples = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
                let gain = Self.processBuffer(
                    inPtr: inPtr,
                    inSamples: inSamples,
                    outPtr: outPtr,
                    outSamples: outSamples,
                    outByteSize: Int(outBuf.mDataByteSize),
                    currentGain: currentSmoothedGain,
                    desiredGain: desiredGain
                )

                if bufferIndex == bufferCount - 1 {
                    currentSmoothedGain = gain
                }
            }
        }

        guard ioStatus == noErr, let ioProc = createdIOProcID else {
            stop()
            throw CoreAudioError.osStatus(ioStatus, "AudioDeviceCreateIOProcIDWithBlock failed")
        }
        self.ioProcID = ioProc

        let startStatus = AudioDeviceStart(createdAggID, ioProc)
        guard startStatus == noErr else {
            stop()
            throw CoreAudioError.osStatus(startStatus, "AudioDeviceStart failed")
        }

        isStarted = true
    }

    func stop() {
        if let ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        isStarted = false
    }
}
