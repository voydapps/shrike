//
//  KeptPhotosNoticeTests.swift
//  ShrikeUITests
//
//  What is said about photos that exist only in the backups. Pure.
//

import XCTest
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO

final class KeptPhotosNoticeTests: XCTestCase {

    private func held(_ path: String, photo: UUID = UUID(), _ state: HeldPhoto.State = .missing, disk: String? = nil, day: Double = 0) -> HeldPhoto {
        HeldPhoto(id: UUID(), photo: photo, url: URL(fileURLWithPath: path), heldSince: Date(timeIntervalSince1970: day * 86_400),
                  byteSize: 1, state: state, missingDisk: disk)
    }
    private func one(_ path: String = "/Users/x/Trips/IMG_0042.jpg", _ state: HeldPhoto.State = .missing, disk: String? = nil) -> KeptPhoto {
        KeptPhoto.group([held(path, state, disk: disk)])[0]
    }

    // MARK: One photo, not one file

    func testFilesOfOnePhotoAreOne() {
        let a = UUID(), b = UUID(), c = UUID()
        let photos = KeptPhoto.group([
            held("/T/IMG_1.CR3", photo: a, day: 2), held("/T/IMG_1.jpg", photo: a, .nameTaken, day: 1), held("/T/IMG_1.xmp", photo: a, day: 3),
            held("/T/IMG_1.jpg", photo: b, day: 5),          // had the same name later: another photo
            held("/U/IMG_1.CR3", photo: c, day: 6), held("/U/IMG_9.xmp", day: 7)])
        XCTAssertEqual(photos.map(\.fullName), ["IMG_1.jpg with its RAW file", "IMG_1.jpg", "IMG_1.CR3", "IMG_9.xmp"])
        XCTAssertEqual(photos.map(\.files.count), [3, 1, 1, 1])
        XCTAssertEqual(photos.map(\.state), [.nameTaken, .missing, .missing, .missing])
        XCTAssertEqual(photos[0].since, Date(timeIntervalSince1970: 86_400), "the oldest")
        XCTAssertEqual(photos.map(\.noun), ["photo", "photo", "photo", "file"])
        XCTAssertEqual(KeptPhoto.group([held("/T/a.jpg", photo: a, .nameTaken), held("/T/a.CR3", photo: a, .folderUnavailable, disk: "CARD")])[0].state, .folderUnavailable)
    }

