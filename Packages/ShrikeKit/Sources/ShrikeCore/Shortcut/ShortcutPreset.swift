//
//  ShortcutPreset.swift
//  ShrikeCore
//
//  The shortcut preset setting.
//
//  Every key, menu key, tooltip and the Settings ▸ Shortcuts list come
//  from ONE table: `ShortcutTable` in ShrikeUI. ShrikeCore
//  keeps only what Prefs stores:
//
//    * `ShortcutPreset` — `shrike.shortcuts.preset` (Mac / FastStone).
//

import Foundation

// MARK: - Presets

public enum ShortcutPreset: String, Sendable, Codable, CaseIterable {
    case macNative
    case fastStoneCompat
}
