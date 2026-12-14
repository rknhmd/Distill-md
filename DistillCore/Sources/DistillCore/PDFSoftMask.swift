//
//  PDFSoftMask.swift
//  DistillCore
//
//  A PDF image's soft mask (/SMask): a separate greyscale image that is
//  the picture's transparency, 0 = fully transparent, 255 = opaque.
//  PDFImageExtraction uses this to give extracted PNGs a real alpha
//  channel. Without it, the colour hidden under the transparent areas
//  shows through — often solid black.
//
//  Only masks that can be applied exactly are accepted (see `init`);
//  for anything else the caller skips the image, because wrong pixels
//  are worse than no image.
//

import Foundation
import CoreGraphics

nonisolated struct PDFSoftMask {

    /// One alpha byte per image pixel, row by row.
    private let alpha: Data
    /// /Matte: the colour the image's pixels were pre-blended with, one
    /// value per colour component on a 0-255 scale; nil when absent.
    private let matte: [Double]?

    private let width: Int
    private let height: Int
    private let componentCount: Int

    /// Accepts the mask only when its bytes map one-to-one onto the
    /// image's pixels:
    ///   • exactly the image's size (PDF would scale a different size;
    ///     we won't guess how),
    ///   • 8-bit DeviceGray, decoded to raw bytes (Flate) — not JPEG,
    ///   • no /Decode (it would remap what the bytes mean),
    ///   • /Matte, if present, has one value per colour component.
    ///
    /// The caller (PDFImageExtraction.encodeRawPixels) has already checked
    /// that the image's width × height × componentCount bytes fit in an
    /// Int and are present, so the size products here can't overflow.
    init?(_ mask: CGPDFStreamRef, width: Int, height: Int, componentCount: Int) {
        guard let maskDict = CGPDFStreamGetDictionary(mask) else { return nil }

        var maskWidth = 0, maskHeight = 0, bitsPerComponent = 0
        CGPDFDictionaryGetInteger(maskDict, "Width", &maskWidth)
        CGPDFDictionaryGetInteger(maskDict, "Height", &maskHeight)
        CGPDFDictionaryGetInteger(maskDict, "BitsPerComponent", &bitsPerComponent)
        guard maskWidth == width, maskHeight == height, bitsPerComponent == 8 else { return nil }

        var colorSpaceName: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(maskDict, "ColorSpace", &colorSpaceName), let colorSpaceName,
              String(cString: colorSpaceName) == "DeviceGray" else { return nil }

        var decode: CGPDFObjectRef?
        guard !CGPDFDictionaryGetObject(maskDict, "Decode", &decode) else { return nil }

        // Word writes /Matte [0 0 0] on every soft-masked image (measured:
        // all three in the failing document), so it must be supported.
        var matteArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(maskDict, "Matte", &matteArray), let matteArray {
            guard CGPDFArrayGetCount(matteArray) == componentCount else { return nil }
            var values: [Double] = []
            for index in 0..<componentCount {
                var value: CGPDFReal = 0
                guard CGPDFArrayGetNumber(matteArray, index, &value) else { return nil }
                values.append(Double(value) * 255)
            }
            matte = values
        } else {
            matte = nil
        }

        // .raw means CoreGraphics decoded the stream's filter to bytes.
        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(mask, &format), format == .raw,
              CFDataGetLength(data) >= width * height else { return nil }
        alpha = data as Data

        self.width = width
        self.height = height
        self.componentCount = componentCount
    }

    /// True when the mask hides every pixel, so the image paints nothing.
    /// (Measured: Word drew a fully transparent 843x69 strip behind a
    /// figure caption; extracted, it was an empty PNG.)
    var isFullyTransparent: Bool {
        alpha.prefix(width * height).allSatisfy { $0 == 0 }
    }

    /// The image's decoded pixel rows (`componentCount` bytes per pixel)
    /// combined with this mask into a non-premultiplied RGBA / grey+alpha
    /// image: each pixel's colour bytes followed by its alpha byte.
    func image(applyingTo pixels: Data, colorSpace: CGColorSpace) -> CGImage? {
        let pixelCount = width * height
        let bytesPerPixel = componentCount + 1
        guard pixels.count >= pixelCount * componentCount else { return nil }

        var combined = Data(count: pixelCount * bytesPerPixel)
        combined.withUnsafeMutableBytes { output in
            pixels.withUnsafeBytes { colour in
                alpha.withUnsafeBytes { mask in
                    for pixel in 0..<pixelCount {
                        let opacity = mask[pixel]
                        for component in 0..<componentCount {
                            output[pixel * bytesPerPixel + component] = unblended(
                                colour[pixel * componentCount + component],
                                component: component, opacity: opacity
                            )
                        }
                        output[pixel * bytesPerPixel + componentCount] = opacity
                    }
                }
            }
        }

        guard let provider = CGDataProvider(data: combined as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8 * bytesPerPixel,
            bytesPerRow: width * bytesPerPixel,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Undoes /Matte pre-blending for one colour value. The PDF spec
    /// (ISO 32000-1, 11.6.5.3) stores c' = m + a·(c − m) for matte m and
    /// opacity a in 0...1, so the original is c = m + (c' − m) / a.
    /// Without /Matte, or for fully opaque or fully transparent pixels
    /// (whose colour is invisible), the stored value is used as-is.
    private func unblended(_ stored: UInt8, component: Int, opacity: UInt8) -> UInt8 {
        guard let matte, opacity > 0, opacity < 255 else { return stored }
        let m = matte[component]
        let original = m + (Double(stored) - m) * 255 / Double(opacity)
        return UInt8(min(255, max(0, original.rounded())))
    }
}
