import CoreVideo
import Foundation

/// A small grey picture of the recorded window, 64 by 36 cells of brightness, for automatic slide capture. It holds no
/// recognisable picture and is never written anywhere.
public struct VideoFrameGrid: Sendable, Equatable {
    public static let columns = 64
    public static let rows = 36
    public let cells: [UInt8]

    public init?(cells: [UInt8]) {
        guard cells.count == Self.columns * Self.rows else { return nil }
        self.cells = cells
    }

    /// Samples the brightness plane of a YUV picture (the stream's own format), four by four points in each cell. Returns nil
    /// for a picture in another format, which the stream never produces.
    static func sample(_ buffer: CVPixelBuffer) -> VideoFrameGrid? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width >= columns, height >= rows else { return nil }
        let luma = base.assumingMemoryBound(to: UInt8.self)
        // Video range puts black at 16 and white at 235; slides saved as pictures use the whole range, so compare like with like.
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return grid(width: width, height: height) { x, y in luma[y * stride + x] }
        }
        return grid(width: width, height: height) { x, y in
            let level = (Int(luma[y * stride + x]) - 16) * 255 / 219
            return UInt8(min(255, max(0, level)))
        }
    }

    /// Averages `points` by `points` samples in each cell.
    static func grid(width: Int, height: Int, points: Int = 4, brightness: (Int, Int) -> UInt8) -> VideoFrameGrid? {
        var cells = [UInt8](repeating: 0, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                var total = 0
                for sampleY in 0..<points {
                    let y = (row * points + sampleY) * height / (rows * points)
                    for sampleX in 0..<points {
                        let x = (column * points + sampleX) * width / (columns * points)
                        total += Int(brightness(x, y))
                    }
                }
                cells[row * columns + column] = UInt8(total / (points * points))
            }
        }
        return VideoFrameGrid(cells: cells)
    }
}
