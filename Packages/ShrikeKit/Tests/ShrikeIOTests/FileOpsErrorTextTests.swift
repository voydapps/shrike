//
//  FileOpsErrorTextTests.swift
//  ShrikeIOTests
//
//  Every file error has a sentence and a short reason a person can read, never a type name or a code.
//

import XCTest
@testable import ShrikeIO

final class FileOpsErrorTextTests: XCTestCase {

    private let file = URL(fileURLWithPath: "/Volumes/SD/x.jpg")

    private func reason(_ error: any Error) -> String { (FileOps.map(error, url: file) as any Error as? LocalizedError)?.failureReason ?? "" }

    func testReasonsFitAfterAColon() {
        XCTAssertEqual(reason(POSIXError(.ENOSPC)), "the disk is full")
        XCTAssertEqual(reason(CocoaError(.fileWriteOutOfSpace)), "the disk is full")
        XCTAssertEqual(reason(POSIXError(.EACCES)), "you don't have permission")
        XCTAssertEqual(reason(POSIXError(.EROFS)), "the disk is read-only")
        XCTAssertEqual(reason(POSIXError(.EEXIST)), "a photo with this name already exists")
        XCTAssertEqual(reason(POSIXError(.ENOENT)), "the file no longer exists")
        XCTAssertEqual(reason(POSIXError(.EIO)), "the disk could not read or write the file")
        XCTAssertEqual(reason(POSIXError(.ENXIO)), "the disk is no longer connected")
        XCTAssertEqual(reason(POSIXError(.EFBIG)), "the file is too big for this disk")
        XCTAssertEqual(reason(FileOpsError.backupFailed(file, reason: "insufficientSpace(volumeName: \"Mac\")")),
                       "the disk with Shrike's backups is full")
        XCTAssertEqual(reason(FileOpsError.io(file, reason: "The copy is not complete.")), "the copy is not complete")
    }

    func testEveryErrorHasASentenceAndAReason() {
        var left = TransferLeftovers()
        left.inBackups = [file]
        let all: [FileOpsError] = [
            .keptWithoutSafetyCopy([file], noRoom: true), .keptWithoutSafetyCopy([file, file], noRoom: false),
            .noTrash(volumeName: "NAS", url: file), .permissionDenied(file), .notFound(file), .readOnlyVolume(file),
            .nameTaken(file), .invalidName(.empty), .invalidName(.unchanged), .invalidName(.nameTaken(file)),
            .invalidName(.tooLong), .destinationUnavailable(file), .backupFailed(file, reason: "copyFailed(underlying: \"x\")"),
            .diskFull(file), .changedDuringMove([file]), .changedDuringMove([file, file]),
            .io(file, reason: "The photo changed at the same moment."), .notUndone(left, cause: .permissionDenied(file)),
        ]
        for error in all {
            let sentence = error.localizedDescription
            let reason = (error as any Error as? LocalizedError)?.failureReason ?? ""
            XCTAssertTrue(sentence.hasSuffix("."), "\(error): \(sentence)")
            XCTAssertFalse(reason.isEmpty, "\(error)")
            XCTAssertFalse(reason.hasSuffix("."), "\(error): \(reason)")
            for text in [sentence, reason] {
                // It can be another window of Shrike: nobody is named.
                for word in ["nother app", "FileOpsError", "underlying", "ShrikeIO", "Error Domain", "error 1", ".."] {
                    XCTAssertFalse(text.contains(word), "\(error): \(text)")
                }
            }
        }
        XCTAssertEqual(FileOpsError.changedDuringMove([file]).failureReason,
                       "it was changed during the move, so “x.jpg” is now in both folders")
        XCTAssertEqual((all.last! as any Error as? LocalizedError)?.failureReason,
                       "you don't have permission. The old “x.jpg” could not be put back. A copy is in Shrike's backups")
    }
}
