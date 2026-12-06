import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes slides as a streamed PDF (one page at a time, so a deck of hundreds of pictures never sits in memory) or as pictures.
enum PackSlides {
    /// Reports "page n of total" and may throw to stop (cancellation).
    typealias Tick = @Sendable (Int, Int) async throws -> Void

    /// Writes a PDF page per slide. Returns the pages that could not be read (they are left out).
    static func writePDF(_ sources: [SlideSource], reduce: Bool, reducedWidth: Int, to url: URL, tick: Tick) async throws -> [String] {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, [kCGPDFContextCreator: "Earmark"] as CFDictionary) else {
            throw PackError.cannotWrite("The PDF file could not be created.")
        }
        let total = sources.reduce(0) { $0 + $1.pages.count }
        var done = 0
        var missing: [String] = []
        var written = 0
        for source in sources {
            let pdf = source.deck.kind == .pdf ? CGPDFDocument(source.deck.location as CFURL) : nil
            for page in source.pages {
                try Task.checkCancellation()
                done += 1
                try await tick(done, total)
                let ok = autoreleasepool { () -> Bool in
                    if let pdf { return drawPDFPage(pdf, page, in: context) }
                    return drawPicture(source.deck.pictureURL(page), reduce: reduce, width: reducedWidth, in: context)
                }
                if ok { written += 1 } else { missing.append("\(source.deck.title), slide \(page + 1)") }
            }
        }
        context.closePDF()
        if written == 0 { try? FileManager.default.removeItem(at: url) }
        return missing
    }

    private static func drawPDFPage(_ pdf: CGPDFDocument, _ index: Int, in context: CGContext) -> Bool {
        guard let page = pdf.page(at: index + 1) else { return false }
        // What a viewer shows: the crop box, turned the way the page says.
        var box = shownRect(of: page)
        guard box.width > 0, box.height > 0 else { return false }
        context.beginPage(mediaBox: &box)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        context.endPage()
        return true
    }

    /// The page's size as shown (crop box, swapped for a page turned a quarter), starting at the origin.
    static func shownRect(of page: CGPDFPage) -> CGRect {
        let crop = page.getBoxRect(.cropBox)
        let turned = abs(page.rotationAngle) % 180 == 90
        return CGRect(x: 0, y: 0, width: turned ? crop.height : crop.width, height: turned ? crop.width : crop.height)
    }

    private static func drawPicture(_ url: URL, reduce: Bool, width: Int, in context: CGContext) -> Bool {
        guard let image = loadImage(url, reduce: reduce, width: width) else { return false }
        var box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.beginPage(mediaBox: &box)
        context.draw(image, in: box)
        context.endPage()
        return true
    }

    static func loadImage(_ url: URL, reduce: Bool, width: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard reduce else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: width,
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return jpegBacked(small) ?? small
    }

    /// The same picture as a JPEG-backed image, which a PDF context embeds as JPEG instead of recompressing it losslessly.
    private static func jpegBacked(_ image: CGImage) -> CGImage? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// One slide as a PNG file. A picture deck's file is copied; a PDF page is drawn at up to 2400 pixels.
    static func writePicture(_ source: SlideSource, to url: URL) throws -> Bool {
        let fm = FileManager.default
        let page = source.pages[0]
        switch source.deck.kind {
        case .images:
            let from = source.deck.pictureURL(page)
            guard fm.fileExists(atPath: from.path) else { return false }
            try fm.copyItem(at: from, to: url)
            return true
        case .pdf:
            guard let pdf = CGPDFDocument(source.deck.location as CFURL), let pdfPage = pdf.page(at: page + 1) else { return false }
            let box = shownRect(of: pdfPage)
            guard box.width > 0, box.height > 0 else { return false }
            let scale = min(2, 2400 / max(box.width, box.height))
            let pixelsWide = max(1, Int((box.width * scale).rounded()))
            let pixelsHigh = max(1, Int((box.height * scale).rounded()))
            guard
                let bitmap = CGContext(
                    data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
            bitmap.fill(CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
            bitmap.scaleBy(x: scale, y: scale)
            bitmap.concatenate(pdfPage.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
            bitmap.drawPDFPage(pdfPage)
            guard let image = bitmap.makeImage(),
                let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { return false }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination)
        }
    }
}
