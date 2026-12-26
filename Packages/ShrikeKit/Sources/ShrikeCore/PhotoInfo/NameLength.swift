//
//  NameLength.swift
//  ShrikeCore
//

import Foundation

/// How long a file name is for a disk. macOS lists names with the accents split off their letters, which makes a Korean
/// letter 9 bytes long instead of 3, so the bytes of a name as it comes are not counted.
package enum NameLength {
    /// More than `limit` bytes with the accents joined to their letters, which is what servers count; or more than the
    /// 255 units that the Mac's own disks take of the name with its accents split off, which is how they get it. Only
    /// a few letters (ΐ) are longer that way than in bytes.
    package static func isTooLong(_ name: String, limit: Int = 255) -> Bool {
        name.precomposedStringWithCanonicalMapping.utf8.count > limit || name.decomposedStringWithCanonicalMapping.utf16.count > 255
    }
}