    /// Only a photo file is "the new one".
    func testASidecarAtTheNameIsNoNewPhoto() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(KeptPhoto.group([held("/T/a.jpg", photo: a), held("/T/a.xmp", photo: a, .nameTaken)])[0].state, .missing)
        XCTAssertEqual(KeptPhoto.group([held("/T/a.jpg", photo: a), held("/T/a.CR3", photo: a, .nameTaken)])[0].state, .nameTaken)
        XCTAssertEqual(KeptPhoto.group([held("/T/b.xmp", photo: b, .nameTaken)])[0].state, .nameTaken, "a sidecar on its own")
    }

    /// Both copies go, so both are named.
    func testTheRAWIsNamedWhereItsCopyGoes() {
        let id = UUID()
        let pair = KeptPhoto.group([held("/T/p.jpg", photo: id, .nameTaken), held("/T/p.CR3", photo: id)])[0]
        XCTAssertTrue(KeptPhotosNotice.question(pair, days: 30).text.contains("Shrike deletes the old copy and its RAW file after 30 days, or sooner when the backups need the space"), KeptPhotosNotice.question(pair, days: 30).text)
        XCTAssertTrue(KeptPhotosNotice.question(pair, days: -1).text.contains("the old copy and its RAW file stay in the backups"))
        for days in [30, -1] { XCTAssertTrue(KeptPhotosNotice.release([pair], days: days).text.hasPrefix("The copy of “p.jpg” with its RAW file then counts")) }
        let single = KeptPhotosNotice.question(one("/T/a.jpg", .nameTaken), days: 30).text
        XCTAssertTrue(single.contains("Shrike deletes the old copy after 30 days, or sooner when the backups need the space, as after every Replace."), single)
        XCTAssertTrue(KeptPhotosNotice.question(one("/T/a.jpg", .nameTaken), days: 0).text.contains("deletes the old copy"), "0 days delete at the next clean-up")
    }

    // MARK: Who asks

    func testPhotosAskUntilAnsweredAndAnUnreachableOneOnce() {
        for state in [HeldPhoto.State.missing, .nameTaken] {
            let photo = one("/T/a.jpg", state)
            XCTAssertEqual(KeptPhotosNotice.make([photo], told: []).notice, .one(photo))
            XCTAssertEqual(KeptPhotosNotice.make([photo], told: KeptPhotosNotice.make([photo], told: []).told).notice, .one(photo), "again at the next launch")
        }
        let id = UUID()
        let away = KeptPhoto.group([held("/Volumes/CARD/a.jpg", photo: id, .folderUnavailable, disk: "CARD")])[0]
        let first = KeptPhotosNotice.make([away], told: ["old/unavailable"])
        XCTAssertEqual(first.notice, .one(away))
        XCTAssertEqual(first.told, [KeptPhotosNotice.toldKey(away)], "old entries are dropped")
        let second = KeptPhotosNotice.make([away], told: first.told)
        XCTAssertNil(second.notice)
        XCTAssertEqual(second.told, first.told)
        let there = KeptPhoto.group([held("/Volumes/CARD/a.jpg", photo: id)])[0]
        let third = KeptPhotosNotice.make([there], told: second.told)
        XCTAssertEqual(third.notice, .one(there), "the disk is back")
        XCTAssertEqual(third.told, [], "and when it goes again, it is told again")
        let other = one("/T/b.jpg")
        XCTAssertEqual(KeptPhotosNotice.make([away, other], told: first.told).notice, .list([away, other]), "when one asks, all are listed")
        XCTAssertNil(KeptPhotosNotice.make([], told: first.told).notice)
    }

    // MARK: Texts

    func testTheQuestionForOnePhoto() {
        let missing = KeptPhotosNotice.question(one(), days: 30)
        XCTAssertEqual(missing.title, "Your photo “IMG_0042.jpg” is safe")
        XCTAssertEqual(missing.text, "It is not in “/Users/x/Trips” now, because a Replace or an Undo did not finish. Shrike kept a copy and can put it back.")
        XCTAssertEqual(missing.buttons.map(\.title), ["Not Now", "Don't Put Back…", "Put Back"])
        XCTAssertEqual(missing.buttons.first(where: \.isDefault)?.answer, .putBack)
        let taken = KeptPhotosNotice.question(one("/T/IMG_0042.jpg", .nameTaken), days: 7)
        XCTAssertEqual(taken.title, "Your old photo “IMG_0042.jpg” is safe")
        XCTAssertTrue(taken.text.contains("deletes the old copy after 7 days"), taken.text)
        XCTAssertEqual(taken.buttons.map(\.title), ["Not Now", "Keep New One", "Keep Both"])
        XCTAssertEqual(taken.buttons.first(where: \.isDefault)?.answer, .notNow, "Return changes nothing")
        let disk = KeptPhotosNotice.question(one("/Volumes/CARD/a.jpg", .folderUnavailable, disk: "CARD"), days: 30)
        XCTAssertTrue(disk.text.hasPrefix("The disk “CARD” is not connected"), disk.text)
        let folder = KeptPhotosNotice.question(one("/T/Trips/a.jpg", .folderUnavailable), days: 30)
        XCTAssertTrue(folder.text.hasPrefix("The folder “Trips” is not there now"), folder.text)
        XCTAssertEqual(folder.buttons.map(\.title), ["OK"])
    }

    /// Backups kept for ever: no number of days, least of all "-1".
    func testBackupsWithoutAnEnd() {
        let taken = KeptPhotosNotice.question(one("/T/a.jpg", .nameTaken), days: -1).text
        XCTAssertFalse(taken.contains("day"), taken)
        XCTAssertFalse(taken.contains("deletes"), taken)
        for photos in [[one()], [one(), one()]] {
            let text = KeptPhotosNotice.release(photos, days: -1).text
            XCTAssertFalse(text.contains("day"), text)
        }
    }

    // MARK: Moved between two network disks

    private func movedAway(_ path: String, _ state: HeldPhoto.State = .missing, disk: String? = nil) -> KeptPhoto {
        KeptPhoto.group([HeldPhoto(id: UUID(), photo: UUID(), url: URL(fileURLWithPath: path), heldSince: Date(), byteSize: 1, state: state,
                                   missingDisk: disk, wasMoved: true)])[0]
    }

    func testAPhotoThatDidNotArriveIsToldTheWayItWas() {
        let photo = movedAway("/T/Trips/a.jpg"), question = KeptPhotosNotice.question(photo, days: 30)
        XCTAssertEqual(question.title, "Your photo “a.jpg” is safe")
        XCTAssertEqual(question.text, "Shrike moved it between two network disks, but it is not in “Trips” now. Shrike kept a copy and can put it there.")
        // Its disk or its folder is away: nobody knows whether it arrived.
        XCTAssertEqual(KeptPhotosNotice.question(movedAway("/Volumes/NAS/Trips/a.jpg", .folderUnavailable, disk: "NAS"), days: 30).text,
                       "The disk “NAS” is not connected, so Shrike can't check whether the photo arrived there after a move. Shrike kept a copy. Connect the disk and open Shrike again.")
        XCTAssertEqual(KeptPhotosNotice.question(movedAway("/T/Trips/a.jpg", .folderUnavailable), days: 30).text,
                       "The folder “Trips” is not there now, so Shrike can't check whether the photo arrived there after a move. Shrike kept a copy. You find it in Settings, under Editing.")
        let taken = KeptPhotosNotice.question(movedAway("/T/Trips/a.jpg", .nameTaken), days: 30)
        XCTAssertEqual(taken.text, "Shrike moved it between two network disks. The file with this name in “Trips” is not the same: it was changed or replaced, or it did not arrive complete. "
                       + "Look at it first. If you keep only that one, Shrike deletes the copy after 1 day.")
        for days in [30, -1] {   // its clock has nothing to do with the setting
            XCTAssertEqual(KeptPhotosNotice.release([photo], days: days).text,
                           "Shrike deletes the copy of “a.jpg” after 1 day and no longer offers to put it back. Photos in your folders are not changed.")
            XCTAssertEqual(KeptPhotosNotice.release([photo, movedAway("/T/b.jpg")], days: days).text,
                           "Shrike deletes these 2 copies after 1 day and no longer offers to put them back. Photos in your folders are not changed.")
        }
        let mixed = KeptPhotosNotice.release([photo, one()], days: 30).text
        XCTAssertTrue(mixed.contains("after 1 day") && mixed.contains("after 30 days"), mixed)
    }

    func testTheListOfMovedPhotos() {
        let moved = movedAway("/T/a.jpg"), replaced = one()
        XCTAssertEqual(KeptPhotosNotice.listText([replaced, replaced]), "A Replace or an Undo did not finish. Tick the photos you want to put back.")
        XCTAssertEqual(KeptPhotosNotice.listText([replaced]), "A Replace or an Undo did not finish. Tick it to put it back.")
        XCTAssertEqual(KeptPhotosNotice.listText([moved, moved]),
                       "Shrike moved them between two network disks and is not sure that they arrived. Tick the photos you want to put back.")
        XCTAssertEqual(KeptPhotosNotice.listText([moved]), "Shrike moved it between two network disks and is not sure that it arrived. Tick it to put it back.")
        XCTAssertEqual(KeptPhotosNotice.listText([moved, replaced]),
                       "A Replace or an Undo did not finish, or Shrike is not sure that a photo arrived after a move. Tick the photos you want to put back.")
    }

    func testAfterPuttingBack() {
        typealias R = KeptPhotosNotice.Result
        func told(_ results: R...) -> (text: String, isError: Bool, show: [URL])? {
            KeptPhotosNotice.told(results.enumerated().map { (one("/T/Trips/\($0.offset).jpg"), $0.element) })
        }
        let home = URL(fileURLWithPath: "/T/Trips/0.jpg"), other = URL(fileURLWithPath: "/T/Trips/0 2.jpg"), one1 = URL(fileURLWithPath: "/T/Trips/1.jpg")
        XCTAssertEqual(told(.back([home]))?.text, "“0.jpg” is back in “Trips”.")
        XCTAssertEqual(told(.back([other]))?.text, "“0.jpg” is back as “0 2.jpg”, because its name was taken.")
        XCTAssertEqual(told(.back([other]))?.show, [other])
        XCTAssertEqual(told(.stillKept(reason: "The disk is full."))?.text, "“0.jpg” is still safe in Shrike's backups, but it could not be put back. The disk is full.")
        XCTAssertEqual(told(.gone)?.text, "Couldn't put back “0.jpg”. This photo is not in Shrike's backups any more.")
        XCTAssertEqual(told(.back([other]), .back([one1]))?.text, "2 photos are back in their folders. 1 has a new name, because its name was taken.")
        XCTAssertEqual(told(.back([home]), .back([one1]), .stillKept(reason: "The disk is full."))?.text,
                       "2 photos are back. 1 is still safe in Shrike's backups, but could not be put back. The disk is full.")
        XCTAssertEqual(told(.stillKept(reason: "A."), .stillKept(reason: "B."))?.text, "2 photos are still safe in Shrike's backups, but could not be put back.",
                       "different reasons are left out")
        XCTAssertEqual(told(.back([home]))?.isError, false)
        XCTAssertEqual(told(.back([home]), .gone)?.isError, true)
        XCTAssertNil(told())
    }

    func testReleaseListAndSettings() {
        XCTAssertEqual(KeptPhotosNotice.release([one()], days: 30).title, "Let Shrike delete the copy later?")
        let three = KeptPhotosNotice.release([one(), one(), one()], days: 90)
        XCTAssertEqual(three.title, "Let Shrike delete 3 copies later?")
        XCTAssertTrue(three.text.contains("after 90 days, or sooner when the backups need the space"), three.text)
        XCTAssertEqual(KeptPhotosNotice.listTitle(3), "3 photos are safe in Shrike's backups")
        XCTAssertNil(KeptPhotosNotice.settingsLine([]))
        XCTAssertEqual(KeptPhotosNotice.settingsLine([one()]), "1 photo exists only in these backups.")
        XCTAssertNil(KeptPhotosNotice.deleteAllLead([]))
        XCTAssertTrue(KeptPhotosNotice.deleteAllLead([one(), one()])!.hasPrefix("2 photos exist only in these backups. They will be gone for good. To put them back first,"))
        // One that was moved, and its disk is away: it is probably there.
        let away = movedAway("/Volumes/NAS/a.jpg", .folderUnavailable, disk: "NAS")
        XCTAssertTrue(KeptPhotosNotice.deleteAllLead([one(), away])!.hasPrefix("2 photos may exist only in these backups. They may be gone for good. To put them back first,"))
        XCTAssertTrue(KeptPhotosNotice.deleteAllLead([away])!.hasPrefix("1 photo may exist only in these backups. It may be gone for good. To put it back first,"))
        XCTAssertEqual(KeptPhotosNotice.settingsLine([movedAway("/T/a.jpg")]), "1 photo exists only in these backups.")
    }

    /// The words of the spec: never "held", "error", "failed" or "restore".
    func testTheUsersWords() {
        var texts: [String] = []
        for state in [HeldPhoto.State.missing, .nameTaken, .folderUnavailable] {
            for disk in [nil, "CARD"] {
                let photo = one("/T/a.jpg", state, disk: disk), question = KeptPhotosNotice.question(photo, days: 30)
                texts += [question.title, question.text, KeptPhotosNotice.stateText(photo)] + question.buttons.map(\.title)
            }
        }
        for n in [1, 2, 9] {
            let photos = (0..<n).map { _ in one() }, release = KeptPhotosNotice.release(photos, days: 30)
            texts += [KeptPhotosNotice.listTitle(n), KeptPhotosNotice.listText(photos), release.title, release.text, KeptPhotosNotice.deleteAllLead(photos)!]
        }
        for text in texts {
            for word in ["held", "error", "failed", "restore", "record", "chain"] {
                XCTAssertFalse(text.lowercased().contains(word), "\(word): \(text)")
            }
        }
    }

    /// Every mix of what happened to several photos reads as whole sentences.
    func testEveryMixOfResultsReadsWell() {
        let url = URL(fileURLWithPath: "/T/Trips/a.jpg")
        for back in 0...2 { for renamed in 0...back { for kept in 0...2 { for there in 0...2 { for gone in 0...2 where back + kept + there + gone > 1 {
            var results: [(photo: KeptPhoto, result: KeptPhotosNotice.Result)] = []
            for i in 0..<back { results.append((one("/T/Trips/a.jpg"), .back([i < renamed ? URL(fileURLWithPath: "/T/Trips/a 2.jpg") : url]))) }
            for _ in 0..<kept { results.append((one("/T/Trips/a.jpg"), .stillKept(reason: "The disk is full."))) }
            for _ in 0..<there { results.append((one("/T/Trips/a.jpg"), .there(url))) }
            for _ in 0..<gone { results.append((one("/T/Trips/a.jpg"), .gone)) }
            let text = KeptPhotosNotice.told(results)?.text ?? ""
            XCTAssertNil(text.range(of: "\\b1 photos|\\b2 photo\\b|\\b2 (is|has)\\b|\\b1 (are|have)\\b", options: .regularExpression), text)
            XCTAssertNotNil(text.range(of: "^[0-9]+ (photo|photos) ", options: .regularExpression), "the first sentence says of what: " + text)
            XCTAssertNil(text.range(of: "\\b(photo is|photos are) (still|already|not)[^.]*\\.[^.]*photos? (is|are)", options: .regularExpression), "once is enough: " + text)
        } } } } }
    }

    /// The row as drawn at its normal width.
    @MainActor
    func testTheRowShowsWhyAndBothEndsOfALongName() throws {
        func list(_ name: String) -> KeptPhotosList {
            KeptPhotosList(KeptPhoto.group([HeldPhoto(id: UUID(), photo: UUID(), url: URL(fileURLWithPath: "/Volumes/usb/Pictures from the summer/Trips/\(name).jpg"), heldSince: Date(),
                                                      byteSize: 1, state: .nameTaken, missingDisk: nil)]))
        }
        func drawn(_ view: NSView) throws -> Data {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }
        let long = String(repeating: "A very long name of a photo ", count: 5)
        let one = list(long + "1111"), two = list(long + "7777")
        XCTAssertNotEqual(try drawn(one.rows[0]), try drawn(two.rows[0]), "the end of the name is seen")
        XCTAssertTrue(one.rows[0].title.hasPrefix("A very long name"), one.rows[0].title)
        XCTAssertEqual(list("IMG_1").rows[0].title, "IMG_1.jpg")
        let place = try XCTUnwrap(one.documentView?.subviews.compactMap { $0 as? NSTextField }.first)
        let why = "Another photo has this name. It comes back with a number."
        XCTAssertTrue(place.stringValue.hasPrefix(why), place.stringValue)
        XCTAssertLessThan((why as NSString).size(withAttributes: [.font: try XCTUnwrap(place.font)]).width, place.frame.width - 30)
        XCTAssertEqual(place.toolTip?.contains(why), true)
        XCTAssertEqual(place.toolTip?.contains("/Volumes/usb/Pictures from the summer/Trips"), true)
    }
}
