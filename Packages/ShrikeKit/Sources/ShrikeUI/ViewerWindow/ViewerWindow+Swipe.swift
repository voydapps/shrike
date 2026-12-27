//
//  ViewerWindow+Swipe.swift
//  ShrikeUI
//
//  Host side of the paging swipe: the neighbour's picture
//  for the slide, and the hand-over when the swipe completes. The slide
//  never waits for a decode: the prefetched texture if there is one, else
//  the thumbnail (and the decode queue puts that photo first), else an
//  empty page.
//

import AppKit
import ShrikeCore
import ShrikeRendering

extension ViewerWindow {

    /// The photo at the cursor with the one before and the one after it.
    var photosBeside: String {
        let index = intent.currentIndex
        return id(at: index - 1) + "|" + id(at: index) + "|" + id(at: index + 1)
    }
    private func id(at index: Int) -> String { intent.sourceAt(index)?.id ?? "" }

    /// A picture for the swipe has come: only for the photos it was asked for.
    private func supply(_ texture: DisplayTexture, _ read: FileRead, forward: Bool, for beside: String,
                        isStandIn: Bool = false, size: CGSize? = nil) {
        guard beside == photosBeside else { return }
        swipeNeighbourReadAt[forward] = read
        contentRoot.imageView.setSwipeNeighbour(texture, forward: forward, isStandIn: isStandIn, logicalSize: size)
    }

    /// Answers `wantsSwipeNeighbour`, never waiting on the main thread.
    func supplySwipeNeighbour(forward: Bool) {
        reviewDecisionSerial &+= 1
        let index = intent.currentIndex + (forward ? 1 : -1)
        guard index >= 0, index < list.count else { return }
        guard let source = intent.sourceAt(index) else { return }
        let nav = navigation, beside = photosBeside, wanted = source.id, thumbnails = services.thumbnailCache
        let url = (source as? FileImageSource)?.url
        let maxThumb = Self.thumbBridgeMaxPixelSize
        Task { @MainActor [weak self] in
            // 1. The prefetch window (the normal case).
            if let entry = await nav.cachedEntry(at: index), entry.sourceID == wanted,
               let texture = entry.prepared as? DisplayTexture {
                self?.supply(texture, entry.readAt, forward: forward, for: beside)
                return
            }
            // Not decoded yet: that photo goes first. When it lands during
            // the slide, it replaces the stand-in from the next frame.
            Task { @MainActor [weak self] in
                guard let entry = await nav.prioritizeNeighbour(at: index), entry.sourceID == wanted,
                      let texture = entry.prepared as? DisplayTexture else { return }
                self?.supply(texture, entry.readAt, forward: forward, for: beside)
            }
            // 2. The thumbnail, at the photo's Fit rect.
            let logical = Task.detached(priority: .userInitiated) { () -> CGSize? in
                url.flatMap { WindowTitles.headerPixelSize(of: $0) }
            }
            let reading = await RealFile.read(url)
            guard let thumb = try? await thumbnails.thumbnail(for: source, maxPixelSize: maxThumb) else { return }
            let texture = await Task.detached(priority: .userInitiated) {
                DisplayTextureFactory.make(from: thumb, commandQueue: nil, waitUntilCompleted: true)
            }.value
            let size = await logical.value
            guard let texture else { return }
            self?.supply(texture, reading, forward: forward, for: beside, isStandIn: true, size: size)
        }
    }

    /// A swipe completed: the view already shows the neighbour's picture.
    /// It has its name in the same turn: a key pressed next is for this photo.
    /// The cursor, too: a change of the list in this turn is about this photo.
    /// Else exactly as → / ← does, telling the navigation what is on screen.
    func completeSwipe(forward: Bool, handOver: SwipeHandOver) {
        reviewDecisionSerial &+= 1
        let target = intent.currentIndex + (forward ? 1 : -1)
        pendingSwipeHandOver = (target, handOver)
        // The picture of the neighbour is on the screen already.
        if handOver != .nothing, let read = swipeNeighbourReadAt[forward] { contentRoot.pictureReadAt = read }
        swipeNeighbourReadAt = [:]
        // Leaving a photo that shows its RAW: its slot is the primary again.
        let isRAWLeft = displayedItem?.isRAWShown == true
        if isRAWLeft { reloadList(showing: target) }
        markDisplayed(target)
        if isRAWLeft { return }
        if handleEdgeOfFolder(forward ? .next : .previous) { return }
        jump(to: target)
    }

    /// The hand-over for a navigation to `index`, used once.
    func takeSwipeHandOver(for index: Int) -> SwipeHandOver? {
        defer { pendingSwipeHandOver = nil }
        guard let pending = pendingSwipeHandOver, pending.index == index else { return nil }
        return pending.handOver
    }
}
