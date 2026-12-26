//
//  Crop.swift
//  ShrikeEdit
//
//  Pure crop transform.
//  The tool operates on `CGImage` in-memory. On-canvas overlay / aspect
//  presets live in ShrikeUI — this file is the recipe-applicable piece:
//  given a `CropRect` (normalised 0…1), produce the cropped `CGImage`.
//

import CoreGraphics

/// Stateless crop helpers.
public struct CropTool: Sendable {

#if DEBUG
    /// Convert a pixel-space rect into a normalised `CropRect`.
    ///
    /// `imageSize` is the pixel size of the image the rect refers to.
    /// Returned `CropRect` uses the same top-left convention as UI code
    /// (`rect.origin.y` is the distance from the top edge).
    public static func normalise(rect: CGRect, in imageSize: CGSize) -> CropRect {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return .full
        }
        let normalised = CropRect(
            originX: Double(rect.origin.x) / Double(imageSize.width),
            originY: Double(rect.origin.y) / Double(imageSize.height),
            width:   Double(rect.size.width)  / Double(imageSize.width),
            height:  Double(rect.size.height) / Double(imageSize.height)
        )
        return normalised.isValid ? normalised : .full
    }
#endif

    /// Apply `crop` to `image`. Returns the input unchanged when the
    /// crop is identity, degenerate, or invalid — the renderer treats
    /// an invalid crop as a no-op rather than throwing.
    public static func apply(_ crop: CropRect, to image: CGImage) -> CGImage {
        guard let pixelRect = pixelRect(crop, width: image.width, height: image.height) else { return image }
        return image.cropping(to: pixelRect) ?? image
    }

    /// Shared integer bounds for replay and metadata-only output sizing.
    /// Nil means the existing identity/invalid-crop fast path.
    static func pixelRect(_ crop: CropRect, width: Int, height: Int) -> CGRect? {
        guard crop.isValid else { return nil }

        // Treat rects that round to "full image" as identity — avoids a
        // needless allocation for the common "no crop applied" case.
        if isIdentity(crop) { return nil }

        let w = Double(width)
        let h = Double(height)

        // Round to integer pixel bounds after clamping into the image.
        // `CGImage.cropping(to:)` tolerates floating rects but integer
        // snapping matches what the UI overlay displays.
        // Round the two edges, then subtract: rounding the start and the size on their own can put
        // the right / bottom edge 1 pixel away from where the frame was drawn.
        var x = Int((crop.originX * w).rounded())
        var y = Int((crop.originY * h).rounded())
        var right = Int(((crop.originX + crop.width) * w).rounded())
        var bottom = Int(((crop.originY + crop.height) * h).rounded())

        x = max(0, min(x, width - 1))
        y = max(0, min(y, height - 1))
        right = max(x + 1, min(right, width))
        bottom = max(y + 1, min(bottom, height))
        let cw = right - x
        let ch = bottom - y

        return CGRect(x: x, y: y, width: cw, height: ch)
    }

    static func isIdentity(_ crop: CropRect) -> Bool {
        crop.isValid && crop.originX <= 1e-9 && crop.originY <= 1e-9 &&
            crop.width >= 1 - 1e-9 && crop.height >= 1 - 1e-9
    }
}
