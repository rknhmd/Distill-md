//
//  PDFImageExtraction.swift
//  DistillCore
//
//  Pulls raster images out of a PDF page's resources (XObjects) via
//  CoreGraphics. Two encodings cover nearly all real documents:
//
//    DCTDecode  — the stream *is* a JPEG; saved byte-for-byte as .jpg
//    FlateDecode — zlib'd raw pixels; rebuilt into a CGImage and saved
//                  as .png (DeviceRGB / DeviceGray only). A soft mask
//                  (/SMask) becomes the PNG's alpha channel (PDFSoftMask).
//
//  Exotic cases (CCITT fax, JBIG2, indexed palettes, ICC arrays, soft
//  masks we can't apply exactly) are skipped deliberately — wrong
//  pixels are worse than no image.
//
//  Not every image is a picture. Skipped as well:
//    • stencil-like images (PDFImageCensus.isStencilLike) — words drawn
//      as images; PDFConverter OCRs those pages for their text instead;
//    • images painted only inside /Artifact marked content — page
//      furniture such as a full-page background, which the producer
//      itself declared "not content". (Measured: one document linked
//      its background on 21 of 22 pages.)
//    • images whose soft mask hides every pixel — they paint nothing.
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

nonisolated enum PDFImageExtraction {

    struct PageImage {
        let data: Data
        let fileExtension: String
    }

    /// Images on one page (1-based CGPDF page numbering), in resource
    /// order. Tiny images (< 8px a side) are ignored as decoration.
    static func images(inPageAt pageNumber: Int, of document: CGPDFDocument) -> [PageImage] {
        guard let page = document.page(at: pageNumber),
              let pageDict = page.dictionary else { return [] }

        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(pageDict, "Resources", &resources),
              let resources else { return [] }

        var xObjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjects),
              let xObjects else { return [] }

        // How the page paints its images. Scanned from this same
        // CGPDFDocument, so its stream references match the ones below.
        let census = PDFImageCensus.scan(page)

        var found: [PageImage] = []
        CGPDFDictionaryApplyBlock(xObjects, { _, object, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let streamDict = CGPDFStreamGetDictionary(stream) else { return true }

            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(streamDict, "Subtype", &subtype),
                  let subtype, String(cString: subtype) == "Image" else { return true }

            // Words drawn as images, and page furniture: not pictures.
            guard !PDFImageCensus.isStencilLike(streamDict),
                  !census.isPaintedOnlyAsArtifact(stream) else { return true }

            var width = 0, height = 0
            CGPDFDictionaryGetInteger(streamDict, "Width", &width)
            CGPDFDictionaryGetInteger(streamDict, "Height", &height)
            guard width >= 8, height >= 8 else { return true }

            var format = CGPDFDataFormat.raw
            guard let cfData = CGPDFStreamCopyData(stream, &format) else { return true }
            let data = cfData as Data

            switch format {
            case .jpegEncoded:
                found.append(PageImage(data: data, fileExtension: "jpg"))
            case .JPEG2000:
                found.append(PageImage(data: data, fileExtension: "jp2"))
            case .raw:
                if let png = encodeRawPixels(data, streamDict: streamDict, width: width, height: height) {
                    found.append(PageImage(data: png, fileExtension: "png"))
                }
            @unknown default:
                break
            }
            return true
        }, nil)

        return found
    }

    /// FlateDecode output is raw pixel rows. Rebuild a CGImage for the
    /// two simple color spaces and PNG-encode it; anything fancier
    /// returns nil.
    private static func encodeRawPixels(
        _ data: Data,
        streamDict: CGPDFDictionaryRef,
        width: Int,
        height: Int
    ) -> Data? {
        var bitsPerComponent = 8
        CGPDFDictionaryGetInteger(streamDict, "BitsPerComponent", &bitsPerComponent)
        guard bitsPerComponent == 8 else { return nil }

        var colorSpaceName: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(streamDict, "ColorSpace", &colorSpaceName),
              let colorSpaceName else { return nil }

        let componentCount: Int
        let colorSpace: CGColorSpace
        switch String(cString: colorSpaceName) {
        case "DeviceRGB":
            componentCount = 3
            colorSpace = CGColorSpaceCreateDeviceRGB()
        case "DeviceGray":
            componentCount = 1
            colorSpace = CGColorSpaceCreateDeviceGray()
        default:
            return nil   // Indexed / ICCBased arrays land here — skip.
        }

        // The sizes come straight from the file: a hostile /Width or
        // /Height would overflow these products, and Swift traps on
        // overflow (crashing the app) rather than wrapping. Too big for
        // an Int is certainly more bytes than the stream holds.
        let (bytesPerRow, rowOverflowed) = width.multipliedReportingOverflow(by: componentCount)
        let (byteCount, overflowed) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflowed, !overflowed, data.count >= byteCount else { return nil }

        // A soft mask is the image's transparency. Dropping it shows the
        // colour hidden under the transparent areas (often solid black),
        // so either apply it exactly or skip the image.
        let image: CGImage?
        var softMaskStream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(streamDict, "SMask", &softMaskStream), let softMaskStream {
            guard let softMask = PDFSoftMask(softMaskStream, width: width, height: height,
                                             componentCount: componentCount),
                  !softMask.isFullyTransparent else { return nil }
            image = softMask.image(applyingTo: data, colorSpace: colorSpace)
        } else {
            image = opaqueImage(pixels: data, componentCount: componentCount,
                                colorSpace: colorSpace, width: width, height: height)
        }
        guard let image else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// An opaque image straight from the decoded pixel rows.
    private static func opaqueImage(
        pixels: Data, componentCount: Int, colorSpace: CGColorSpace, width: Int, height: Int
    ) -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8 * componentCount,
            bytesPerRow: width * componentCount,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
