import Foundation
import XCTest
@testable import LiquidMixerCore

final class ProcessTapDSPTests: XCTestCase {
    func testPerceptualGainQuadraticCurveAndClamping() {
        XCTAssertEqual(ProcessTapSession.perceptualGain(for: -0.5), 0.0, accuracy: 1e-6)
        XCTAssertEqual(ProcessTapSession.perceptualGain(for: 0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(ProcessTapSession.perceptualGain(for: 0.5), 0.25, accuracy: 1e-6)
        XCTAssertEqual(ProcessTapSession.perceptualGain(for: 0.75), 0.5625, accuracy: 1e-6)
        XCTAssertEqual(ProcessTapSession.perceptualGain(for: 1.0), 1.0, accuracy: 1e-6)
        XCTAssertEqual(ProcessTapSession.perceptualGain(for: 2.5), 1.0, accuracy: 1e-6)
    }

    func testSteadyStateZeroGainSilencesOutput() {
        let input: [Float] = [0.25, -0.5, 0.75, -1.0, 0.125]
        var output: [Float] = Array(repeating: 9.0, count: 8)

        let nextGain = input.withUnsafeBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                ProcessTapSession.processBuffer(
                    inPtr: inBuf.baseAddress!,
                    inSamples: inBuf.count,
                    outPtr: outBuf.baseAddress!,
                    outSamples: outBuf.count,
                    outByteSize: outBuf.count * MemoryLayout<Float>.size,
                    currentGain: 0.0,
                    desiredGain: 0.0
                )
            }
        }

        XCTAssertEqual(nextGain, 0.0, accuracy: 1e-7)
        XCTAssertTrue(output.allSatisfy { $0 == 0.0 })
    }

    func testSteadyStateUnityGainCopiesVerbatim() {
        let input: [Float] = (0..<512).map { Float(sin(Double($0) * 0.17)) }
        var output = [Float](repeating: -1.0, count: 512)

        let nextGain = input.withUnsafeBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                ProcessTapSession.processBuffer(
                    inPtr: inBuf.baseAddress!,
                    inSamples: inBuf.count,
                    outPtr: outBuf.baseAddress!,
                    outSamples: outBuf.count,
                    outByteSize: outBuf.count * MemoryLayout<Float>.size,
                    currentGain: 1.0,
                    desiredGain: 1.0
                )
            }
        }

        XCTAssertEqual(nextGain, 1.0, accuracy: 1e-7)
        XCTAssertEqual(output, input)
    }

    func testSteadyStateSIMDMatchesScalarAcrossBufferSizes() {
        for count in [1, 17, 64, 256, 512, 1024, 2048] {
            let input = (0..<count).map { Float(sin(Double($0) * 0.13) + 0.25 * cos(Double($0) * 0.07)) }
            for gain: Float in [0.001, 0.25, 0.5, 0.7071, 0.998] {
                var output = [Float](repeating: 0, count: count)
                let nextGain = input.withUnsafeBufferPointer { inBuf in
                    output.withUnsafeMutableBufferPointer { outBuf in
                        ProcessTapSession.processBuffer(
                            inPtr: inBuf.baseAddress!,
                            inSamples: count,
                            outPtr: outBuf.baseAddress!,
                            outSamples: count,
                            outByteSize: count * MemoryLayout<Float>.size,
                            currentGain: gain,
                            desiredGain: gain
                        )
                    }
                }

                XCTAssertEqual(nextGain, gain, accuracy: 1e-6)
                var maxErr: Float = 0
                for i in 0..<count {
                    maxErr = max(maxErr, abs(output[i] - input[i] * gain))
                }
                XCTAssertLessThan(maxErr, 1e-6, "SIMD mismatch for count=\(count), gain=\(gain)")
            }
        }
    }

    func testGainRampSmoothsMonotonicallyWithoutDiscontinuity() {
        let count = 256
        let input = [Float](repeating: 1.0, count: count)
        var output = [Float](repeating: 0.0, count: count)

        let endGain = input.withUnsafeBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                ProcessTapSession.processBuffer(
                    inPtr: inBuf.baseAddress!,
                    inSamples: count,
                    outPtr: outBuf.baseAddress!,
                    outSamples: count,
                    outByteSize: count * MemoryLayout<Float>.size,
                    currentGain: 0.0,
                    desiredGain: 1.0
                )
            }
        }

        XCTAssertGreaterThan(output.first!, 0.0)
        XCTAssertLessThan(output.first!, 0.02)
        XCTAssertEqual(endGain, output.last!, accuracy: 1e-6)
        XCTAssertGreaterThan(endGain, 0.5)
        XCTAssertLessThan(endGain, 1.0)
        for i in 1..<count {
            XCTAssertGreaterThan(output[i], output[i - 1], "Ramp must increase monotonically")
        }
    }

    func testOutputTrailingSamplesAreZeroFilledWhenOutputIsLarger() {
        let input: [Float] = [1.0, 0.5, -0.5, -1.0]
        var output: [Float] = Array(repeating: 42.0, count: 10)

        _ = input.withUnsafeBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                ProcessTapSession.processBuffer(
                    inPtr: inBuf.baseAddress!,
                    inSamples: inBuf.count,
                    outPtr: outBuf.baseAddress!,
                    outSamples: outBuf.count,
                    outByteSize: outBuf.count * MemoryLayout<Float>.size,
                    currentGain: 0.5,
                    desiredGain: 0.5
                )
            }
        }

        XCTAssertEqual(output[0], 0.5, accuracy: 1e-6)
        XCTAssertEqual(output[3], -0.5, accuracy: 1e-6)
        for idx in 4..<10 {
            XCTAssertEqual(output[idx], 0.0, accuracy: 1e-7, "Trailing sample \(idx) must be zeroed")
        }
    }
}
