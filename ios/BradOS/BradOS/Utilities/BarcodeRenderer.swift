import UIKit
import CoreImage
import BradOSCore

/// Generates barcode images from string values
enum BarcodeRenderer {

    /// Generate a barcode UIImage for the given value and type
    static func generate(
        value: String, type: BarcodeType, size: CGSize, displayScale: CGFloat = 1
    ) -> UIImage? {
        guard displayScale > 0 else { return nil }
        let pixelSize = CGSize(
            width: floor(size.width * displayScale),
            height: floor(size.height * displayScale)
        )
        guard pixelSize.width >= 1, pixelSize.height >= 1 else { return nil }
        switch type {
        case .code128:
            return generateCIBarcode(
                value: value, filterName: "CICode128BarcodeGenerator", size: pixelSize,
                displayScale: displayScale
            )
        case .qr:
            return generateCIBarcode(
                value: value, filterName: "CIQRCodeGenerator", size: pixelSize,
                displayScale: displayScale
            )
        case .code39:
            return generateCode39(value: value, size: pixelSize, displayScale: displayScale)
        }
    }

    // MARK: - CIFilter-based (Code 128, QR)

    private static func generateCIBarcode(
        value: String, filterName: String, size: CGSize, displayScale: CGFloat
    ) -> UIImage? {
        let context = CIContext()
        guard let filter = CIFilter(name: filterName) else { return nil }
        guard let data = value.data(using: .ascii) else { return nil }
        filter.setValue(data, forKey: "inputMessage")

        guard let outputImage = filter.outputImage else { return nil }

        let quietZoneModules: CGFloat = filterName == "CIQRCodeGenerator" ? 4 : 10
        let sourceExtent = outputImage.extent.integral
        let paddedExtent = sourceExtent.insetBy(dx: -quietZoneModules, dy: -quietZoneModules)
        let whiteBackground = CIImage(color: CIColor.white).cropped(to: paddedExtent)
        let paddedImage = outputImage.composited(over: whiteBackground)

        // Use integer physical pixels per source module, then compose into a full-size canvas.
        let scale = floor(min(size.width / paddedExtent.width, size.height / paddedExtent.height))
        guard scale >= 1 else { return nil }
        let originAdjusted = paddedImage.transformed(
            by: CGAffineTransform(translationX: -paddedExtent.minX, y: -paddedExtent.minY)
        )
        let yScale = filterName == "CICode128BarcodeGenerator"
            ? size.height / paddedExtent.height
            : scale
        let scaledImage = originAdjusted.transformed(
            by: CGAffineTransform(scaleX: scale, y: yScale)
        )
        let xOffset = floor((size.width - paddedExtent.width * scale) / 2)
        let centeredImage = scaledImage.transformed(
            by: CGAffineTransform(translationX: xOffset, y: 0)
        )
        let canvasExtent = CGRect(origin: .zero, size: size)
        let canvas = CIImage(color: .white).cropped(to: canvasExtent)
        let composedImage = centeredImage.composited(over: canvas)

        guard let cgImage = context.createCGImage(composedImage, from: canvasExtent) else { return nil }
        return UIImage(cgImage: cgImage, scale: displayScale, orientation: .up)
    }

    // MARK: - Custom Code 39 Renderer

