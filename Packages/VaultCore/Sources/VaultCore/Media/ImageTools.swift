// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Photo location removal and thumbnails, with ImageIO, in memory.
public enum ImageTools {
    public enum ImageError: Error, Equatable {
        case unreadable
        case locationNotRemoved
    }

    // MARK: Location

    /// True if the image carries a location: an EXIF GPS dictionary, or XMP
    /// `exif:GPS…` tags.
    public static func hasLocation(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        for index in 0 ..< max(1, CGImageSourceGetCount(source)) {
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty {
                return true
            }
            if let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil), hasGPSTags(metadata) {
                return true
            }
        }
        return false
    }

    private static func hasGPSTags(_ metadata: CGImageMetadata) -> Bool {
        var found = false
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { _, tag in
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            if name.hasPrefix("GPS") { found = true }
            return !found
        }
        return found
    }

    /// The image without its location. First tries a lossless copy that
    /// drops GPS from EXIF and XMP; if that fails or a location survives, the
    /// image is re-encoded (upright, without any metadata). Throws rather
    /// than return an image that still has a location.
    public static func removingLocation(from data: Data) throws -> Data {
        guard hasLocation(data) else { return data }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source) else {
            throw ImageError.unreadable
        }
        // The copy gets the source's own metadata minus every GPS tag. (Asking
        // ImageIO only to exclude GPS also drops the orientation, which
        // would turn photos sideways.)
        let output = NSMutableData()
        if let original = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
           let cleaned = CGImageMetadataCreateMutableCopy(original),
           let destination = CGImageDestinationCreateWithData(output, type, CGImageSourceGetCount(source), nil) {
            var gpsPaths = [String]()
            CGImageMetadataEnumerateTagsUsingBlock(original, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { path, tag in
                if (CGImageMetadataTagCopyName(tag) as String? ?? "").hasPrefix("GPS") { gpsPaths.append(path as String) }
                return true
            }
            for path in gpsPaths { CGImageMetadataRemoveTagWithPath(cleaned, nil, path as CFString) }
            let options: [CFString: Any] = [
                kCGImageDestinationMetadata: cleaned,
                kCGImageMetadataShouldExcludeGPS: true,
            ]
            if CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil) {
                let copied = output as Data
                if !hasLocation(copied) { return copied }
            }
        }
        let reencoded = try reencodeWithoutMetadata(source)
        guard !hasLocation(reencoded) else { throw ImageError.locationNotRemoved }
        return reencoded
    }

    /// The first frame, turned upright, as JPEG (or PNG if it has
    /// transparency), with no metadata at all.
    static func reencodeWithoutMetadata(_ source: CGImageSource) throws -> Data {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height, 1),
        ] as CFDictionary) else { throw ImageError.unreadable }
        let hasAlpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        return try encode(image, as: hasAlpha ? .png : .jpeg, quality: 0.92)
    }

    static func encode(_ image: CGImage, as type: UTType, quality: Double) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            throw ImageError.unreadable
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImageError.unreadable }
        return output as Data
    }

    // MARK: Size and thumbnails

    /// Pixel width and height, upright.
    public static func pixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }

    /// A small upright JPEG with no metadata, for lists.
    public static func thumbnail(ofImage data: Data, maxPixelSize: Int = 400) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary) else { return nil }
        return try? encode(image, as: .jpeg, quality: 0.8)
    }

    /// Like `thumbnail(ofImage:)`, reading the file in place (it may be large).
    public static func thumbnail(ofImageAt url: URL, maxPixelSize: Int = 400) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary) else { return nil }
        return try? encode(image, as: .jpeg, quality: 0.8)
    }

    public static func pixelSize(ofImageAt url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }

    /// The first page of a PDF file as a small JPEG, on white.
    public static func thumbnail(ofPDFAt url: URL, maxPixelSize: Int = 400) -> Data? {
        guard let document = CGPDFDocument(url as CFURL) else { return nil }
        return thumbnail(of: document, maxPixelSize: maxPixelSize)
    }

    /// The first page of a PDF as a small JPEG, on white.
    public static func thumbnail(ofPDF data: Data, maxPixelSize: Int = 400) -> Data? {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else { return nil }
        return thumbnail(of: document, maxPixelSize: maxPixelSize)
    }

    static func thumbnail(of document: CGPDFDocument, maxPixelSize: Int) -> Data? {
        guard let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        // The page as shown, after its own /Rotate.
        let shown = page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = CGFloat(maxPixelSize) / max(shown.width, shown.height)
        let width = max(1, Int(shown.width * scale)), height = max(1, Int(shown.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // getDrawingTransform fits the page and applies its rotation, but only
        // scales down, so scale up first for small pages.
        let up = max(1, scale)
        context.scaleBy(x: up, y: up)
        let target = CGRect(x: 0, y: 0, width: CGFloat(width) / up, height: CGFloat(height) / up)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { return nil }
        return try? encode(image, as: .jpeg, quality: 0.8)
    }
}
