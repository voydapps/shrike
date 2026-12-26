//
//  ErrorReason.swift
//  ShrikeUI
//
//  Why something failed, in words for the user. A Swift error without a
//  text of its own reads "The operation couldn't be completed.
//  (Module.Type error 1.)" through `localizedDescription`; that line is
//  never shown.
//

import Foundation
import ShrikeEdit
import ShrikeIO

enum ErrorReason {

    /// The reason as a sentence ("The disk is full."), nil when the error
    /// has none a user could read.
    static func sentence(_ error: any Error) -> String? {
        if let known = known(error) { return known.isEmpty ? nil : known }
        guard let own = error as? any LocalizedError else { return nil }
        return (own.failureReason ?? own.errorDescription).flatMap(asSentence)
    }

    /// What to print after "… failed: ": the error's own words, else the
    /// system's words, else a plain line. Never an error code.
    static func line(_ error: any Error) -> String {
        if let known = known(error), !known.isEmpty { return known }
        if known(error) == nil {
            if let own = (error as? any LocalizedError)?.errorDescription, let text = asSentence(own) { return text }
            // Foundation's own errors have real texts ("You don't have permission
            // to save …"); a made-up line carries the code in brackets.
            let system = (error as NSError).localizedDescription
            if !isMadeUp(system) { return system }
        }
        return "Something went wrong with this file."
    }

    /// Errors whose own text carries raw output of the system, or that have
    /// none. "" = nothing a user could read; nil = not one of these.
    private static func known(_ error: any Error) -> String? {
        switch error {
        case let error as ExportError:
            switch error {
            case .backupFailed: return "The original could not be backed up, so nothing was changed."
            case .atomicReplaceFailed, .ioFailure: return "The new file could not be written."
            default: return error.errorDescription.flatMap(asSentence) ?? ""
            }
        case let error as BackupError:
            switch error {
            case .insufficientSpace(let volume): return "There isn't enough space on “\(volume)”."
            case .sourceMissing: return "The photo no longer exists."
            case .backupMissing: return "The kept copy is gone."
            case .copyFailed, .recordWriteFailed: return "The kept copy could not be written."
            case .restoreFailed: return "The kept copy could not be put back."
            }
        default: return nil
        }
    }

    /// "(ShrikeIO.FileOpsError error 1.)" at the end, in any language.
    static func isMadeUp(_ text: String) -> Bool {
        text.range(of: #"\(.+ -?\d+\.\)$"#, options: .regularExpression) != nil
    }

    /// First letter large, one full stop at the end.
    private static func asSentence(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, !isMadeUp(trimmed) else { return nil }
        let body = first.uppercased() + trimmed.dropFirst()
        return ".!?”".contains(body.last ?? " ") ? body : body + "."
    }
}