    /// Code 39 character encoding patterns
    /// Each character is encoded as 9 elements: 5 bars + 4 spaces (alternating bar/space)
    /// 'w' = wide element, 'n' = narrow element
    private static let code39Patterns: [Character: [Bool]] = {
        // Pattern strings: 9 chars each, alternating bar/space
        // true = wide, false = narrow
        let raw: [Character: String] = [
            "0": "nnnwwnwnn", "1": "wnnwnnnnw", "2": "nnwwnnnnw",
            "3": "wnwwnnnnn", "4": "nnnwwnnnw", "5": "wnnwwnnnn",
            "6": "nnwwwnnnn", "7": "nnnwnnwnw", "8": "wnnwnnwnn",
            "9": "nnwwnnwnn",
            "A": "wnnnnwnnw", "B": "nnwnnwnnw", "C": "wnwnnwnnn",
            "D": "nnnnwwnnw", "E": "wnnnwwnnn", "F": "nnwnwwnnn",
            "G": "nnnnnwwnw", "H": "wnnnnwwnn", "I": "nnwnnwwnn",
            "J": "nnnnwwwnn",
            "K": "wnnnnnnww", "L": "nnwnnnnww", "M": "wnwnnnnwn",
            "N": "nnnnwnnww", "O": "wnnnwnnwn", "P": "nnwnwnnwn",
            "Q": "nnnnnnwww", "R": "wnnnnnwwn", "S": "nnwnnnwwn",
            "T": "nnnnwnwwn",
            "U": "wwnnnnnnw", "V": "nwwnnnnnw", "W": "wwwnnnnnn",
            "X": "nwnnwnnnw", "Y": "wwnnwnnnn", "Z": "nwwnwnnnn",
            "-": "nwnnnnwnw", ".": "wwnnnnwnn", " ": "nwwnnnwnn",
            "$": "nwnwnwnnn", "/": "nwnwnnnwn", "+": "nwnnnwnwn",
            "%": "nnnwnwnwn", "*": "nwnnwnwnn",
        ]
        var result: [Character: [Bool]] = [:]
        for (char, pattern) in raw {
            result[char] = pattern.map { $0 == "w" }
        }
        return result
    }()

    private static func generateCode39(value: String, size: CGSize, displayScale: CGFloat) -> UIImage? {
        // Code 39 wraps value in start/stop character (*)
        let encoded = "*\(value.uppercased())*"

        // Validate all characters exist in the encoding table
        for char in encoded where code39Patterns[char] == nil {
            return nil
        }

        // Code 39 requires a quiet zone of at least 10 narrow elements on each side.
        let quietZoneUnits: CGFloat = 10
        let totalWidth = calculateCode39Width(encoded) + quietZoneUnits * 2
        let scale = floor(size.width / totalWidth)
        guard scale >= 1 else { return nil }

        // Render
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { ctx in
            ctx.cgContext.setFillColor(UIColor.white.cgColor)
            ctx.cgContext.fill(CGRect(origin: .zero, size: size))
            ctx.cgContext.saveGState()
            ctx.cgContext.translateBy(x: quietZoneUnits * scale, y: 0)
            drawCode39Bars(encoded, scale: scale, size: size, context: ctx.cgContext)
            ctx.cgContext.restoreGState()
        }
        guard let cgImage = rendered.cgImage else { return nil }
        return UIImage(cgImage: cgImage, scale: displayScale, orientation: .up)
    }

    private static func calculateCode39Width(_ encoded: String) -> CGFloat {
        let narrowWidth: CGFloat = 1
        let wideWidth: CGFloat = 3
        let interCharGap: CGFloat = 1

        var totalUnits: CGFloat = 0
        for (charIndex, char) in encoded.enumerated() {
            guard let pattern = code39Patterns[char] else { continue }
            for isWide in pattern {
                totalUnits += isWide ? wideWidth : narrowWidth
            }
            if charIndex < encoded.count - 1 {
                totalUnits += interCharGap
            }
        }
        return totalUnits
    }

    private static func drawCode39Bars(
        _ encoded: String, scale: CGFloat, size: CGSize, context: CGContext
    ) {
        let narrowWidth: CGFloat = 1
        let wideWidth: CGFloat = 3
        let interCharGap: CGFloat = 1

        var xPos: CGFloat = 0
        for (charIndex, char) in encoded.enumerated() {
            guard let pattern = code39Patterns[char] else { continue }
            for (elementIndex, isWide) in pattern.enumerated() {
                let elementWidth = (isWide ? wideWidth : narrowWidth) * scale
                if elementIndex % 2 == 0 {
                    context.setFillColor(UIColor.black.cgColor)
                    context.fill(CGRect(x: xPos, y: 0, width: elementWidth, height: size.height))
                }
                xPos += elementWidth
            }
            if charIndex < encoded.count - 1 {
                xPos += interCharGap * scale
            }
        }
    }
}
