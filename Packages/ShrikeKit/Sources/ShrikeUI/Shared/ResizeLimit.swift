//
//  ResizeLimit.swift
//  ShrikeUI
//
//  The largest photo Resize makes, in the edit panel and in Batch.
//

import CoreGraphics
import Foundation

enum ResizeLimit {
    /// Larger files take gigabytes of memory and many apps can't open them.
    static let maximumSide = 30_000
    /// 1.6 GB while it is worked on, 3.2 GB with 16 bits, which a Mac with
    /// 8 GB can still hold.
    static let maximumPixels: CGFloat = 400_000_000

    /// True when `output` is over a limit. A photo that is already larger may
    /// keep its size or get smaller, never larger.
    static func isExceeded(_ output: CGSize, source: CGSize) -> Bool {
        hasLongSide(output, source: source) || output.width * output.height > max(maximumPixels, source.width * source.height)
    }

    private static func hasLongSide(_ output: CGSize, source: CGSize) -> Bool {
        max(output.width, output.height) > max(CGFloat(maximumSide), max(source.width, source.height))
    }

    /// For one photo: the limit it broke.
    static func text(_ output: CGSize, source: CGSize) -> String {
        guard hasLongSide(output, source: source) else {
            return "Too large. The limit is \(Int(max(maximumPixels, source.width * source.height) / 1_000_000)) megapixels."
        }
        return "Too large. The limit is \(max(maximumSide, Int(max(source.width, source.height)))) px."
    }

    /// For a Batch: nil when every photo stays inside.
    static func batchLine(_ names: [String]) -> String? {
        guard let first = names.first else { return nil }
        let who = names.count == 1 ? "“\(FileNameFit.short(first))”" : "\(names.count) photos"
        return "\(who) would get too large. The limit is \(maximumSide) px a side and \(Int(maximumPixels / 1_000_000)) megapixels."
    }
}
