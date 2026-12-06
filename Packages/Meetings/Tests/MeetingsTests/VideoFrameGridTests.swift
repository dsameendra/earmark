import CoreVideo
import Foundation
import Testing

@testable import Meetings

@Suite struct VideoFrameGridTests {
    private func buffer(width: Int, height: Int, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, nil, &made)
        return try #require(made)
    }

    @Test func videoRangeBrightnessIsStretchedToTheWholeRange() throws {
        let picture = try buffer(width: 640, height: 360)
        CVPixelBufferLockBaseAddress(picture, [])
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(picture, 0)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
        for y in 0..<360 {
            for x in 0..<640 { base[y * stride + x] = x < 320 ? 16 : 235 }
        }
        CVPixelBufferUnlockBaseAddress(picture, [])
        let grid = try #require(VideoFrameGrid.sample(picture))
        #expect(grid.cells[0] == 0)
        #expect(grid.cells[63] == 255)
    }

    @Test func aPictureBecomesAGridOfItsBrightness() throws {
        let picture = try buffer(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        CVPixelBufferLockBaseAddress(picture, [])
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(picture, 0)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
        for y in 0..<360 {
            for x in 0..<640 { base[y * stride + x] = x < 320 ? 30 : 200 }
        }
        CVPixelBufferUnlockBaseAddress(picture, [])
        let grid = try #require(VideoFrameGrid.sample(picture))
        #expect(grid.cells.count == 64 * 36)
        #expect(grid.cells[0] == 30)
        #expect(grid.cells[31] == 30)
        #expect(grid.cells[32] == 200)
        #expect(grid.cells[64 * 36 - 1] == 200)
    }

    @Test func aPictureInAnotherFormatOrTooSmallGivesNothing() throws {
        let color = try buffer(width: 640, height: 360, format: kCVPixelFormatType_32BGRA)
        #expect(VideoFrameGrid.sample(color) == nil)
        let tiny = try buffer(width: 32, height: 20)
        #expect(VideoFrameGrid.sample(tiny) == nil)
    }

    @Test func aGridNeedsOneByteForEachCell() {
        #expect(VideoFrameGrid(cells: [1]) == nil)
    }
}
